"""Bounded hill climb over throwaway snapshots of a git repo.

The original checkout is only read. An agent edits a disposable clone, a trusted
evaluator outside the repo scores fresh checkouts of the result, and the best
change is returned as a patch for a person to review. Nothing is applied.

Evaluator: argv [evaluator, "search" | "holdout"], cwd a fresh checkout without
.git. It prints one JSON object, {"score": number, "guardrails": {name: bool}},
and exits 0 whenever it managed to measure, even if a guardrail failed. The score
may be null only when a guardrail is false. "holdout" must use samples "search"
never uses.

The agent and evaluator run as the same user, so this detects tampering and edits
outside the allowed paths. It is not a sandbox.
"""

import hashlib
import json
import math
import os
from pathlib import Path, PurePosixPath
import signal
import stat
import statistics
import subprocess
import tempfile
import time
from typing import Callable, NamedTuple

PAIRS = 3
PLATEAU = 2
MAX_ATTEMPTS = 10
PATCH_BYTES = 48 * 1024
STDOUT_BYTES = 64 * 1024
STDERR_BYTES = 8 * 1024 * 1024
EVALUATOR_SECONDS = 600
GIT_SECONDS = 120
POLL_SECONDS = 0.1
CONFIG_KEYS = {"evaluator", "attempts", "min_gain", "direction", "paths"}
REGULAR_MODES = {"000000", "100644", "100755"}


class EvaluatorFailed(Exception):
    """One measurement is unusable: fatal on the base, a rejection on a candidate."""


class Run(NamedTuple):
    """What every step of one climb shares."""
    cwd: Path
    base: str
    root: Path
    evaluator: Path | None  # Goal runs share the Git machinery without an executable.
    digest: str
    config: dict
    deadline: float
    check: Callable[[], None]
    progress: Callable[[str], None] | None = None


class Comparison(NamedTuple):
    before: list
    after: list
    gains: list
    failure: str

    @property
    def gain(self):
        return statistics.median(self.gains)


def is_number(value) -> bool:
    try:
        return type(value) in (int, float) and math.isfinite(value)
    except OverflowError:
        return False


def valid_path(value) -> bool:
    if not isinstance(value, str) or not value or len(value) > 300 or not value.isprintable():
        return False
    parts = value.split("/")
    return (str(PurePosixPath(value)) == value and not value.startswith("/") and "\\" not in value
            and not any(part in (".", "..") or part.lower().startswith(".git") for part in parts))


def validate(config: dict) -> None:
    """Check the shape only. climb() checks the evaluator file and the repo."""
    if not isinstance(config, dict) or set(config) != CONFIG_KEYS:
        raise ValueError("climb needs exactly: " + ", ".join(sorted(CONFIG_KEYS)))
    evaluator = config["evaluator"]
    if (not isinstance(evaluator, str) or not evaluator.isprintable()
            or not os.path.isabs(evaluator) or os.path.normpath(evaluator) != evaluator):
        raise ValueError("climb evaluator must be a plain absolute path")
    if type(config["attempts"]) is not int or not 1 <= config["attempts"] <= MAX_ATTEMPTS:
        raise ValueError(f"climb attempts must be a whole number from 1 to {MAX_ATTEMPTS}")
    if not is_number(config["min_gain"]) or not 0 < config["min_gain"] < 1:
        raise ValueError("climb min_gain must be a fraction between 0 and 1, such as 0.05")
    if config["direction"] not in ("lower", "higher"):
        raise ValueError('climb direction must be "lower" or "higher"')
    paths = config["paths"]
    if not isinstance(paths, list) or not 1 <= len(paths) <= 50 or not all(map(valid_path, paths)):
        raise ValueError("climb paths must be 1 to 50 plain paths relative to the repo")
    if len(set(paths)) != len(paths):
        raise ValueError("climb paths must not repeat")


def remaining(deadline: float) -> float:
    left = deadline - time.monotonic()
    if left <= 0:
        raise RuntimeError("climb ran out of time; no patch was exported")
    return left


def clean_env(**extra: str) -> dict:
    kept = {name: os.environ[name] for name in ("HOME", "LANG") if name in os.environ}
    return {"PATH": os.environ.get("PATH", os.defpath), **kept, **extra}


def git(deadline: float, *args: str, index: Path | None = None, data: bytes | None = None) -> bytes:
    # No hooks, no fsmonitor, no user config, and no refreshing of the original's index.
    env = clean_env(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull, GIT_OPTIONAL_LOCKS="0",
                    GIT_TERMINAL_PROMPT="0", GIT_NO_REPLACE_OBJECTS="1", GIT_LITERAL_PATHSPECS="1",
                    GIT_AUTHOR_NAME="climb", GIT_AUTHOR_EMAIL="climb@localhost",
                    GIT_COMMITTER_NAME="climb", GIT_COMMITTER_EMAIL="climb@localhost")
    if index:
        env["GIT_INDEX_FILE"] = str(index)
    command = ["git", "-c", f"core.hooksPath={os.devnull}", "-c", "core.fsmonitor=false", *args]
    source = {"stdin": subprocess.DEVNULL} if data is None else {"input": data}
    try:
        result = subprocess.run(command, env=env, capture_output=True, check=False,
                                timeout=min(GIT_SECONDS, remaining(deadline)), **source)
    except subprocess.TimeoutExpired:
        raise RuntimeError(f"git {args[-1]} took too long") from None
    if result.returncode:
        detail = result.stderr.decode("utf-8", "replace").strip()[-400:]
        raise RuntimeError(f"git failed: {detail or result.returncode}")
    return result.stdout


def verify_clean(cwd: Path, deadline: float, expected: str | None = None) -> str:
    """Return HEAD, refusing anything that would make HEAD differ from the files."""
    at = ("-C", str(cwd))
    top = os.fsdecode(git(deadline, *at, "rev-parse", "--show-toplevel")).removesuffix("\n")
    if Path(top).resolve() != cwd:
        raise RuntimeError("climb must start at the top of the git repo")
    head = git(deadline, *at, "rev-parse", "--verify", "HEAD^{commit}").decode().strip()
    if expected and head != expected:
        raise RuntimeError("the original repo moved to another commit during the climb")
    if git(deadline, *at, "status", "--porcelain", "-z", "--untracked-files=all", "--ignore-submodules=none"):
        raise RuntimeError("the original repo has uncommitted changes")
    # skip-worktree and assume-unchanged files can differ without showing in status.
    flags = git(deadline, *at, "ls-files", "-v", "-z").split(b"\0")
    if any(line and line[:1] != b"H" for line in flags):
        raise RuntimeError("the original repo hides changes to some tracked files")
    return head


def evaluator_digest(path: Path) -> str:
    try:
        info = path.stat()
        if not stat.S_ISREG(info.st_mode) or not os.access(path, os.X_OK):
            raise RuntimeError("the climb evaluator must be an executable file")
        if info.st_uid not in (0, os.getuid()) or info.st_mode & 0o022:
            raise RuntimeError("the climb evaluator must not be writable by other users")
        return hashlib.sha256(path.read_bytes()).hexdigest()
    except OSError as error:
        raise RuntimeError(f"cannot read the climb evaluator: {error.strerror}") from None


def store(run: Run) -> str:
    return f"--git-dir={run.root / 'store'}"


def create_store(run: Run) -> None:
    git(run.deadline, "init", "-q", "--bare", "--template=", str(run.root / "store"))
    git(run.deadline, store(run), "fetch", "-q", "--no-tags", "--depth=1", run.cwd.as_uri(),
        "+HEAD:refs/heads/climb")
    if git(run.deadline, store(run), "rev-parse", "refs/heads/climb").decode().strip() != run.base:
        raise RuntimeError("the snapshot does not match the base commit")
    entries = git(run.deadline, store(run), "ls-tree", "-r", "-z", run.base).split(b"\0")
    if any(entry.startswith(b"160000") for entry in entries):
        raise RuntimeError("climb does not support repos with submodules")
    for path in run.config["paths"]:
        entry = git(run.deadline, store(run), "ls-tree", "-z", run.base, "--", path)
        if not entry.startswith((b"040000", b"100644", b"100755")):
            raise RuntimeError(f"climb path is not a file or folder in the base commit: {path}")


def tree_of(run: Run, commit: str) -> str:
    return git(run.deadline, store(run), "rev-parse", f"{commit}^{{tree}}").decode().strip()


def checkout(run: Run, commit: str, target: Path) -> None:
    index = target.with_name(target.name + ".index")
    where = (store(run), f"--work-tree={target}")
    git(run.deadline, *where, "read-tree", commit, index=index)
    git(run.deadline, "-C", str(target), *where, "checkout-index", "-a", "-f", index=index)


def stop_group(process: subprocess.Popen) -> None:
    try:
        os.killpg(process.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass  # Already gone; macOS reports a group of zombies as a permission error.
    process.wait()


def wait_for_evaluator(run: Run, process: subprocess.Popen, stdout: Path, stderr: Path) -> None:
    limit = time.monotonic() + EVALUATOR_SECONDS
    while True:
        done = process.poll() is not None
        run.check()
        remaining(run.deadline)
        if stdout.stat().st_size > STDOUT_BYTES or stderr.stat().st_size > STDERR_BYTES:
            raise EvaluatorFailed("evaluator printed too much")
        if done:
            return
        if time.monotonic() > limit:
            raise EvaluatorFailed(f"evaluator took over {EVALUATOR_SECONDS} seconds")
        time.sleep(POLL_SECONDS)


def unique_keys(pairs: list) -> dict:
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("repeated key")
    return result


def parse_result(raw: bytes) -> dict:
    try:
        result = json.loads(raw.decode("utf-8"), object_pairs_hook=unique_keys)
    except (ValueError, RecursionError):
        raise EvaluatorFailed("evaluator did not print one JSON object") from None
    if not isinstance(result, dict) or set(result) != {"score", "guardrails"}:
        raise EvaluatorFailed("evaluator result needs exactly score and guardrails")
    guardrails, score = result["guardrails"], result["score"]
    if (not isinstance(guardrails, dict) or not 1 <= len(guardrails) <= 50
            or not all(name.isprintable() and 1 <= len(name) <= 60 for name in guardrails)
            or not all(type(value) is bool for value in guardrails.values())):
        raise EvaluatorFailed("evaluator guardrails must be named true or false values")
    if score is None and not all(guardrails.values()):
        return result
    if not is_number(score) or score < 0:
        raise EvaluatorFailed("evaluator score must be a finite number, zero or more")
    return result


def evaluate(run: Run, commit: str, phase: str, pair: int) -> dict:
    """Score one fresh checkout, so no run can see what an earlier one left behind."""
    run.check()
    if evaluator_digest(run.evaluator) != run.digest:
        raise RuntimeError("the climb evaluator changed during the climb")
    with tempfile.TemporaryDirectory(dir=run.root, prefix="eval-", ignore_cleanup_errors=True) as name:
        folder = Path(name)
        for child in ("tree", "tmp"):
            (folder / child).mkdir()
        checkout(run, commit, folder / "tree")
        env = clean_env(TMPDIR=str(folder / "tmp"), TAKO_CLIMB_CACHE=str(run.root / "measurements"),
                        TAKO_CLIMB_PHASE=phase, TAKO_CLIMB_PAIR=str(pair),
                        TAKO_CLIMB_TREE=tree_of(run, commit))
        stdout, stderr = folder / "stdout", folder / "stderr"
        with stdout.open("wb") as out, stderr.open("wb") as err:
            try:
                process = subprocess.Popen([str(run.evaluator), phase], cwd=folder / "tree", env=env,
                                           stdin=subprocess.DEVNULL, stdout=out, stderr=err,
                                           start_new_session=True)
            except OSError as error:
                raise RuntimeError(f"cannot start the climb evaluator: {error.strerror}") from None
        try:
            wait_for_evaluator(run, process, stdout, stderr)
        finally:
            stop_group(process)
        if evaluator_digest(run.evaluator) != run.digest:
            raise RuntimeError("the climb evaluator changed during the climb")
        if process.returncode:
            detail = one_line(stderr.read_bytes()[-300:].decode("utf-8", "replace"), 200)
            raise EvaluatorFailed(f"evaluator exited {process.returncode}: {detail}")
        return parse_result(stdout.read_bytes())


def one_line(text: str, limit: int) -> str:
    plain = "".join(char if char.isprintable() else " " for char in text)
    return " ".join(plain.split())[:limit]


def evaluate_base(run: Run, commit: str, phase: str, pair: int, measure=evaluate) -> dict:
    try:
        result = measure(run, commit, phase, pair)
    except EvaluatorFailed as error:
        raise RuntimeError(f"cannot measure the starting point ({phase}): {error}") from None
    broken = [name for name, passed in result["guardrails"].items() if not passed]
    if broken:
        raise RuntimeError(f"the starting point fails guardrails ({phase}): " + ", ".join(broken))
    if result["score"] <= 0:
        raise RuntimeError(f"the starting point needs a score above zero ({phase})")
    return result


def relative_gain(direction: str, before: float, after: float) -> float:
    change = before - after if direction == "lower" else after - before
    return change / before


def compare(run: Run, before: str, after: str, phase: str, *, measure=evaluate) -> Comparison:
    """Measure in pairs, swapping the order so drift does not favour one side."""
    result = Comparison([], [], [], "")
    for pair in range(PAIRS):
        measured = {}
        for side in (("before", "after") if pair % 2 == 0 else ("after", "before")):
            if side == "before" or before == after:
                measured[side] = evaluate_base(run, before, phase, pair, measure)
                continue
            try:
                measured[side] = measure(run, after, phase, pair)
            except EvaluatorFailed as error:
                return result._replace(failure=str(error))
            broken = [name for name, passed in measured[side]["guardrails"].items() if not passed]
            if broken:
                return result._replace(failure="failed guardrails: " + ", ".join(broken))
        if set(measured["before"]["guardrails"]) != set(measured["after"]["guardrails"]):
            return result._replace(failure="evaluator reported different guardrails for each side")
        old, new = measured["before"]["score"], measured["after"]["score"]
        gain = relative_gain(run.config["direction"], old, new)
        if not math.isfinite(gain):
            return result._replace(failure="the scores are too far apart to compare")
        result.before.append(old)
        result.after.append(new)
        result.gains.append(gain)
    return result


def forbidden_change(run: Run, before: str, after: str) -> str:
    fields = git(run.deadline, store(run), "diff-tree", "-r", "-z", "--raw", "--no-renames",
                 "--no-commit-id", before, after).split(b"\0")
    for meta, name in zip(fields[::2], fields[1::2]):
        old_mode, new_mode = meta.decode().lstrip(":").split()[:2]
        path = os.fsdecode(name)
        inside = any(path == allowed or path.startswith(allowed + "/") for allowed in run.config["paths"])
        if not inside or not valid_path(path):
            return "changed a forbidden path: " + one_line(ascii(path), 200)
        if not {old_mode, new_mode} <= REGULAR_MODES:
            return "changed a link or submodule: " + one_line(ascii(path), 200)
    return ""


def make_patch(run: Run, commit: str) -> bytes:
    return git(run.deadline, store(run), "diff-tree", "-p", "--binary", "--full-index", "--no-renames",
               "--no-ext-diff", "--no-textconv", "--no-color", "--src-prefix=a/", "--dst-prefix=b/",
               run.base, commit)


def patch_problem(run: Run, commit: str) -> str:
    """Refuse a patch that would not arrive whole and rebuild exactly what was scored."""
    patch = make_patch(run, commit)
    if len(patch) > PATCH_BYTES:
        return f"the patch is over {PATCH_BYTES // 1024} KiB"
    try:
        patch.decode("utf-8")
    except UnicodeDecodeError:
        return "the patch is not UTF-8 text"
    index = run.root / "verify.index"
    git(run.deadline, store(run), "read-tree", run.base, index=index)
    git(run.deadline, store(run), "apply", "--cached", "--whitespace=nowarn", "-", index=index, data=patch)
    rebuilt = git(run.deadline, store(run), "write-tree", index=index).decode().strip()
    return "" if rebuilt == tree_of(run, commit) else "the patch does not rebuild the scored files"


def capture(run: Run, parent: str, workspace: Path) -> str:
    """Commit the agent's files using our own git folder, never the one it could edit."""
    if workspace.is_symlink() or not workspace.is_dir():
        raise RuntimeError("the agent replaced its work folder")
    index = run.root / "capture.index"
    where = (store(run), f"--work-tree={workspace}")
    git(run.deadline, *where, "read-tree", parent, index=index)
    git(run.deadline, "-C", str(workspace), *where, "add", "-A", "--", ".", index=index)
    tree = git(run.deadline, store(run), "write-tree", index=index).decode().strip()
    if tree == tree_of(run, parent):
        return parent
    return git(run.deadline, store(run), "commit-tree", tree, "-p", parent, "-m", "candidate").decode().strip()


def agent_prompt(prompt: str, config: dict, threshold: float, notes: list) -> str:
    history = "\n".join(f"- {note}" for note in notes) or "- none yet"
    return f"""{prompt}

You are one attempt in a bounded optimization loop. Edit files in the current folder, a throwaway copy.
Make one focused change that should move the score {config["direction"]} by at least {threshold:.1%}.
Only these paths may change: {json.dumps(config["paths"])}. Any other change rejects the attempt.
Do not commit, and do not touch files outside this folder. Keep content and behaviour intact: separate
checks on quality and on unseen samples follow. Finish with one sentence on what you changed and why.

Earlier attempts (accepted ones are already in this copy):
{history}
"""


def try_candidate(run: Run, best: str, prompt: str, agent: Callable, number: int) -> tuple:
    """Return (candidate commit, the agent's summary, reason it cannot be scored)."""
    workspace = run.root / f"attempt-{number}"
    git(run.deadline, store(run), "update-ref", "refs/heads/climb", best)
    git(run.deadline, "clone", "-q", "--template=", "--depth=1", "--branch=climb",
        (run.root / "store").as_uri(), str(workspace))
    git(run.deadline, "-C", str(workspace), "remote", "remove", "origin")
    summary = one_line(str(agent(workspace, prompt)), 200)
    run.check()
    remaining(run.deadline)
    verify_clean(run.cwd, run.deadline, run.base)
    candidate = capture(run, best, workspace)
    if candidate == best:
        return candidate, summary, "made no change"
    return candidate, summary, forbidden_change(run, best, candidate) or patch_problem(run, candidate)


def describe(result: Comparison) -> str:
    if result.failure:
        return result.failure
    return (f"median {statistics.median(result.before):g} -> {statistics.median(result.after):g}, "
            f"gain {result.gain:+.1%} (pairs " + ", ".join(f"{gain:+.1%}" for gain in result.gains) + ")")


def search(run: Run, prompt: str, agent: Callable, emit: Callable, threshold: float, pair_seconds: float) -> tuple:
    """Climb from the best version so far. Return (best commit, notes, why it stopped)."""
    best, notes, stale, longest = run.base, [], 0, 0.0
    attempts = run.config["attempts"]
    for number in range(1, attempts + 1):
        # Leave room for the held-out check, or an accepted gain could never be exported.
        if run.deadline - time.monotonic() < longest + 2.2 * PAIRS * pair_seconds:
            return best, notes, "not enough time for another attempt"
        run.check()
        emit(f"Attempt {number} of {attempts}")
        started = time.monotonic()
        candidate, summary, reason = try_candidate(
            run, best, agent_prompt(prompt, run.config, threshold, notes), agent, number)
        longest = max(longest, time.monotonic() - started)
        accepted = False
        if not reason:
            result = compare(run, best, candidate, "search")
            reason = describe(result)
            accepted = not result.failure and result.gain >= threshold
        note = f"Attempt {number} {'accepted' if accepted else 'rejected'}: {reason}. Agent said: {summary or 'nothing'}"
        notes.append(note)
        emit(note)
        best, stale = (candidate, 0) if accepted else (best, stale + 1)
        if stale >= PLATEAU:
            return best, notes, f"plateau: {PLATEAU} attempts in a row without a gain"
    return best, notes, "attempt limit reached"


def report(run: Run, verdict: str, score: str, noise: float, threshold: float, notes: list, stopped: str,
           patch: str = "") -> str:
    lines = [f"Result: {verdict}", f"Base: {run.base}", f"Held-out score: {score}",
             f"Direction: {run.config['direction']} is better",
             f"Needed gain: {threshold:.1%} (noise between identical copies: {noise:.1%})",
             f"Stopped: {stopped}", f"Evaluator sha256: {run.digest}", "", "Evidence:",
             *(f"- {note}" for note in notes), ""]
    if not patch:
        return "\n".join(lines + ["No patch exported. The original repo was not changed.", ""])
    return "\n".join(lines + ["The patch is for review and was not applied. It runs to the end of this report.",
                              "--- patch ---", patch])


def climb_in(run: Run, prompt: str, agent: Callable, emit: Callable) -> str:
    create_store(run)
    emit(f"Measuring noise on identical copies of {run.base[:12]}")
    started = time.monotonic()
    baseline = compare(run, run.base, run.base, "search")
    if baseline.failure:
        raise RuntimeError(f"cannot measure the starting point: {baseline.failure}")
    pair_seconds = (time.monotonic() - started) / PAIRS
    noise = max(abs(gain) for gain in baseline.gains)
    threshold = max(run.config["min_gain"], noise)
    best, notes, stopped = search(run, prompt, agent, emit, threshold, pair_seconds)
    if best == run.base:
        verify_clean(run.cwd, run.deadline, run.base)
        return report(run, "no improvement found", "not run, no attempt was accepted", noise, threshold,
                      notes, stopped)
    emit("Checking the best version on held-out samples")
    held = compare(run, run.base, best, "holdout")
    passed = not held.failure and held.gain >= threshold and min(held.gains) > 0
    verify_clean(run.cwd, run.deadline, run.base)
    if not passed:
        return report(run, "the gain did not hold up on held-out samples", describe(held), noise, threshold,
                      notes, stopped)
    problem = forbidden_change(run, run.base, best) or patch_problem(run, best)
    if problem:
        raise RuntimeError(f"the winning change cannot be exported: {problem}")
    return report(run, "improved, patch ready for review", describe(held), noise, threshold, notes, stopped,
                  make_patch(run, best).decode("utf-8"))


def climb(cwd: Path, prompt: str, config: dict, deadline: float, agent: Callable[[Path, str], str],
          check: Callable[[], None], emit: Callable[[str], None]) -> str:
    """Return a report, with a patch only if the gain survived the held-out check."""
    validate(config)
    check()
    cwd = Path(cwd).resolve()
    base = verify_clean(cwd, deadline)
    try:
        evaluator = Path(config["evaluator"]).resolve(strict=True)
    except (OSError, RuntimeError):
        raise RuntimeError("the climb evaluator does not exist") from None
    if evaluator.is_relative_to(cwd):
        raise RuntimeError("the climb evaluator must be outside the repo")
    digest = evaluator_digest(evaluator)
    with tempfile.TemporaryDirectory(prefix="tako-climb-", ignore_cleanup_errors=True) as name:
        root = Path(name).resolve()
        if root.is_relative_to(cwd):
            raise RuntimeError("the temporary folder must be outside the repo")
        return climb_in(Run(cwd, base, root, evaluator, digest, dict(config), deadline, check),
                        prompt, agent, emit)
