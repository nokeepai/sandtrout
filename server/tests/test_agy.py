"""agy, which has no hook for its questions: its card is answered with a key on its own screen."""

import json
import signal
import sys
import unittest

from harness import SERVER, BrainCase


class AgyTests(BrainCase):
    def configure(self):
        super().configure()
        path = self.home / "config.json"
        config = json.loads(path.read_text())
        config["programs"]["agy"] = [sys.executable, str(SERVER / "tests/fake_agy.py")]
        path.write_text(json.dumps(config))

    def agy(self, window):
        agent = window.do("agent.start", kind="agy", label="gem", cwd=str(self.work))["agent"]
        return self.wait_state(window, agent["id"], "idle")

    def keys(self):
        return [(f["command"], f["key"]) for f in self.facts("gem") if "key" in f]

    def test_each_question_gets_its_own_card_and_key(self):
        window = self.window()
        agent = self.agy(window)
        window.do("message.send", to="@gem", text="run touch a && rm b")
        first = self.wait_approval(window, "pending")
        self.assertEqual((first["summary"], first["is_cut"]), ("agy: touch a", False))
        self.assertEqual(self.record(window, "agent", agent["id"])["state"], "needs_you")
        window.do("approval.answer", approval=first["id"], decision="allow", request_id="same-request")
        second = self.wait_approval(window, "pending")
        self.assertEqual(second["summary"], "agy: rm b")
        window.do("approval.answer", approval=first["id"], decision="allow", request_id="same-request")  # sent twice
        window.do("approval.answer", approval=second["id"], decision="deny")
        self.until(lambda: len(self.keys()) == 2)
        self.assertEqual(self.keys(), [("touch a", "1"), ("rm b", "4")])
        self.wait_state(window, agent["id"], "idle")

    def test_an_answer_in_the_terminal_takes_the_card_away_and_presses_nothing(self):
        window = self.window()
        agent = self.agy(window)
        window.do("message.send", to="@gem", text="run touch a && touch c")
        first = self.wait_approval(window, "pending")
        self.tmux("send-keys", "-t", agent["tmux"], "1")
        late = window.ask("approval.answer", request_id="late-answer", approval=first["id"], decision="deny")
        self.assertIn(late["error"]["code"], ("too_late", "already_answered"))
        self.until(lambda: self.record(window, "approval", first["id"])["state"] == "withdrawn")
        second = self.wait_approval(window, "pending")
        self.assertEqual((second["summary"], self.keys()), ("agy: touch c", [("touch a", "1")]))

    def test_an_open_question_outlives_the_brain(self):
        window = self.window()
        self.agy(window)
        window.do("message.send", to="@gem", text="run touch a")
        before = self.wait_approval(window, "pending")
        self.stop_service(signal.SIGKILL)
        self.start_service()
        window = self.window()
        self.assertEqual(self.wait_approval(window, "pending")["id"], before["id"])
        window.do("approval.answer", approval=before["id"], decision="allow")
        self.until(lambda: self.keys() == [("touch a", "1")])

    def test_a_question_that_isnt_shown_whole_can_only_be_refused(self):
        window = self.window()
        self.agy(window)
        window.do("message.send", to="@gem", text="run rm -rf x;;Requesting permission for:;;ls")
        card = self.wait_approval(window, "pending")
        self.assertTrue(card["is_cut"])
        self.assertIn("error", window.ask("approval.answer", request_id="allow-cut-one", approval=card["id"], decision="allow"))
        window.do("approval.answer", approval=card["id"], decision="deny")
        self.until(lambda: [key for _, key in self.keys()] == ["4"])

    def test_a_stop_while_the_tools_load_leaves_nothing_stuck(self):
        window = self.window()
        self.agy(window)
        window.do("message.send", to="@gem", text="call list_agents {}")
        self.until(lambda: [f for f in self.facts("gem") if "panel" in f])
        self.stop_service(signal.SIGKILL)
        self.start_service()
        self.assertIn("@gem", self.until(lambda: [f for f in self.facts("gem") if "tool" in f], seconds=30)[0]["said"])

    def test_a_stop_just_before_return_leaves_no_command_in_the_prompt(self):
        window = self.window()
        agent = self.agy(window)
        self.stop_service(signal.SIGKILL)
        self.tmux("send-keys", "-t", agent["tmux"], "-l", "/mcp")
        self.start_service()
        self.window().do("message.send", to="@gem", text="call list_agents {}")
        self.assertIn("@gem", self.until(lambda: [f for f in self.facts("gem") if "tool" in f], seconds=30)[0]["said"])

    def test_it_has_sandtrouts_tools(self):
        window = self.window()
        self.agy(window)
        window.do("message.send", to="@gem", text="call list_agents {}")
        used = self.until(lambda: [f for f in self.facts("gem") if "tool" in f])[0]
        self.assertIn("@gem", used["said"])  # with its very first turn
        self.assertEqual(len([f for f in self.facts("gem") if "panel" in f]), 1)
        window.do("message.send", to="@gem", text="call list_agents {}")
        self.until(lambda: len([f for f in self.facts("gem") if "tool" in f]) == 2)
        self.assertFalse([f for f in self.facts("gem") if "typed_into_panel" in f or f.get("prompt") == "/mcp"])
        self.assertEqual(len([f for f in self.facts("gem") if "panel" in f]), 1)
        self.assertEqual(used["allowed"], ["mcp(tako-brain_tako-brain/*)"])  # rebrand:keep: its name stays


if __name__ == "__main__":
    unittest.main()
