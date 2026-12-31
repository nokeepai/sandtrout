"""The running service: two sockets, one loop that keeps everything moving, and a clean end."""

import asyncio
import contextlib
import fcntl
import json
import logging
import os
import signal
import socket
import sys
import time
from collections.abc import Awaitable, Callable, Coroutine
from pathlib import Path
from typing import Any

from . import ACTIONS, CAPABILITIES, ORGANIZER, PROTOCOL, VERSION, access, actions, agents, approvals, board, browser, delivery, facts, desk, messages, methods, names, plan, runs, signals, watch
from .brain import Brain, load_config, load_secret, log
from .errors import Refused
from .paths import Paths, prepare
from .store import copy_database, ACTION_KINDS, BOARD_KINDS, Event, KEEP_DAYS, KINDS, ORGANIZER_KINDS, Record, Store
from .tmux import Tmux, TmuxError

LONGEST_LINE = 1024 * 1024
HELLO_SECONDS = 10
BACKUPS_KEPT = 7

Reply = Callable[[Record], Awaitable[None]]


# One connection

def _check_hello(message: Record) -> Record:
    params = message.get("params")
    if message.get("method") != "hello" or not isinstance(params, dict):
        raise Refused("hello_first", "the first line must be hello")
    if params.get("protocol") != PROTOCOL:
        raise Refused("unsupported_protocol", f"this brain speaks protocol {PROTOCOL}", protocol=PROTOCOL, server_version=VERSION)
    return params


async def _read(reader: asyncio.StreamReader) -> Record | None:
    line = await reader.readline()
    if not line.endswith(b"\n"):
        return None
    try:
        message = json.loads(line)
    except ValueError:
        message = None
    if not isinstance(message, dict):
        raise Refused("bad_request", "send one JSON object per line")
    return message


def _sender(writer: asyncio.StreamWriter) -> Reply:
    lock = asyncio.Lock()

    async def send(message: Record) -> None:
        async with lock:
            writer.write(json.dumps(message, ensure_ascii=False, separators=(",", ":")).encode() + b"\n")
            await writer.drain()
    return send


async def _answer(send: Reply, message: Record, handle: Callable[[str, Record], Awaitable[Record]]) -> None:
    reply: Record = {"id": message.get("id")}
    try:
        params = message.get("params") or {}
        if not isinstance(params, dict):
            raise Refused("bad_request", "params must be an object")
        reply["result"] = await handle(str(message.get("method")), params)
    except Refused as refusal:
        reply["error"] = refusal.as_json()
    except ConnectionError:
        raise
    except UnicodeEncodeError:
        reply["error"] = {"code": "bad_request", "message": "the text has half a character in it, such as half an emoji; send it again without"}
    except Exception:
        log.exception("%s failed", message.get("method"))
        reply["error"] = {"code": "internal", "message": "the brain couldn't do that; its log says why"}
    await send(reply)


class Feed:
    """Wakes the windows that follow the log. Each reads from the database at its own pace, so a slow
    one costs no memory and can't miss a number."""

    def __init__(self) -> None:
        self._news = asyncio.Event()

    def ring(self, _events: list[Event]) -> None:
        self._news.set()
        self._news = asyncio.Event()

    async def follow(self, brain: Brain, after: int, send: Reply, client_id: str) -> None:
        while True:
            news = self._news
            events = brain.store.events_after(after)
            for event in events:
                await send({"event": event})
                after = event["seq"]
            if not events:
                await news.wait()
                if not any(c["id"] == client_id for c in brain.store.clients()):
                    return


def _capabilities(brain: Brain) -> list[str]:
    return [*CAPABILITIES, *([ORGANIZER] if brain.config.organizer else []), *(ACTIONS if brain.config.actions else ())]


# Questions that wait for git or read many files. Answered beside the rest: the owner's messages and
# answers never wait behind them.
SLOW_QUESTIONS = {"agent.work", "agent.changes", "agent.closed"}
MOST_BESIDE = 4


async def _beside(answer: Awaitable[None]) -> None:
    # A window that left is noticed by the loop that reads it.
    with contextlib.suppress(ConnectionError):
        await answer


async def serve_window(brain: Brain, feed: Feed, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
    send = _sender(writer)
    async with asyncio.timeout(HELLO_SECONDS):
        hello = await _read(reader)
    if hello is None:
        return
    pid, uid = access.peer(writer.get_extra_info("socket"))
    if uid != os.getuid():
        raise Refused("unauthorized", "another user's process")
    access.refuse_agents(brain, pid)
    client = access.client(brain, _check_hello(hello).get("token"))
    await send({"id": hello.get("id"), "result": {"protocol": PROTOCOL, "server_version": VERSION, "capabilities": _capabilities(brain),
                                                  "epoch": brain.store.epoch, "head": brain.store.head, "client": client["label"]}})
    following: asyncio.Task[None] | None = None

    async def handle(method: str, params: Record) -> Record:
        nonlocal following
        if not any(c["id"] == client["id"] for c in brain.store.clients()):
            raise Refused("unauthorized", "this window was removed")
        if method == "subscribe":
            after = params.get("after")
            if type(after) is not int or following:
                raise Refused("bad_request", "subscribe once per connection, after a number")
            brain.store.check_cursor(str(params.get("epoch")), after)
            following = asyncio.create_task(_follow(after))
            return {"head": brain.store.head}
        if method == "browser.offer":  # it belongs to this connection and ends with it
            return browser.offer(brain, writer, params)
        if method not in methods.WINDOW:
            raise Refused("unknown_method", f"no method {method[:60]}")
        work = methods.WINDOW[method](brain, client, params)
        return await (_while_there(work, reader) if method == "agent.run" else work)

    async def _follow(after: int) -> None:
        await asyncio.sleep(0)  # the answer to subscribe goes first
        # However it ends, the window must notice: one that stays connected and hears nothing is worse.
        try:
            await feed.follow(brain, after, send, client["id"])
        except ConnectionError:
            pass
        except Exception:
            log.exception("a window can't be fed any more")
        finally:
            writer.close()
    browser.connected(brain, writer)
    beside: set[asyncio.Task[None]] = set()
    try:
        while (message := await _read(reader)) is not None:
            if message.get("method") in SLOW_QUESTIONS and len(beside) < MOST_BESIDE:
                task = asyncio.create_task(_beside(_answer(send, message, handle)))
                beside.add(task)
                task.add_done_callback(beside.discard)
            else:
                await _answer(send, message, handle)
    finally:
        for task in list(beside):
            task.cancel()
        browser.gone(brain, writer)
        if following:
            following.cancel()


async def serve_agent(brain: Brain, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
    send = _sender(writer)
    async with asyncio.timeout(HELLO_SECONDS):
        hello = await _read(reader)
    if hello is None:
        return
    if access.peer(writer.get_extra_info("socket"))[1] != os.getuid():
        raise Refused("unauthorized", "another user's process")
    params = _check_hello(hello)
    agent_id = access.agent(brain, params.get("agent"), params.get("token"))["id"]
    await send({"id": hello.get("id"), "result": {"protocol": PROTOCOL}})

    async def handle(method: str, args: Record) -> Record:
        me = access.agent(brain, agent_id, params.get("token"))
        if method == "tool":
            work = methods.agent_tool(brain, me, args)
            return await (_while_there(work, reader) if args.get("name") == "wait_for" else work)
        if method == "browser.pass":
            return await browser.pass_of(brain, agent_id)
        if method == "approval.request":
            return await _while_there(approvals.wait(brain, approvals.ask(brain, me, args)), reader)
        raise Refused("unknown_method", "makers can't do that")
    while (message := await _read(reader)) is not None:
        await _answer(send, message, handle)


async def _while_there(work: Coroutine[Any, Any, Record], reader: asyncio.StreamReader) -> Record:
    """Waits for the answer, or for whoever asked to go away: they say nothing more while they wait."""
    answer = asyncio.create_task(work)
    gone = asyncio.create_task(reader.read(1))
    try:
        await asyncio.wait({answer, gone}, return_when=asyncio.FIRST_COMPLETED)
        if not answer.done():
            raise ConnectionError("it left")
        return answer.result()
    finally:
        answer.cancel()
        gone.cancel()
        await asyncio.gather(answer, gone, return_exceptions=True)


def _connection(serve: Callable[[asyncio.StreamReader, asyncio.StreamWriter], Awaitable[None]]) -> Callable[..., Awaitable[None]]:
    async def run(reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        try:
            await serve(reader, writer)
        except Refused as refusal:
            with contextlib.suppress(OSError):
                await _sender(writer)({"id": None, "error": refusal.as_json()})
        except (OSError, TimeoutError, ValueError, asyncio.IncompleteReadError):
            pass  # it hung up, said nothing, or sent a line without an end
        except asyncio.CancelledError:
            pass
        except Exception:
            log.exception("a connection failed")
        finally:
            writer.close()
    return run


# Keeping things moving

async def _every(seconds: float, what: str, step: Callable[[], Awaitable[None]]) -> None:
    while True:
        try:
            await step()
        except Exception:
            log.exception("%s failed; trying again", what)
            await asyncio.sleep(1)
        await asyncio.sleep(seconds)


def _notify(state: str) -> None:
    """Tells systemd. A brain that hangs stops saying so and is started again."""
    address = os.environ.get("NOTIFY_SOCKET")
    if address:
        with contextlib.suppress(OSError), socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as notify:
            notify.sendto(state.encode(), "\0" + address[1:] if address.startswith("@") else address)


async def _quick(brain: Brain) -> None:
    # Everything that waits is stored before a message is typed: a hook may say that it arrived.
    while signals.take_in(brain) == signals.BATCH:
        await asyncio.sleep(0)
    signals.tick(brain, time.time())
    board.tick(brain, time.time())
    approvals.tick(brain, time.time())
    runs.tick(brain, time.time())
    if brain.config.actions:
        actions.tick(brain, time.time())
    if brain.config.organizer:
        plan.tick(brain)
        desk.tick(brain)
    delivery.tick(brain)
    _notify("WATCHDOG=1")


async def backup_now(brain: Brain, why: str) -> Path:
    target = brain.paths.backups / f"{time.strftime('%Y%m%d-%H%M%S')}-{why}.db"
    await asyncio.to_thread(copy_database, brain.paths.database, target)
    for old in sorted(brain.paths.backups.glob("*.db"))[:-BACKUPS_KEPT]:
        old.unlink()
    return target


async def _daily(brain: Brain) -> None:
    now = time.time()
    newest = max((f.stat().st_mtime for f in brain.paths.backups.glob("*.db")), default=0)
    if now - newest > 86_400:
        await backup_now(brain, "daily")
    forget_old(brain, now)
    brain.store.trim(now)


def forget_old(brain: Brain, now: float) -> None:
    """Finished things go with the history they belong to. What is open or running never does."""
    before = now - KEEP_DAYS * 86_400
    with brain.store.change():
        for reply in brain.store.all("reply"):
            if reply["at"] < before:
                brain.store.remove("reply", reply["id"], "old")
        for message in brain.store.all("message"):
            if message["state"] not in messages.OPEN and message["state_at"] < before:
                brain.store.remove("message", message["id"], "old")
        for approval in brain.store.all("approval"):
            if approval["state"] != "pending" and approval["created_at"] < before:
                brain.store.remove("approval", approval["id"], "old")
        for agent in brain.store.all("agent"):
            if not agents.is_live(agent) and not agent["keep"] and agent["state_since"] < before:
                agents.forget(brain, agent, "old")


async def recover(brain: Brain) -> None:
    """After any stop: finish what was begun. What the agents said meanwhile is read first."""
    while signals.take_in(brain):
        pass
    try:
        running = await brain.tmux.panes()
    except TmuxError as error:
        log.warning("tmux can't be asked yet: %s", error)
        return
    for agent in brain.store.all("agent"):
        if not agents.is_live(agent):
            continue
        # One that was never launched is started by the watch.
        if agent["launched"] and agent["tmux"] not in running:
            agents.lost(brain, agent, "its terminal is gone; the server probably restarted")
    agents.bring_back(brain, 0)


# Start and stop

def open_brain(home: Path) -> Brain:
    paths = prepare(home)
    config = load_config(paths)
    in_scope = bool(os.environ.get("TAKO_BRAIN_SYSTEMD"))
    brain = Brain(Store(paths.database), paths, Tmux(config.tmux_socket, paths.home / "tmux.conf", in_scope), config, load_secret(paths))
    brain.store.shown = (*KINDS, *BOARD_KINDS, *(ORGANIZER_KINDS if config.organizer else ()), *(ACTION_KINDS[:2] if config.actions else ()))
    access.ensure_command_line(brain)
    agents.settle_names(brain)
    return brain


GIVES_UP = 75  # the unit doesn't start it again after this


def _only_one(paths: Paths) -> int:
    handle = os.open(paths.lock, os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        print(f"{names.spoken()}: already running for {paths.home}, so this second one stops", file=sys.stderr)
        raise SystemExit(GIVES_UP) from None
    return handle


async def _listen(path: Path, serve: Callable[..., Awaitable[None]]) -> asyncio.Server:
    path.unlink(missing_ok=True)
    server = await asyncio.start_unix_server(serve, str(path), limit=LONGEST_LINE)  # type: ignore[arg-type]
    path.chmod(0o600)
    return server


async def run(home: Path) -> None:
    os.umask(0o077)
    lock = _only_one(prepare(home))
    brain, feed, stop = open_brain(home), Feed(), asyncio.Event()
    brain.store.on_events = feed.ring
    for number in (signal.SIGTERM, signal.SIGINT):
        asyncio.get_running_loop().add_signal_handler(number, stop.set)
    await recover(brain)
    if brain.config.actions:
        await actions.recover(brain)
    servers = [await _listen(brain.paths.agent_socket, _connection(lambda r, w: serve_agent(brain, r, w))),
               await _listen(brain.paths.client_socket, _connection(lambda r, w: serve_window(brain, feed, r, w)))]
    loops = [asyncio.create_task(_every(0.2, "the main step", lambda: _quick(brain))),
             asyncio.create_task(_every(2, "watching the terminals", lambda: watch.tick(brain))),
             asyncio.create_task(_every(5, "reading what the makers used", lambda: facts.tick(brain))),
             asyncio.create_task(_every(3600, "the daily upkeep", lambda: _daily(brain)))]
    _notify("READY=1")
    log.info("%s %s is up in %s", names.PROGRAM, VERSION, home)
    await stop.wait()
    log.info("stopping; the makers keep running")
    for server in servers:
        server.close()
    everything = [*loops, *brain.tasks]
    for task in everything:
        task.cancel()
    await asyncio.gather(*everything, return_exceptions=True)
    brain.store.close()
    os.close(lock)


def serve(home: Path) -> None:
    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(message)s")
    asyncio.run(run(home))
