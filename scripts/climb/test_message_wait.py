"""Synthetic rotation, timing and privacy checks for the local follow-up report."""

import json
from pathlib import Path
import tempfile
import unittest

import message_wait as report


class MessageWaitTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory()
        self.addCleanup(scratch.cleanup)
        self.folder = Path(scratch.name)
        (self.folder / "closed.json").write_text('[{"id":"A","kind":"agy","label":"hidden"}]')
        (self.folder / "sessions.json").write_text('[{"id":"B","kind":"hidden"}]')

    def save(self, name, *rows):
        (self.folder / name).write_text("\n".join(json.dumps(row) for row in rows))

    def entry(self, number, state, delay, **extra):
        item = dict(kind="message", id=number, t="2026-12-28T10:00:00Z", to_session="a",
                    from_session="hidden", text="hidden", outcome=state, waited_s=delay)
        item.update(extra)
        return item

    def test_rotating_logs_count_only_matching_deliveries_from_agents(self):
        first = self.entry("m1", "delivered", 1, via="typed")
        self.save("events.1.jsonl", first)
        self.save("events.jsonl", first, self.entry("m1", "seen", 17),
                  self.entry("m1", "seen", 54), self.entry("m2", "delivered", 12, via="typed"),
                  self.entry("m3", "delivered", 3, via="channel"),
                  self.entry("m4", "delivered", 6, via="typed", from_session=None),
                  self.entry("m5", "delivered", 5, via="typed", to_session="b"))
        data = report.summarize(self.folder)
        rows = data["typed_agent_messages"]["agy"]
        self.assertEqual(rows["submission"]["n"], 2)
        self.assertEqual(rows["submission"]["over_or_equal_10s"], 1)
        self.assertEqual(rows["prompt_hook"]["p95_s"], 17)
        self.assertEqual(rows["no_matched_hook"], 1)
        self.assertNotIn("hidden", json.dumps(data))

    def test_since_is_inclusive_and_until_exclusive(self):
        self.save("events.jsonl", self.entry("m1", "delivered", 0, via="typed"),
                  self.entry("m1", "seen", 9, t="2026-12-28T10:00:09Z"))
        cutoff = report.instant("2026-12-28T15:30:00+05:30")
        self.assertEqual(report.summarize(self.folder, until=cutoff)["typed_agent_messages"], {})
        self.assertEqual(report.summarize(self.folder, since=cutoff)["typed_agent_messages"]
                         ["agy"]["prompt_hook"]["p50_s"], 9)
        with self.assertRaises(ValueError):
            report.instant("2026-01-01")

    def test_bad_and_unpaired_records_are_counted(self):
        self.save("events.jsonl", self.entry("m1", "seen", 10), self.entry("m2", "delivered", -1, via="typed"), {})
        with (self.folder / "events.jsonl").open("a") as stream:
            stream.write("\n{")
        data = report.summarize(self.folder)
        self.assertEqual(data["invalid_records"], 2)
        self.assertEqual(data["unmatched_hooks_in_log"], 1)
        self.assertEqual(data["typed_agent_messages"], {})


if __name__ == "__main__":
    unittest.main()
