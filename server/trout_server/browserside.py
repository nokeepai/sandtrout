"""The MCP server `browser` in an agent's terminal, over stdio.

The browser itself is on the owner's Mac. This program answers what it can by itself, so the tools
stay when the Mac goes to sleep; for a call it asks the service for this agent's pass and talks to
the Mac through the tunnel. Screenshots are too long for the service's lines.
"""

import gzip
import http.client
import importlib.util
import json
import os
import socket
import sys
import threading
import time
from urllib.parse import urlsplit

# By its path: started with -I, Python doesn't look beside this file, and it shouldn't.
_spec = importlib.util.spec_from_file_location("agentside", os.path.join(os.path.dirname(os.path.abspath(__file__)), "agentside.py"))
agentside = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(agentside)

DESCRIBED = os.path.join(agentside.HOME, "browser.json")
# Under Codex's own 240 s, or the agent would only read "timed out".
SECONDS = 230
NO_SERVICE = "Sandtrout's server brain can't be reached now, and it knows the way to the browser. Nothing was done. Go on and try again later."
AWAY = "The browser runs on the owner's Mac, and Sandtrout can't be reached there now. Go on without it, and say what you couldn't check."
OFF = "The owner switched the makers' browser off. Go on without it, and say what you couldn't check."
UNSURE = "{what} This may or may not have happened. Look with take_snapshot before you go on."

SPEAKING = threading.Lock()
CALLS = {}


class NothingDone(Exception):
    """The Mac did not take the call, so asking again is safe."""


class Unsure(Exception):
    """The call was on its way. It may have been a click, so it is never sent again."""


def say(message):
    with SPEAKING:
        print(json.dumps({"jsonrpc": "2.0", **message}), flush=True)


def described():
    try:
        with open(DESCRIBED, encoding="utf-8") as file:
            return json.load(file)
    except (OSError, ValueError):
        return {}


def ask_for_pass():
    line = agentside.Line(15)
    try:
        return line.ask("browser.pass", {})
    finally:
        line.close()


def send(way, message, held):
    """One request, never repeated here. http.client knows no proxy and follows no redirect."""
    url = urlsplit(way["url"])
    connection = http.client.HTTPConnection(url.hostname, url.port, timeout=SECONDS)
    try:
        try:
            connection.connect()
        except OSError:
            raise NothingDone from None
        held["socket"] = connection.sock
        if held.get("cancelled"):
            raise NothingDone
        # A limit for the whole answer; the socket's own starts again with every piece that comes.
        limit = threading.Timer(SECONDS, hang_up, [held])
        limit.daemon = True
        limit.start()
        try:
            connection.request("POST", url.path, json.dumps(message).encode(),
                               {**way["headers"], "Content-Type": "application/json", "Accept": "application/json", "Accept-Encoding": "gzip"})
            answer = connection.getresponse()
            body = answer.read()
        except (OSError, http.client.HTTPException):
            raise Unsure from None
        finally:
            limit.cancel()
        if answer.status in (401, 403):
            raise NothingDone
        if answer.status == 404:
            raise ValueError(OFF)
        if answer.status >= 500:
            raise Unsure(f"Sandtrout on the Mac had an error ({answer.status}).")
        try:
            reply = json.loads(gzip.decompress(body) if answer.getheader("Content-Encoding") == "gzip" else body)
        except (OSError, EOFError, ValueError):
            raise Unsure from None
        if not isinstance(reply, dict) or not {"result", "error"} & set(reply):
            raise Unsure
        return {key: reply[key] for key in ("result", "error") if key in reply}
    finally:
        connection.close()


def hang_up(held):
    try:
        held["socket"].shutdown(socket.SHUT_RDWR)
    except (KeyError, OSError):
        pass


def failed(text):
    return {"result": {"content": [{"type": "text", "text": text}], "isError": True}}


def unsure(what=""):
    return UNSURE.format(what=what or "The connection to the Mac broke.")


def call(message, held):
    try:
        for is_last in (False, True):
            try:
                return send(ask_for_pass(), message, held)
            except NothingDone:
                if is_last or held.get("cancelled"):
                    return failed(AWAY)
                time.sleep(0.5)  # the Mac may be giving a new pass right now
    except Unsure as why:
        return failed(unsure(str(why)))
    except ValueError as refusal:
        return failed(str(refusal))
    except (OSError, EOFError):
        return failed(NO_SERVICE)


def answer(message, held):
    try:
        reply = call(message, held)
    except Exception:  # noqa: BLE001 - whatever it was, the agent gets an answer and not a dead tool
        reply = failed(unsure())
    CALLS.pop(message["id"], None)
    say({"id": message["id"], **reply})


def by_itself(message):
    method = message.get("method")
    if method == "initialize":
        version = (message.get("params") or {}).get("protocolVersion") or "2025-06-18"
        return {"result": {"protocolVersion": version, "capabilities": {"tools": {"listChanged": True}},
                           "serverInfo": {"name": "browser", "version": "1"}, "instructions": described().get("instructions", "")}}
    if method == "tools/list":
        return {"result": {"tools": described().get("tools", [])}}
    if method == "ping":
        return {"result": {}}
    return {"error": {"code": -32601, "message": "not supported"}}


def changed_at():
    try:
        return os.stat(DESCRIBED).st_mtime_ns
    except OSError:
        return None


def watch(seen):
    while True:
        time.sleep(3)
        now = changed_at()
        if now != seen:
            seen = now
            say({"method": "notifications/tools/list_changed"})


def cancel(params):
    held = CALLS.get(params.get("requestId"))
    if held is not None:
        held["cancelled"] = True
        hang_up(held)


def main():
    seen = changed_at()
    for line in sys.stdin.buffer:
        try:
            message = json.loads(line)
        except ValueError:
            continue
        if not isinstance(message, dict):
            continue
        method = message.get("method")
        if method == "notifications/cancelled":
            cancel(message.get("params") or {})
        elif method == "notifications/initialized":
            threading.Thread(target=watch, args=(seen,), daemon=True).start()
        elif message.get("id") is None:
            continue
        elif method == "tools/call":
            held = CALLS.setdefault(message["id"], {})
            threading.Thread(target=answer, args=(message, held), daemon=True).start()
        else:
            say({"id": message["id"], **by_itself(message)})


if __name__ == "__main__":
    main()
