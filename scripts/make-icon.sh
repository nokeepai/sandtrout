#!/bin/sh
# The app icon and every other picture of the mark. Kept as the name people know.
exec python3 "$(dirname "$0")/make-mark.py" "$@"
