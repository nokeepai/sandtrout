"""A prepared mobile browser check for one reviewed checkout on this account.

Install alongside tako-schedule. The Mac can select an existing registration.
Neither the app nor the planner can supply an executable, build recipe or URL.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import statistics
import subprocess
import sys
import tempfile
import time
from urllib.parse import urlsplit

if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve().parent))
import tako_climb as gitwork


LAB = Path.home() / "page-speed"
SCRIPT = Path(__file__).resolve().with_name("score-pages.cjs")
BWRAP = Path("/usr/bin/bwrap")
MINIMUM = 0.05
FINGERPRINTS = {"body", "links", "metadata", "indexing", "labels"}
GUARDS = FINGERPRINTS | {"assets", "lcp", "layout", "headings", "seo", "controlNames", "hasLinks"}


def read_file(path):
    info = path.lstat()
    if (not stat.S_ISREG(info.st_mode) or info.st_uid not in (0, os.getuid())
            or info.st_size > 1024 * 1024):
        raise ValueError(f"Use a private, regular mobile check file under 1 MB: {path.name}")
    if info.st_mode & 0o022:
        # What Ubuntu's default umask gives every new file.
        raise ValueError(f"Other accounts may change {path.name}. Run: chmod go-w {path}")
    return path.read_bytes()


def page_names(config):
    if not isinstance(config, dict) or config.get("channel"):
        raise ValueError("Use the pinned Chromium browser and a reviewed reference")
    origin = config.get("origin")
    if not isinstance(origin, str) or not re.fullmatch(r"https://[a-zA-Z0-9.-]+", origin):
        raise ValueError("Use an HTTPS site origin without a path")
    pages = []
    for phase in ("search", "holdout"):
        subset = config.get(phase)
        if not isinstance(subset, list) or len(subset) != gitwork.PAIRS:
            raise ValueError("Use three different pages in each set")
        for route in subset:
            if (not isinstance(route, str) or len(route) > 240 or not re.fullmatch(r"/[A-Za-z0-9_/-]+", route)
                    or "//" in route or urlsplit(origin + route).path != route):
                raise ValueError("Use simple absolute page paths")
            pages.append(route.rstrip("/"))
    if len(set(pages)) != len(pages):
        raise ValueError("Use six distinct routes")
    return set(config["search"] + config["holdout"])


def routes(config, reference):
    if not isinstance(reference, dict) or set(reference) != page_names(config):
        raise ValueError("Use six distinct routes with recorded references")
    for entry in reference.values():
        if not isinstance(entry, dict) or set(entry) != FINGERPRINTS or not all(
                isinstance(v, str) and re.fullmatch(r"[a-f0-9]{64}", v) for v in entry.values()):
            raise ValueError("Record a complete reference for each page")


def inputs(folder, base, paths):
    if not isinstance(folder, str) or not re.fullmatch(r"work/[A-Za-z0-9_-][A-Za-z0-9_.-]*", folder):
        raise ValueError("Use a checkout directly under ~/work")
    if not isinstance(base, str) or not re.fullmatch(r"[a-f0-9]{40}|[a-f0-9]{64}", base):
        raise ValueError("Invalid base commit")
    if (not isinstance(paths, list) or not 1 <= len(paths) <= 12
            or any(not gitwork.valid_path(p) or any(part.startswith(".") for part in p.split("/")) for p in paths)
            or len(set(paths)) != len(paths)):
        raise ValueError("Approve 1–12 individual source files")
    files = [read_file(LAB / "pages.json"), read_file(SCRIPT), read_file(LAB / "package-lock.json")]
    config = json.loads(files[0], object_pairs_hook=gitwork.unique_keys)
    page_names(config)
    identity = [folder, base, paths, [hashlib.sha256(data).hexdigest() for data in files]]
    return config, json.dumps(identity, ensure_ascii=True).encode()


def fingerprint(folder, base, paths):
    config, identity = inputs(folder, base, paths)
    reference = read_file(LAB / "reference.json")
    routes(config, json.loads(reference, object_pairs_hook=gitwork.unique_keys))
    return hashlib.sha256(identity + reference).hexdigest()


def registration():
    """Read pinned data only. Opening the folder picker cannot start a build."""
    try:
        if LAB.is_symlink() or LAB.stat().st_uid != os.getuid() or LAB.stat().st_mode & 0o022:
            raise ValueError
        data = json.loads(read_file(LAB / "goal.json"), object_pairs_hook=gitwork.unique_keys)
        if not isinstance(data, dict) or set(data) != {"folder", "base", "paths", "token"}:
            raise ValueError
        if data["token"] != fingerprint(data["folder"], data["base"], data["paths"]):
            raise ValueError
        return data
    except (OSError, ValueError, RecursionError, TypeError):
        raise ValueError("The mobile check is missing or changed. Prepare it again on the VM.") from None


def available(projects):
    if not (LAB / "goal.json").exists():
        return projects
    try:
        profile = registration()
        if profile["folder"] in projects["folders"]:
            projects["mobile"] = profile
        else:
            projects["mobile_problem"] = "The registered site is not in this project list."
    except ValueError as error:
        projects["mobile_problem"] = str(error)
    return projects


def verify(cwd, token, base=None):
    profile = registration()
    if profile["token"] != token or Path.home() / profile["folder"] != cwd:
        raise ValueError("Choose the registered mobile project again.")
    if base is not None and profile["base"] != base:
        raise ValueError("The site moved to a new commit. Review it and prepare a new mobile check.")
    return profile


def runtime(home, building):
    """The tool bootstrap creates one Node symlink. Reject redirected data mounts."""
    try:
        node = (home / ".local/node").resolve(strict=True)
        if node.parent != home / ".local/share/tako-tools" or not node.name.startswith("node-v"):
            raise ValueError
        for tool in ("bin/node", "bin/npm"):
            binary = (node / tool).resolve(strict=True)
            if not binary.is_relative_to(node) or not binary.is_file() or not os.access(binary, os.X_OK):
                raise ValueError
        mounts = [LAB / "npm-cache/_cacache"] if building else [home / ".cache/ms-playwright", LAB / "node_modules"]
        for folder in [node, *mounts]:
            info = folder.lstat()
            if (not stat.S_ISDIR(info.st_mode) or folder.resolve(strict=True) != folder
                    or info.st_uid != os.getuid() or info.st_mode & 0o022):
                raise ValueError
        return node
    except (OSError, ValueError, RuntimeError):
        raise ValueError("Check the guest Node installation, project npm cache and private Playwright folders.") from None


def sandbox(home, site, building, pair=0, *, recording=False):
    # Explicitly request each required namespace. No network, host home, SSH
    # sockets, other checkouts, browser profile, credentials or service config.
    options = [str(BWRAP), "--die-with-parent", "--new-session", "--unshare-user", "--disable-userns",
               "--unshare-net", "--unshare-pid", "--unshare-ipc", "--unshare-uts", "--cap-drop", "ALL",
               "--clearenv", "--ro-bind", "/usr", "/usr", "--symlink", "usr/bin", "/bin",
               "--symlink", "usr/lib", "/lib", "--symlink", "usr/lib64", "/lib64",
               "--ro-bind-try", "/etc/ld.so.cache", "/etc/ld.so.cache", "--proc", "/proc",
               "--dev", "/dev", "--tmpfs", "/tmp", "--dir", "/tmp/home", "--dir", "/work",
               "--setenv", "PATH", "/opt/node/bin:/usr/bin:/bin", "--setenv", "HOME", "/tmp/home",
               "--setenv", "TMPDIR", "/tmp", "--setenv", "LANG", "C.UTF-8",
               "--ro-bind", str(runtime(home, building)), "/opt/node", "--chdir", "/work"]
    if building:
        return [*options, "--bind", str(site), "/work", "--dir", "/tmp/home/.npm",
                "--ro-bind", str(LAB / "npm-cache/_cacache"), "/tmp/home/.npm/_cacache",
                "--setenv", "npm_config_offline", "true", "--setenv", "CI", "1"]
    return [*options, "--ro-bind", str(site), "/work/dist", "--ro-bind", "/etc/fonts", "/etc/fonts",
            "--ro-bind", str(home / ".cache/ms-playwright"), "/browsers",
            "--ro-bind", str(LAB / "node_modules"), "/lab/node_modules",
            "--ro-bind", str(SCRIPT), "/lab/score-pages.cjs",
            "--ro-bind", str(LAB / "pages.json"), "/lab/pages.json",
            *([] if recording else ["--ro-bind", str(LAB / "reference.json"), "/lab/reference.json"]),
            "--setenv", "PLAYWRIGHT_BROWSERS_PATH", "/browsers", "--setenv", "TAKO_CLIMB_PAIR", str(pair)]


def invoke(run, args, action, capture=False):
    """Never execute a project on the host if the isolated launch fails."""
    run.check()
    if not BWRAP.is_file():
        raise RuntimeError("Install bubblewrap on the automation VM before measuring pages")
    with tempfile.TemporaryDirectory(dir=run.root) as scratch:
        stdout, stderr = Path(scratch) / "stdout", Path(scratch) / "stderr"
        with stdout.open("wb") as out, stderr.open("wb") as err:
            try:
                proc = subprocess.Popen(args, cwd=scratch, stdin=subprocess.DEVNULL,
                                        stdout=out if capture else subprocess.DEVNULL,
                                        stderr=err, env={"PATH": "/usr/bin:/bin"}, start_new_session=True)
            except OSError:
                raise RuntimeError("Could not start the isolated mobile check") from None
        try:
            gitwork.wait_for_evaluator(run, proc, stdout, stderr)
        finally:
            gitwork.stop_group(proc)
        if proc.returncode:
            raise gitwork.EvaluatorFailed(f"{action} failed. Check the guest sandbox, offline dependencies and build.")
        if capture:
            return stdout.read_bytes()


def built_site(run, commit):
    cache = run.root / "mobile"
    cache.mkdir(mode=0o700, exist_ok=True)
    output = cache / gitwork.tree_of(run, commit)
    if output.exists():
        return output
    with tempfile.TemporaryDirectory(dir=run.root, prefix="site-") as scratch:
        root = Path(scratch) / "tree"
        root.mkdir()
        gitwork.checkout(run, commit, root)
        if (root / "dist").is_symlink() or (root / "dist").exists():
            raise gitwork.EvaluatorFailed("Use a source checkout without a committed dist directory")
        args = sandbox(Path.home(), root, True)
        if run.progress:
            run.progress("Installing locked dependencies from the project cache")
        invoke(run, [*args, "npm", "ci", "--offline", "--no-fund", "--no-audit"], "Offline dependency install")
        if run.progress:
            run.progress("Building an offline copy of the site")
        invoke(run, [*args, "npm", "run", "build"], "Site build")
        dist = root / "dist"
        if not dist.is_dir() or dist.is_symlink():
            raise gitwork.EvaluatorFailed("Missing dist directory")
        for file in dist.rglob("*"):
            kind = file.lstat().st_mode
            if not (stat.S_ISREG(kind) or stat.S_ISDIR(kind)):
                raise gitwork.EvaluatorFailed("The site build contains a link or special file")
        dist.rename(output)
    return output


def sample(run, site, phase, pair):
    args = sandbox(Path.home(), site, False, pair)
    raw = invoke(run, [*args, "node", "/lab/score-pages.cjs", phase, "--prebuilt"], "Browser sample", True)
    result = gitwork.parse_result(raw)
    if set(result["guardrails"]) != GUARDS or result["score"] is None or result["score"] <= 0:
        raise gitwork.EvaluatorFailed("Missing mobile LCP or required page checks")
    return result


def measure(run, commit, phase, pair):
    verify(run.cwd, run.config["mobile"], run.base)
    site = built_site(run, commit)
    verify(run.cwd, run.config["mobile"], run.base)
    result = sample(run, site, phase, pair)
    verify(run.cwd, run.config["mobile"], run.base)
    return result


def calibrate(run):
    run.config["direction"] = "lower"
    result = gitwork.compare(run, run.base, run.base, "search", measure=measure)
    if result.failure:
        raise RuntimeError("The mobile baseline was inconsistent")
    noise = max(abs(v) for v in result.gains)
    if noise >= 1:
        raise RuntimeError("The baseline varied too much to compare. Retry when the guest is quieter.")
    run.config["threshold"] = max(MINIMUM, noise)
    median = statistics.median(result.before + result.after)
    return f"Mobile LCP {median:,.0f} ms. Noise {noise:.1%}. Required gain {run.config['threshold']:.1%}."


def compare(run, before, after, case):
    results = gitwork.compare(run, before, after, case, measure=measure)
    if results.failure:
        return None, results.failure
    gain = results.gain
    if gain < run.config["threshold"]:
        return None, f"Mobile LCP change {gain:.1%} did not reach {run.config['threshold']:.1%}."
    if case == "holdout" and min(results.gains) <= 0:
        return None, "A reserved page did not improve."
    return results, f"Mobile LCP fell {gain:.1%} across three pairs (median gain)."


def evidence(run, sample):
    # Reveal the reserved routes to the owner after both reviews. Editing
    # agents never receive this data in their prompts or earlier run reports.
    config = json.loads(read_file(LAB / "pages.json"), object_pairs_hook=gitwork.unique_keys)
    verify(run.cwd, run.config["mobile"], run.base)
    return dict(before=sample.before, after=sample.after, threshold=run.config["threshold"],
                pages=config["holdout"])


def check_baseline(run, folder, paths, *, can_record):
    # Register only a reproducible clean build. Capture the first reference in
    # the browser sandbox, then independently recheck every route against it.
    config, identity = inputs(folder, run.base, paths)
    site = built_site(run, run.base)
    reference = LAB / "reference.json"
    if not os.path.lexists(reference):
        if not can_record:
            raise ValueError("The mobile reference is missing. Prepare the site again.")
        args = sandbox(Path.home(), site, False, recording=True)
        data = invoke(run, [*args, "node", "/lab/score-pages.cjs", "record", "--stdout"], "Page reference", True)
        routes(config, json.loads(data, object_pairs_hook=gitwork.unique_keys))
        with reference.open("xb") as output:
            output.write(data)
    if identity != inputs(folder, run.base, paths)[1]:
        raise ValueError("Setup files changed during the reference build")
    token = fingerprint(folder, run.base, paths)
    for phase in ("search", "holdout"):
        for pair in range(gitwork.PAIRS):
            result = sample(run, site, phase, pair)
            if not all(result["guardrails"].values()):
                raise ValueError(f"Check the reference for {phase} page {pair + 1}")
    return token


def rehearse(folder, paths, *, profile=None):
    """Check a clean build. An existing profile must stay pinned throughout."""
    if os.geteuid() == 0:
        raise ValueError("Run as the automation account")
    cwd = (Path.home() / folder).resolve(strict=True)
    if not re.fullmatch(r"work/[A-Za-z0-9_-][A-Za-z0-9_.-]*", folder) or cwd != Path.home() / folder:
        raise ValueError("Choose a real checkout under ~/work")
    if LAB.is_symlink() or LAB.stat().st_uid != os.getuid() or LAB.stat().st_mode & 0o022:
        raise ValueError("Use a private ~/page-speed directory")
    if profile is None and os.path.lexists(LAB / "goal.json"):
        raise ValueError("Move the old ~/page-speed/goal.json aside before preparing a new revision.")
    deadline = time.monotonic() + 1800
    base = gitwork.verify_clean(cwd, deadline)
    if profile:
        verify(cwd, profile["token"], base)
    inputs(folder, base, paths)
    with tempfile.TemporaryDirectory(prefix="page-smoke-") as scratch:
        run = gitwork.Run(cwd, base, Path(scratch), None, "", {"paths": paths}, deadline, lambda: None)
        gitwork.create_store(run)
        for path in paths:
            if not (cwd / path).is_file() or (cwd / path).is_symlink():
                raise ValueError("Approve only regular files in this checkout")
        token = check_baseline(run, folder, paths, can_record=profile is None)
    gitwork.verify_clean(cwd, deadline, base)
    if fingerprint(folder, base, paths) != token:
        raise ValueError("Setup files changed during the reference check")
    if profile and (profile != registration() or profile["token"] != token):
        raise ValueError("The registered mobile check changed during the rehearsal.")
    return base, token


def check_registered():
    profile = registration()
    base, _ = rehearse(profile["folder"], profile["paths"], profile=profile)
    print("Mobile check passed at", base[:12], "· six pages. No model calls. No task created.")


def prepare(folder, paths):
    base, token = rehearse(folder, paths)
    with (LAB / "goal.json").open("x") as manifest:
        json.dump(dict(folder=folder, base=base, paths=paths, token=token), manifest)
    print("Mobile check prepared for", folder, "at", base[:12], "· six pages passed. No task created.")


if __name__ == "__main__":
    os.umask(0o077)
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="Rebuild and check the registered site without a model")
    parser.add_argument("folder", nargs="?")
    parser.add_argument("paths", nargs="*")
    arguments = parser.parse_args()
    try:
        if arguments.check:
            if arguments.folder is not None:
                parser.error("--check uses only the registered folder and paths")
            check_registered()
        elif arguments.folder and arguments.paths:
            prepare(arguments.folder, arguments.paths)
        else:
            parser.error("Supply a folder and at least one approved file, or use --check")
    except OSError:
        sys.exit("Cannot read the project or mobile check files. Check guest paths and permissions.")
    except (RuntimeError, ValueError, gitwork.EvaluatorFailed) as error:
        sys.exit(str(error))
