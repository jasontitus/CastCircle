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

# Set by scripts/ci/prepare-ort-pods.sh for CI. A release uses the locked pods.
if [[ -n "${CASTCIRCLE_ORT_PODS:-}" ]]; then
  echo "✗ CASTCIRCLE_ORT_PODS is set, which is for CI only. Run: unset CASTCIRCLE_ORT_PODS" >&2
  exit 1
fi

# Two things may be uncommitted: a bumped build number, which is what
# ship-testflight.sh leaves behind, also when a later step fails, and the Play
# release notes for that number, which are not part of the build.
#
# Personal git settings must not hide anything: not the ones for diffs and
# untracked files, not a private ignore list (for what goes into a build), and
# not files marked "assume unchanged" or "skip worktree".
NOTES="fastlane/metadata/android/en-US/changelogs/$(sed -n 's/^version: .*+//p' pubspec.yaml).txt"
dirty_files() {
  {
    git -c core.fsmonitor=false status --porcelain --untracked-files=all
    git ls-files --others --exclude-per-directory=.gitignore -- lib assets android ios macos | sed 's/^/?? /'
    git ls-files -v | sed -n 's/^[a-zS] /hidden from git status: /p'
  } | sort -u | while IFS= read -r line; do
    [[ "${line:3}" != "$NOTES" ]] || continue
    if [[ "$line" == " M pubspec.yaml" ]] &&
       ! git diff --no-ext-diff --no-textconv --no-color -U0 -- pubspec.yaml |
         grep -E '^[-+]' | grep -vE '^(---|\+\+\+) |^[-+]version: ' >/dev/null; then
      continue
    fi
    printf '%s\n' "$line"
  done
}
refuse_dirty() {
  local dirty
  dirty=$(dirty_files)
  [[ -n "$dirty" ]] || return 0
  if (( ALLOW_DIRTY )); then
    echo "⚠ shipping uncommitted changes (--allow-dirty):" >&2
    printf '%s\n' "$dirty" >&2
  else
    echo "✗ uncommitted changes, so this build would match no commit:" >&2
    printf '%s\n' "$dirty" >&2
    echo "  Commit or stash them, or pass --allow-dirty." >&2
    exit 1
  fi
}
COMMIT=$(git rev-parse HEAD)
refuse_dirty

if (( SKIP_CHECKS )); then
  echo "⚠ shipping without running scripts/check.sh (--skip-checks)" >&2
else
  ./scripts/check.sh || { echo "✗ checks failed, nothing was built" >&2; exit 1; }
  # The checks take minutes. What they checked must be what gets built.
  if [[ "$(git rev-parse HEAD)" != "$COMMIT" ]]; then
    echo "✗ another commit was checked out while the checks ran, nothing was built. Start again." >&2
    exit 1
  fi
  refuse_dirty
fi
