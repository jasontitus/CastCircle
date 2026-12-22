#!/usr/bin/env bash
# Stops a release that does not match a commit or does not pass the checks.
# Called by both ship scripts before they change or build anything.
#
#   --allow-dirty   ship uncommitted changes anyway
#   --skip-checks   do not run scripts/check.sh
set -euo pipefail
cd "$(dirname "$0")/.."

ALLOW_DIRTY=0
SKIP_CHECKS=0
for arg in "$@"; do
  case "$arg" in
    --allow-dirty) ALLOW_DIRTY=1 ;;
    --skip-checks) SKIP_CHECKS=1 ;;
    *) echo "✗ unknown option: $arg" >&2; exit 2 ;;
  esac
done

# A build number that was bumped but not committed yet is fine: that is what
# ship-testflight.sh leaves behind, also when a later step fails.
dirty_files() {
  git status --porcelain | while IFS= read -r line; do
    if [[ "$line" == " M pubspec.yaml" ]] &&
       ! git diff -U0 -- pubspec.yaml | grep -E '^[-+]' | grep -vE '^(---|\+\+\+) |^[-+]version: ' >/dev/null; then
      continue
    fi
    printf '%s\n' "$line"
  done
}
DIRTY=$(dirty_files)
if [[ -n "$DIRTY" ]]; then
  if (( ALLOW_DIRTY )); then
    echo "⚠ shipping uncommitted changes (--allow-dirty):" >&2
    printf '%s\n' "$DIRTY" >&2
  else
    echo "✗ uncommitted changes, so this build would match no commit:" >&2
    printf '%s\n' "$DIRTY" >&2
    echo "  Commit or stash them, or pass --allow-dirty." >&2
    exit 1
  fi
fi

if (( SKIP_CHECKS )); then
  echo "⚠ shipping without running scripts/check.sh (--skip-checks)" >&2
else
  ./scripts/check.sh || { echo "✗ checks failed, nothing was built" >&2; exit 1; }
fi
