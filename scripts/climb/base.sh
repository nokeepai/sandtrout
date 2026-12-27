#!/bin/bash
# Resolve once for both the baseline library and the app comparison.
set -euo pipefail
if [ -n "${BASE:-}" ]; then
  git rev-parse --verify "origin/$BASE^{commit}" 2>/dev/null || git rev-parse --verify "$BASE^{commit}"
elif [[ "${GITHUB_REF_NAME:-}" == climb/aa* ]]; then
  git rev-parse HEAD
else
  git merge-base origin/main HEAD
fi
