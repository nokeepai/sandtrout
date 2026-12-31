#!/usr/bin/env bash
# After the rename: lists every old name left in a text or a file's name, and fails on one that has no
# reason in scripts/rebrand-keep.txt or beside it in the code.
set -euo pipefail
exec "$(dirname "$0")/rebrand.py" --check
