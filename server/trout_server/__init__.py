"""Sandtrout's server brain: owns agents, messages, groups and approvals on one person's Linux VM."""

VERSION = "0.1.0"
PROTOCOL = 1
CAPABILITIES = ("agents", "messages", "groups", "group_requests", "approvals", "resume", "keys",
                "helpers_depth_2", "helper_worktrees", "agent_worktree", "agent_close", "agent_status", "agent_ports", "message_writer", "board", "browser")
# Added when config.json switches them on.
ORGANIZER = "organizer"
ACTIONS = ("actions", "group_rename", "server_load")
