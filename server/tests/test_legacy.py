"""What still holds a name from before Sandtrout must go on working, and must never get more than it had."""

import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

import harness  # noqa: F401 - puts the package on the path
from trout_server import access, legacy_names, ports
from trout_server.errors import Refused


class WhoIsAnAgentTests(unittest.TestCase):
    """A made-up table of processes: whoever runs these tests may be an agent too."""
    def refused(self, *chain, accept_app_agents=False):
        """`chain`: the variables of the process that connects, then of its parent, and so on."""
        brain = types.SimpleNamespace(config=types.SimpleNamespace(accept_app_agents=accept_app_agents))
        first = 1000
        with mock.patch.object(access, "_variable_names", lambda pid: {"PATH", "HOME", *chain[pid - first]}), \
             mock.patch.object(access, "_parent", lambda pid: pid + 1 if pid - first + 1 < len(chain) else 1):
            try:
                access.refuse_agents(brain, first)
            except Refused as refusal:
                self.assertEqual(refusal.code, "agent_not_allowed")
                return True
        return False

    def test_the_names_that_running_agents_have_are_written_out_here(self):
        # Not taken from the constants: a rename that changed those too would go unseen.
        old, new = "TAKO" + "_BRAIN_AGENT", "SANDTROUT" + "_BRAIN_AGENT"  # rebrand:keep: written out on purpose
        self.assertEqual(set(legacy_names.AGENT_NAMES), {old, new})
        self.assertEqual(set(legacy_names.APP_AGENT_NAMES), {"HT" + "_SESSION_ID", "SANDTROUT" + "_SESSION_ID"})  # rebrand:keep: as above

    def test_an_agent_is_refused_under_every_name_and_from_any_depth(self):
        for name in legacy_names.AGENT_NAMES:
            self.assertTrue(self.refused({name}), name)
            self.assertTrue(self.refused(set(), set(), {name}), name)
            self.assertTrue(self.refused({name}, accept_app_agents=True), name)
        self.assertFalse(self.refused(set(), set()))

    def test_an_agent_cannot_hide_behind_many_programs(self):
        old = legacy_names.AGENT_NAMES[0]
        self.assertTrue(self.refused(*[set()] * 70, {old}))
        self.assertTrue(self.refused(*[set()] * 30, {old}))
        self.assertFalse(self.refused(*[set()] * 30))

    def test_an_agent_of_the_app_is_refused_under_both_names(self):
        for name in legacy_names.APP_AGENT_NAMES:
            self.assertTrue(self.refused({name}), name)
            self.assertFalse(self.refused({name}, accept_app_agents=True), name)

    def test_a_port_belongs_to_its_agent_under_both_names(self):
        with tempfile.TemporaryDirectory() as folder:
            file = Path(folder) / "environ"
            for name in legacy_names.AGENT_NAMES:
                file.write_bytes(b"PATH=/bin\0" + name.encode() + b"=id-1\0X=1\0")
                self.assertEqual(ports.agent_of(Path(folder)), "id-1", name)
            file.write_bytes(b"PATH=/bin\0MY_TAKO_BRAIN_AGENT=no\0")  # rebrand:keep: only looks like one
            self.assertIsNone(ports.agent_of(Path(folder)))


if __name__ == "__main__":
    unittest.main()
