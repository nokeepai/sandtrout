# rebrand:keep-start: the one place for names from before Sandtrout that the server still needs
"""Names from before Sandtrout. Agents that run now, saved tasks, older apps and the data folders hold them."""

# The command, the unit and the program folder. The command stays as a link, the unit as an alias, and the
# folder with its versions stays as it is: running agents call their hooks there by full path.
PROGRAM = "tako-brain"
SCHEDULER = "tako-schedule"

# For good: renaming these would move data that works.
STATE_FOLDER = "tako-brain"
SCHEDULE_FOLDER = ".tako-schedule"
TMUX_SOCKET = "tako-brain"
SCHEDULE_FILE = "tako-schedule"  # the scheduler's file, as scripts/dedicated also installs it on other hosts
AGY_PLUGIN = "tako-brain"  # agy shows it on the screen, and screen.py waits for it there

# What says that a process belongs to an agent. The first two are set today; the others are their new names.
AGENT = "TAKO_BRAIN_AGENT"
APP_AGENT = "HT_SESSION_ID"
AGENT_NAMES = (AGENT, "SANDTROUT_BRAIN_AGENT")
APP_AGENT_NAMES = (APP_AGENT, "SANDTROUT_SESSION_ID")

# What the organizer was called. Running agents write to it, and saved records have it.
ORGANIZER = "sumi"
# rebrand:keep-end
