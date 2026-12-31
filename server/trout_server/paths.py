"""Where the brain keeps its files. TAKO_BRAIN_HOME moves all of them, so a test never meets the real one."""

import os
import stat
from dataclasses import dataclass
from pathlib import Path

from . import legacy_names, names


@dataclass(frozen=True)
class Paths:
    home: Path

    @property
    def database(self) -> Path: return self.home / "brain.db"

    @property
    def secret(self) -> Path: return self.home / "secret"

    @property
    def lock(self) -> Path: return self.home / "lock"

    @property
    def client_socket(self) -> Path: return self.home / "client.sock"

    @property
    def agent_socket(self) -> Path: return self.home / "agent.sock"

    @property
    def browser(self) -> Path: return self.home / "browser.json"

    @property
    def spool(self) -> Path: return self.home / "spool"

    @property
    def rejected(self) -> Path: return self.home / "rejected"

    @property
    def runtime(self) -> Path: return self.home / "runtime"

    @property
    def backups(self) -> Path: return self.home / "backups"

    @property
    def client_token(self) -> Path: return self.home / "cli-token"

    @property
    def config(self) -> Path: return self.home / "config.json"


def default_home() -> Path:
    named = os.environ.get("TAKO_BRAIN_HOME")
    if named:
        return Path(named)
    return usual_home()


def usual_home() -> Path:
    """Where the systemd service keeps them: it is started without TAKO_BRAIN_HOME."""
    state = os.environ.get("XDG_STATE_HOME") or str(Path.home() / ".local/state")
    return Path(state) / legacy_names.STATE_FOLDER


def prepare(home: Path) -> Paths:
    """Makes the folders, readable by this user only, and refuses ones somebody else could have planted."""
    paths = Paths(home)
    for folder in (paths.home, paths.spool, paths.rejected, paths.runtime, paths.backups):
        folder.mkdir(mode=0o700, parents=True, exist_ok=True)
        info = folder.lstat()
        if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid():
            raise SystemExit(f"{names.spoken()}: {folder} is not a folder of this user")
        folder.chmod(0o700)
    # Linux allows 107 bytes; a longer one fails with a message that doesn't say why.
    if len(os.fsencode(paths.client_socket)) > 107:
        raise SystemExit(f"{names.spoken()}: the folder name {home} is too long for a socket; set TAKO_BRAIN_HOME to a shorter one")
    return paths
