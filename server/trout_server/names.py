"""What the server's parts are called now. legacy_names.py has what they were called, and what stays."""

import os
import sys

from . import legacy_names

PROGRAM = "trout-server"
SCHEDULER = "trout-schedule"
TOOLS = "sandtrout"  # the MCP server with Sandtrout's tools in an agent's terminal
ORGANIZER = "naib"  # its label; nobody else may have it


def spoken() -> str:
    """The name to speak under: the one it was called by. An older app calls the old one and knows its words."""
    called = os.path.basename(sys.argv[0])
    return called if called == legacy_names.PROGRAM else PROGRAM
