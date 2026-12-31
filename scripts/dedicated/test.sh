#!/bin/bash
# Every test of the server's scripts that is safe on a guest in use. Needs python3 and git.
#   scripts/dedicated/test.sh            all of them
#   scripts/dedicated/test.sh schedule   only one folder: schedule or tools
set -uo pipefail
cd "$(dirname "$0")"
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.invalid
export GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL
failed=()
run() { # folder, then the command
  local folder=$1 out; shift
  if out=$(cd "$folder" && "$@" 2>&1); then echo "pass  $folder/${!#}"; else echo "FAIL  $folder/${!#}"; tail -n 40 <<<"$out"; failed+=("${!#}"); fi
}
for test in schedule/test_*.py tools/test_*.py; do
  case "$test" in "${1:-}"*) run "$(dirname "$test")" python3 -B "$(basename "$test")" ;; esac
done
case tools in "${1:-}"*)
  run tools ./test-memory.sh
  if (cd tools && node -e 'require("playwright")') 2>/dev/null; then run tools node test-score-pages.cjs
  else echo "skip  tools/test-score-pages.cjs (needs Node and Playwright)"; fi ;;
esac
[ ${#failed[@]} -eq 0 ] && echo "all passed" || { echo "failed: ${failed[*]}"; exit 1; }
