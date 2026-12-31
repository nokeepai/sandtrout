"""Records fixtures/protocol-1.jsonl from a real run with the stand-in CLI, then replaces everything
that names a person, a machine or a secret. Run it again when the protocol grows:

    python3 tests/record_fixture.py
"""

import json
import re

from harness import SERVER, BrainCase, Window


class Recorder(BrainCase):
    def runTest(self):
        lines = []
        token = self.window().do("client.add", name="mac")["token"]

        def talk(window, method, note=None, **params):
            if method not in ("hello", "snapshot", "subscribe"):
                params["request_id"] = f"request-{len(lines):04d}"
            if note:
                lines.append({"note": note})
            lines.append({"from": "window", "message": {"id": window.number + 1, "method": method, "params": params}})
            before = len(window.events)
            reply = window.ask(method, **params)
            lines.extend({"from": "brain", "message": {"event": e}} for e in window.events[before:])
            lines.append({"from": "brain", "message": reply})
            return reply.get("result", reply)

        def follow(window, check):
            while not window.events or not check(window.events[-1]):
                lines.append({"from": "brain", "message": window.next()})
        mac = Window(self.home, token, hello=False)
        self.windows.append(mac)
        talk(mac, "hello", "A window signs in, takes a snapshot and follows the log.", protocol=1, token=token)
        now = talk(mac, "snapshot")
        talk(mac, "subscribe", epoch=now["epoch"], after=now["seq"])
        agent = talk(mac, "agent.start", kind="claude", label="api", cwd=str(self.work), task="approve npm publish")["agent"]
        follow(mac, lambda e: e["type"] == "approval.changed")
        asked = mac.events[-1]["data"]["id"]
        talk(mac, "approval.answer", "The first answer wins.", approval=asked, decision="deny", reason="Not today")
        talk(mac, "approval.answer", "A second answer is told who was first.", approval=asked, decision="allow")
        follow(mac, lambda e: e["type"] == "agent.changed" and e["data"]["state"] == "idle" and e["data"]["last_reply"])
        talk(mac, "group.create", name="release", members=[agent["id"]], lead=agent["id"])
        talk(mac, "message.send", to="#release", text="work 0.1")
        follow(mac, lambda e: e["type"] == "message.changed" and e["data"]["state"] == "read")
        last = mac.events[-3]["seq"]
        again = Window(self.home, token, hello=False)
        self.windows.append(again)
        talk(again, "hello", f"A new connection after an absence. The window had applied everything up to {last}.", protocol=1, token=token)
        talk(again, "subscribe", epoch=now["epoch"], after=last)
        follow(again, lambda e: e["seq"] >= last + 2)
        third = Window(self.home, token, hello=False)
        self.windows.append(third)
        talk(third, "hello", "The database was replaced meanwhile: take a new snapshot.", protocol=1, token=token)
        talk(third, "subscribe", epoch="00000000-0000-0000-0000-00000000dead", after=last)
        talk(third, "snapshot")
        text = "\n".join(json.dumps(line, ensure_ascii=False) for line in lines) + "\n"
        text = text.replace(token, "example-window-token").replace(str(self.root), "/srv/example")
        # The same id becomes the same made-up id everywhere, so references still fit.
        ids = list(dict.fromkeys(re.findall(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}|\b[0-9a-f]{32}\b", text)))
        for number, found in enumerate(i for i in ids if "dead" not in i):
            made_up = f"{number + 1:08x}-0000-4000-8000-{number + 1:012x}"
            text = text.replace(found, made_up).replace("brain-" + found[:8], "brain-" + made_up[:8])
        (SERVER / "fixtures/protocol-1.jsonl").write_text(text)
        print(len(lines), "lines,", len({l["message"]["event"]["type"] for l in lines if "event" in l.get("message", {})}), "event types")


if __name__ == "__main__":
    import unittest
    unittest.TextTestRunner().run(Recorder())
