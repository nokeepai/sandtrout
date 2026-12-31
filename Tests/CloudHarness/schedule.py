"""Swift ↔ Linux rehearsal. Only synthetic work enters the disposable guest.

Tests/CloudHarness/run.sh schedule (Mac, Docker, local image with Python 3.12 and Git).
No SSH keys, model credentials, real task databases or host home directories are mounted.
"""
import json
import os
from pathlib import Path
import select
import shutil
import subprocess
import sys
import time
import uuid

OWNERS = {65534: "/tmp/tako-isolated-home", 65533: "/tmp/tako-second-home"}
SHARED_NAME = "parallel-check"


def client():
    docker = shutil.which("docker")
    if not docker:
        raise SystemExit("Docker is required for the schedule rehearsal.")
    name = "tako-schedule-test-" + uuid.uuid4().hex[:12]
    script = Path(__file__).resolve()
    worker = script.parents[2] / "scripts" / "dedicated" / "schedule"
    image = os.environ.get("TAKO_TEST_IMAGE", "tako-schedule-test:local")
    home = OWNERS[65534]
    command = [docker, "run", "-i", "--name", name, "--init", "--rm", "--pull=never",
               "--network", "none", "--read-only", "--user", "65534:65534",
               "--tmpfs", "/tmp:rw,exec,mode=1777", "-v", f"{worker}:/check:ro",
               "-v", f"{script}:/boot.py:ro", "-e", f"HOME={home}",
               "-e", f"PATH={home}:/usr/local/bin:/usr/bin:/bin", image, "python", "-IB", "/boot.py", "--guest"]
    env = dict(os.environ, REHEARSAL_CONTAINER=name, REHEARSAL_DOCKER=docker)
    with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True) as child:
        try:
            if not select.select([child.stdout], [], [], 45)[0] or child.stdout.readline().strip() != "ready":
                raise SystemExit("The disposable worker did not start. Check the Docker image and logs.")
            subprocess.run([".build/debug/Runner"], env=env, timeout=360, check=True)
            verify_accounts(docker, name)
        finally:
            child.communicate("\n", timeout=30)
        if child.returncode:
            raise SystemExit("The worker reported a problem during cleanup or checkout verification.")
    print("The checkout stayed clean and the withdrawn note was absent.")


def verify_accounts(docker, name):
    """One worker stays busy while a separate Unix user handles the same job name."""
    for uid, phase in ((65534, "hold"), (65533, "finish"), (65534, "release")):
        subprocess.run([docker, "exec", "--user", f"{uid}:{uid}", "-e", f"HOME={OWNERS[uid]}",
                        "-e", "PATH=/usr/local/bin:/usr/bin:/bin", name,
                        "python", "-IB", "/boot.py", "--account", phase], check=True, timeout=65)
    print("Two unprivileged UIDs ran overlapping jobs. Both home and queue checks passed.")


def command(*args, data=None):
    output = subprocess.check_output([sys.executable, "-IB", "/check/tako-schedule", *args],
                                     input=json.dumps(data).encode(), timeout=30)
    return json.loads(output)


def probe():
    """The other account must finish before this account can finish."""
    if os.getuid() == 65534:
        Path("started").touch()
        wait_for(lambda: Path("released").exists())
    print(os.getuid())


def wait_for(ready):
    deadline = time.monotonic() + 90
    while not ready():
        if time.monotonic() >= deadline:
            raise RuntimeError("The disposable account did not finish in time.")
        time.sleep(0.2)


def account(phase):
    uid = os.getuid()
    home = Path.home()
    assert str(home) == OWNERS[uid] and Path("/check/tako-schedule").exists()
    if phase == "finish":
        home.mkdir(mode=0o700)
        assert not command("list")["jobs"]
    if phase != "hold":
        other = Path(OWNERS[65533 if uid == 65534 else 65534])
        assert not os.access(other, os.R_OK | os.X_OK)
        assert not os.access(other / ".tako-schedule/queue.db", os.R_OK)
    if phase != "release":
        job = command("create", data=dict(name=SHARED_NAME, cwd=".", every_minutes=1440,
                      timeout_seconds=120, argv=[sys.executable, "-IB", "/boot.py", "--probe"]))
        assert not job["enabled"]
        command("run", SHARED_NAME)
    if phase == "hold":
        wait_for(lambda: (home / "started").exists())
        return
    if phase == "release":
        assert command("status", SHARED_NAME)["job"]["last_run"]["state"] == "running"
        (home / "released").touch()
        wait_for(lambda: command("status", SHARED_NAME)["job"]["last_run"]["state"] != "running")
    else:
        assert command("serve", "--once")["ran"]
    state = command("status", SHARED_NAME)
    assert len(state["history"]) == 1 and state["history"][0]["state"] == "succeeded"
    assert not state["job"]["enabled"] and command("logs", SHARED_NAME)["log"].strip() == str(uid)
    assert (home / ".tako-schedule/queue.db").stat().st_uid == uid


def guest():
    home = Path.home()
    if str(home) != OWNERS[65534] or os.getuid() != 65534 or not Path("/check/tako-schedule").exists():
        raise SystemExit("Use the disposable container.")
    sys.path.insert(0, "/check")
    from test_automation import FAKE, EDIT, run_git, CLI

    repo = home / "work" / "site"
    home.mkdir(mode=0o700)
    repo.mkdir(parents=True)
    (home / ".codex").mkdir(mode=0o700)
    (home / ".codex/auth.json").write_text("{}")
    (home / "scenario").write_text("goal")
    fake = home / "codex"
    # The discussion waits for two steers from the Mac before answering.
    template = 'if scenario in ("steer"'
    prefix = 'if "tako-question-" in str(Path.cwd()): scenario = "steer"\n'
    fake.write_text(f"#!{sys.executable} -I\n" + FAKE.replace(template, prefix + EDIT + template))
    fake.chmod(0o700)
    (repo / "file.txt").write_text("more complex")
    run_git(repo, "init", "-q")
    run_git(repo, "add", ".")
    run_git(repo, "commit", "-qm", "base")
    worker = subprocess.Popen(CLI + ["serve"], stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL)
    try:
        for _ in range(240):
            if (home / ".tako-schedule" / "worker.lock").is_file():
                break
            assert worker.poll() is None
            time.sleep(.05)
        else:
            raise RuntimeError("Local test worker never came up")
        print("ready", flush=True)
        sys.stdin.readline()
        assert (repo / "file.txt").read_text() == "more complex"
        assert subprocess.check_output(["git", "-C", str(repo), "status", "--porcelain"]) == b""
        assert b"Withdraw before launch" not in (home / "received").read_bytes()
    finally:
        worker.terminate()
        worker.wait(timeout=8)


if __name__ == "__main__":
    if sys.argv[1:] == ["--guest"]:
        guest()
    elif sys.argv[1:2] == ["--account"]:
        account(sys.argv[2])
    elif sys.argv[1:] == ["--probe"]:
        probe()
    else:
        client()
