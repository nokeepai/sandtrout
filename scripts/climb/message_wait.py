"""Compare local delivery receipts before and after a Sandtrout change.

Run 'python3 scripts/climb/message_wait.py --help' for examples. No network, changes or
message bodies in the output. Only messages sent by an agent to another agent are sampled.
Times are integer seconds from enqueue. "Seen" means the prompt hook observed the input.
"""

import argparse
from collections import defaultdict
from datetime import datetime
import json
import math
from pathlib import Path


def instant(value):
    stamp = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if stamp.tzinfo is None:
        raise ValueError("Include a timezone")
    return stamp.timestamp()


def kinds(home):
    targets = {}
    for file in ("closed.json", "sessions.json"):
        path = home / file
        if not path.is_file():
            continue
        for session in json.loads(path.read_bytes()):
            # Allowlisted output labels only. Never emit a session name, folder or prompt.
            kind = session.get("kind")
            if kind in ("claude", "agy", "codex"):
                targets[session["id"].lower()] = kind
    return targets


def receipts(home):
    records = defaultdict(dict)
    invalid = 0
    for file in ("events.2.jsonl", "events.1.jsonl", "events.jsonl"):
        path = home / file
        if not path.is_file():
            continue
        with path.open("rb") as stream:
            for line in stream:
                try:
                    item = json.loads(line)
                    if item.get("kind") != "message" or not item.get("from_session"):
                        continue
                    state = item["outcome"]
                    if state not in ("delivered", "seen"):
                        continue
                    key = (item["to_session"].lower(), item["id"])
                    delay = item["waited_s"]
                    if type(delay) is not int or delay < 0:
                        raise ValueError("Invalid delay")
                    at = instant(item["t"])
                    # Rotated logs may overlap. Count the first receipt at each stage once.
                    records[key].setdefault(state, (at, delay, item.get("via")))
                except (ValueError, KeyError, TypeError, AttributeError):
                    invalid += 1
    return records, invalid


def distribution(samples):
    if not samples:
        return {"n": 0}
    samples.sort()
    return dict(n=len(samples), over_or_equal_10s=sum(v >= 10 for v in samples),
                **{f"p{n}_s": samples[math.ceil(n * len(samples) / 100) - 1] for n in (50, 90, 95)})


def summarize(home, since=None, until=None):
    targets = kinds(home)
    groups = defaultdict(lambda: ([], []))
    records, invalid = receipts(home)
    unmatched = 0
    for (target, _), entry in records.items():
        if "delivered" not in entry:
            unmatched += 1
            continue
        at, delay, via = entry["delivered"]
        if (since is not None and at < since) or (until is not None and at >= until):
            continue
        if via != "typed":
            continue
        submitted, seen = groups[targets.get(target, "unknown")]
        submitted.append(delay)
        if "seen" in entry:
            seen.append(entry["seen"][1])
    output = {}
    for sender, (submitted, seen) in sorted(groups.items()):
        output[sender] = dict(submission=distribution(submitted), prompt_hook=distribution(seen),
                              no_matched_hook=len(submitted) - len(seen))
    return dict(typed_agent_messages=output, invalid_records=invalid, unmatched_hooks_in_log=unmatched)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--home", type=Path, default=Path.home() / ".sandtrout", help="Sandtrout state directory")
    parser.add_argument("--since", type=instant, help="First submission, inclusive, e.g. 2026-12-20T00:00:00Z")
    parser.add_argument("--until", type=instant, help="End of submission window, exclusive, with timezone")
    options = parser.parse_args()
    if not (options.home / "events.jsonl").is_file():
        parser.error("No local events file found")
    if options.since is not None and options.until is not None and options.since >= options.until:
        parser.error("The start must precede the end")
    try:
        print(json.dumps(summarize(options.home, options.since, options.until), indent=2))
    except (ValueError, OSError, TypeError, KeyError, AttributeError):
        parser.error("Could not read local session metadata")


if __name__ == "__main__":
    main()
