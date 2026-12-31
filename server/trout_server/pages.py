"""Pages agents make for the owner. The HTML is in files; the record says whose it is and which version counts.

The brain only keeps them. What a page may reach is decided where it is shown.
"""

import hashlib
import os
import shutil
import time
import uuid

from . import memory
from .brain import Brain, one_line
from .errors import Refused
from .store import Record

MOST_BYTES = 100_000
VERSIONS = 10


def _file(brain: Brain, page_id: str, version: int):  # type: ignore[no-untyped-def]
    return brain.paths.home / "pages" / page_id / f"{version}.html"


def find(brain: Brain, me: Record | None, page_id: object) -> Record:
    page = brain.store.get("page", str(page_id))
    if page is None or me is not None and not me.get("organizer") and page["project"] != me["project"]:
        raise Refused("not_found", "no such page in your project")
    return page


def _write(brain: Brain, page_id: str, version: int, html: str) -> Record:
    """The file first. If the brain stops before the record is there, the next one of this version replaces it."""
    data = html.encode()
    if len(data) > MOST_BYTES:
        raise Refused("too_large", f"the page has {len(data)} bytes; at most {MOST_BYTES} are allowed")
    target = _file(brain, page_id, version)
    target.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fresh = target.with_suffix(".new")
    fresh.write_bytes(data)
    os.replace(fresh, target)
    return {"version": version, "size": len(data), "hash": hashlib.sha256(data).hexdigest(), "updated_at": time.time()}


def _check_secrets(*texts: str) -> None:
    """Sandtrout refuses to show such a page, and only here does its maker hear why."""
    found = next((what for text in texts if (what := memory.secret_in(text))), None)
    if found:
        raise Refused("secret", f"the page seems to contain {found}, so the user couldn't open it. Take it out and save it again")


def make(brain: Brain, me: Record | None, fields: Record) -> Record:
    _check_secrets(fields["html"], fields["title"])
    page_id = uuid.uuid4().hex[:12]
    page = {"id": page_id, "title": one_line(fields["title"], 80), "maker": me["id"] if me else None, "maker_label": me["label"] if me else None,
            "project": me["project"] if me else fields["project"], "data": [], "pinned": False, "made_at": time.time(), **_write(brain, page_id, 1, fields["html"])}
    brain.store.put("page", page)
    return {"text": f"Page {page_id}, version 1. The user can open it in Sandtrout.", "page": page}


def update(brain: Brain, me: Record | None, fields: Record) -> Record:
    page = find(brain, me, fields["page"])
    if me is not None and page["maker"] != me["id"]:
        raise Refused("not_yours", f"@{page['maker_label']} made that page, so only they can change it")
    if fields["version"] != page["version"]:
        raise Refused("changed", f"that page is at version {page['version']} by now; read it again")
    _check_secrets(fields["html"], fields.get("title", ""))
    written = _write(brain, page["id"], page["version"] + 1, fields["html"])
    page = brain.store.update("page", page["id"], **written, **({"title": one_line(fields["title"], 80)} if "title" in fields else {}))
    _file(brain, page["id"], page["version"] - VERSIONS).unlink(missing_ok=True)
    return {"text": f"Page {page['id']} is at version {page['version']}.", "page": page}


def listed(brain: Brain, me: Record | None) -> Record:
    pages = [p for p in brain.store.all("page") if me is None or me.get("organizer") or p["project"] == me["project"]]
    lines = [f"{p['id']} \"{p['title']}\" version {p['version']} by @{p['maker_label'] or 'the user'}{' · pinned' if p['pinned'] else ''}"
             f"{' · data: ' + ', '.join(p['data']) if p['data'] else ''}" for p in pages]
    return {"text": "\n".join([*lines, *_samples(brain)]) or "No pages yet.", "pages": pages}


def _samples(brain: Brain) -> list[str]:
    known = sources(brain)
    return ["Data a page can ask for with page.use_data (samples are made up):", *(f"- {name}: {sample}" for name, sample in known.items())] if known else []


def read(brain: Brain, me: Record | None, fields: Record) -> Record:
    page = find(brain, me, fields["page"])
    version = fields.get("version", page["version"])
    try:
        # Exactly what was saved, line ends too: the app checks it against the hash.
        html = _file(brain, page["id"], version).read_bytes().decode()
    except OSError:
        raise Refused("not_found", f"that page has no version {version} any more") from None
    return {"text": f"\"{page['title']}\", version {version} of {page['version']}, data: {', '.join(page['data']) or 'none'}\n{html}",
            "page": page, "version": version, "html": html}


def sources(brain: Brain) -> dict[str, str]:
    """The names of the data the owner set up in the app, with a made-up sample of each. Never a value."""
    reported = brain.store.get("app", "app")
    return {s["name"]: s["sample"] for s in reported["sources"]} if reported else {}


def pin(brain: Brain, me: Record | None, fields: Record) -> Record:
    page = brain.store.update("page", find(brain, me, fields["page"])["id"], pinned=True)
    return {"text": f"\"{page['title']}\" is pinned.", "page": page}


def use_data(brain: Brain, me: Record | None, fields: Record) -> Record:
    page = find(brain, me, fields["page"])
    page = brain.store.update("page", page["id"], data=sorted({*page["data"], *fields["data"]}))
    return {"text": f"\"{page['title']}\" may show: {', '.join(page['data'])}. It asks for data/<name>.json.", "page": page}


def unpin(brain: Brain, me: Record | None, fields: Record) -> Record:
    page = brain.store.update("page", find(brain, me, fields["page"])["id"], pinned=False)
    return {"text": f"\"{page['title']}\" isn't pinned any more.", "page": page}


def drop_data(brain: Brain, me: Record | None, fields: Record) -> Record:
    page = find(brain, me, fields["page"])
    page = brain.store.update("page", page["id"], data=[name for name in page["data"] if name not in fields["data"]])
    return {"text": f"\"{page['title']}\" may show: {', '.join(page['data']) or 'no data'}.", "page": page}


async def delete(brain: Brain, me: Record | None, fields: Record) -> Record:
    """The record first: files without one are only space, a record without files is a page that can't be opened."""
    page = find(brain, me, fields["page"])
    brain.store.remove("page", page["id"])
    shutil.rmtree(_file(brain, page["id"], 1).parent, ignore_errors=True)
    return {"text": f"\"{page['title']}\" is deleted."}
