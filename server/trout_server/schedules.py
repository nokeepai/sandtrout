"""Scheduled agents, through the server's own scheduler (`trout-schedule`). A task runs `trout-server run`.

The scheduler knows when; the brain keeps what it was told to run, because the scheduler doesn't say.
"""

import asyncio
import hashlib
import json
import shutil
import time
from pathlib import Path

from . import legacy_names, names
from .brain import Brain, Config, age, one_line
from .errors import Refused
from .store import Record

PATIENCE = 20.0
WEEK = ("mon", "tue", "wed", "thu", "fri", "sat", "sun")
# install.sh puts the scheduler next to the brain, so both are always of one version.
OWN = Path(__file__).resolve().parent.parent / "schedule" / legacy_names.SCHEDULE_FILE


async def _call(brain: Brain, *words: str, given: Record | None = None) -> Record:
    command = brain.config.programs.get(legacy_names.SCHEDULER) or [str(OWN) if OWN.exists() else shutil.which(names.SCHEDULER) or ""]
    if not command[0]:
        raise Refused("unavailable", "the scheduler isn't installed on this server")
    try:
        process = await asyncio.create_subprocess_exec(*command, *words, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE)
    except OSError as error:
        raise Refused("unavailable", f"the scheduler doesn't start: {error}") from None
    try:
        out, err = await asyncio.wait_for(process.communicate(json.dumps(given).encode() if given else b""), PATIENCE)
    except TimeoutError:
        process.kill()
        await process.wait()
        raise RuntimeError("the scheduler didn't answer") from None
    try:
        answer = json.loads(out if process.returncode == 0 else err)
    except ValueError:
        raise Refused("unavailable", f"the scheduler failed: {one_line(err.decode(errors='replace'), 200)}") from None
    if process.returncode != 0:
        said = str(answer.get("error"))
        raise Refused("not_found" if said.startswith("No job named") else "refused", f"the scheduler says: {one_line(said, 300)}")
    return answer


def signed_in(config: Config, kind: str) -> bool:
    """Only whether the CLI's own login file is there, never what it says."""
    given = {**config.environment.get("all", {}), **config.environment.get(kind, {})}
    places = {"claude": ("CLAUDE_CONFIG_DIR", "~/.claude", ".credentials.json"), "codex": ("CODEX_HOME", "~/.codex", "auth.json"),
              "agy": ("", "~/.gemini/antigravity-cli", "antigravity-oauth-token-unified")}
    variable, usual, file = places[kind]
    folder = Path(given.get(variable, usual).replace("$HOME", "~")).expanduser()
    return kind in config.programs or any(name.endswith(("_API_KEY", "_OAUTH_TOKEN")) for name in given) or (folder / file).exists()


def in_home(project: str) -> str:
    try:
        return str(Path(project).resolve().relative_to(Path.home().resolve()))
    except ValueError:
        raise Refused("bad_request", f"{project} isn't in the home folder, so nothing can be scheduled there") from None


def version_of(job: Record, record: Record | None) -> str:
    what = [job.get("when") or job["every_minutes"], job["timeout_seconds"], record and record["kind"], record and record["brief"]]
    return hashlib.sha256(json.dumps(what).encode()).hexdigest()[:12]


async def look(brain: Brain, me: Record | None, name: str) -> tuple[Record, Record]:
    """The scheduler's view of a task and the brain's. Only a task the brain made, in a project the caller may see."""
    record = brain.store.get("schedule", name)
    if record is None or me is not None and not me.get("organizer") and record["project"] != me["project"]:
        raise Refused("not_found", f"no schedule {name} in your project that was made here")
    return (await _call(brain, "status", name))["job"], record


def check_version(job: Record, record: Record, wanted: str) -> None:
    now = version_of(job, record)
    if wanted != now:
        raise Refused("changed", f"{record['id']} is at version {now} by now; look at it again")


def is_busy(job: Record) -> bool:
    return job["queued"] or bool(job["last_run"] and job["last_run"]["state"] == "running")


def when_of(job: Record) -> Record:
    """As in the action's own field. A task at a time of day also names minutes, for clients that know nothing else."""
    return job.get("when") or {"every_minutes": job["every_minutes"]}


def _days(days: list[str]) -> str:
    known = {WEEK: "every day", WEEK[:5]: "Monday to Friday", WEEK[5:]: "Saturday and Sunday"}
    return known.get(tuple(days)) or ", ".join(day.capitalize() for day in days)


def when_text(when: Record, stop_after: int) -> str:
    if "at" in when:
        return f"at {when['at']} {_days(when['days'])} ({when['zone']}), {_at_most(stop_after)}"
    every = when["every_minutes"]
    often = f"every {every // 1440} days" if every % 1440 == 0 and every > 1440 else "every day" if every == 1440 else \
        f"every {every // 60} hours" if every % 60 == 0 and every > 60 else "every hour" if every == 60 else "every minute" if every == 1 else f"every {every} minutes"
    return f"{often}, {_at_most(stop_after)}"


def _at_most(minutes: int) -> str:
    return f"at most {minutes} minute{'' if minutes == 1 else 's'} each time"


def _job(brain: Brain, name: str, project: str, kind: str, brief: str, when: Record, stop_after: int, enabled: bool) -> Record:
    link = Path.home() / ".local/bin" / names.PROGRAM  # stays the same over updates
    program = str(link if link.exists() else Path(__file__).resolve().parent.parent / "bin" / names.PROGRAM)
    return {"name": name, "cwd": in_home(project), **({"when": when} if "at" in when else when), "timeout_seconds": stop_after * 60, "enabled": enabled,
            "argv": [program, "--home", str(brain.paths.home), "run", kind, "--label", name], "stdin": brief}


async def exists(brain: Brain, name: str) -> bool:
    try:
        await _call(brain, "status", name)
    except Refused as refusal:
        if refusal.code == "not_found":
            return False
        raise
    return True


async def create(brain: Brain, me: Record | None, fields: Record) -> Record:
    job = _job(brain, fields["name"], fields["project"], fields["kind"], fields["brief"], fields["when"], fields["stop_after"], True)
    async with brain.scheduling:
        if await exists(brain, fields["name"]):
            raise Refused("name_taken", f"there already is a schedule {fields['name']}")
        # Known here first: a task the scheduler has and the brain doesn't could be changed by nobody.
        brain.store.put("schedule", {"id": fields["name"], "project": fields["project"], "kind": fields["kind"], "brief": fields["brief"],
                                     "made_by": me["label"] if me else None, "made_at": time.time()})
        try:
            made = await _call(brain, "create", given=job)
        except Refused:
            brain.store.remove("schedule", fields["name"], "refused")
            raise
    return {"text": f"{fields['name']} is on: {when_text(fields['when'], fields['stop_after'])}.", "schedule": made}


async def was_created(brain: Brain, fields: Record) -> bool:
    return await exists(brain, fields["name"])


async def change(brain: Brain, me: Record | None, fields: Record) -> Record:
    async with brain.scheduling:
        return await _change(brain, me, fields)


async def _change(brain: Brain, me: Record | None, fields: Record) -> Record:
    job, record = await look(brain, me, fields["name"])
    check_version(job, record, fields["version"])
    kind, brief = fields.get("kind", record["kind"]), fields.get("brief", record["brief"])
    when, stop_after = fields.get("when", when_of(job)), fields.get("stop_after", max(1, job["timeout_seconds"] // 60))
    made = await _call(brain, "put", given=_job(brain, record["id"], record["project"], kind, brief, when, stop_after, job["enabled"]))
    record = brain.store.put("schedule", {**record, "kind": kind, "brief": brief})
    return {"text": f"{record['id']} is changed, version {version_of(made, record)}: {when_text(when, stop_after)}.", "schedule": made}


async def _manage(brain: Brain, me: Record | None, fields: Record, action: str, said: str) -> Record:
    job, record = await look(brain, me, fields["name"])
    if "version" in fields:
        check_version(job, record, fields["version"])
    # The id is only good for the task exactly as it was just read.
    made = await _call(brain, "manage", record["id"], given={"action": action, "control_id": job["control_id"]})
    return {"text": f"{record['id']} {said}.", "schedule": made}


async def pause(brain: Brain, me: Record | None, fields: Record) -> Record:
    job, record = await look(brain, me, fields["name"])
    return await _manage(brain, me, fields, "disable", "is paused") if job["enabled"] else {"text": f"{record['id']} is paused already."}


async def resume(brain: Brain, me: Record | None, fields: Record) -> Record:
    return await _manage(brain, me, fields, "enable", "is on again")


async def run_now(brain: Brain, me: Record | None, fields: Record) -> Record:
    return await _manage(brain, me, fields, "run", "runs as soon as the scheduler is free")


async def delete(brain: Brain, me: Record | None, fields: Record) -> Record:
    async with brain.scheduling:
        try:
            job, record = await look(brain, me, fields["name"])
        except Refused as refusal:
            if refusal.code != "not_found" or brain.store.get("schedule", fields["name"]) is None:
                raise
            # Removed by hand in the scheduler: only what the brain knew of it is left.
            brain.store.remove("schedule", fields["name"])
            return {"text": f"{fields['name']} is deleted."}
        if is_busy(job):
            raise Refused("running", f"{record['id']} runs or waits to run right now; delete it when it is done")
        if job["enabled"]:  # the scheduler removes only what can't start meanwhile
            await _manage(brain, me, {"name": record["id"]}, "disable", "is paused")
        await _call(brain, "remove", record["id"])
        brain.store.remove("schedule", record["id"])
    return {"text": f"{record['id']} is deleted."}


async def listed(brain: Brain, me: Record | None, fields: Record) -> Record:
    answer, shown = await _call(brain, "list"), []
    for job in answer["jobs"]:
        record = brain.store.get("schedule", job["name"])
        if me is None or me.get("organizer") or record and record["project"] == me["project"]:
            shown.append({**job, "kind": record and record["kind"], "brief": record and record["brief"], "project": record and record["project"],
                          "version": version_of(job, record), "signed_in": signed_in(brain.config, record["kind"]) if record else None})
    lines = [_line(job) for job in shown] + ([] if answer["worker_online"] else ["The scheduler's worker isn't running, so nothing starts."])
    return {"text": "\n".join(lines) or "No schedules in your project.", "schedules": shown, "worker_online": answer["worker_online"]}


def _line(job: Record) -> str:
    last = job["last_run"]
    ran = f"last run {last['state']} {age(last['started_at'])} ago" if last else "never ran"
    state = "on" if job["enabled"] else f"paused after {job['failures']} failures in a row" if job.get("paused_by_failures") else "paused"
    following = ", waits its turn and runs next" if job["queued"] else f", next in {max(0, int(job['next_at'] - time.time()) // 60)} min" if job["next_at"] else ""
    what = f" · {job['kind']}: {one_line(job['brief'], 100)}" if job["kind"] else " · not made here, so it can only be looked at"
    return f"{job['name']} [{state}] version {job['version']} · {when_text(when_of(job), job['timeout_seconds'] // 60)}{following} · {ran}{what}"


async def result(brain: Brain, me: Record | None, fields: Record) -> Record:
    job, record = await look(brain, me, fields["name"])
    last = await _call(brain, "logs", record["id"])
    run = last["run"]
    said = f"{run['state']} {age(run['finished_at'] or run['started_at'])} ago" if run else "It never ran"
    log = "\n".join(part for part in (last["log"][-4000:], _cut_off(brain, record["id"], run)) if part)
    return {"text": f"{record['id']}: {said}\n{log}", "run": run, "log": log, "schedule": job}


def _cut_off(brain: Brain, name: str, run: Record | None) -> str | None:
    """What an agent was at when its time was up. Its command was killed, so nothing of it is in the log."""
    if run is None or run["state"] != "timed_out":
        return None
    agent = next((a for a in brain.store.all("agent") if a.get("run") == name and a["created_at"] >= run["started_at"]), None)
    if agent is None:
        return None
    asked = [a for a in brain.store.all("approval") if a["agent"] == agent["id"] 
             and (a["state"] in ("pending", "expired") or a["reason"] == "the agent ended")]
    if asked:
        return f"Its time was up while it waited for your answer to: {max(asked, key=lambda a: a['created_at'])['summary']}"
    return f"Its time was up. Its last words: {agent['last_reply']}" if agent["last_reply"] else "Its time was up before it was done."
