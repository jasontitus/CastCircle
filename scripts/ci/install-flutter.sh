#!/usr/bin/env bash
# Install the Flutter version pinned in .fvmrc on a CI runner.
set -euo pipefail
cd "$(dirname "$0")/../.."
VERSION=$(sed -nE 's/.*"flutter": *"([^"]+)".*/\1/p' .fvmrc)
DEST="${RUNNER_TEMP:?run on a CI runner}/flutter"
git clone --quiet --depth 1 --branch "$VERSION" https://github.com/flutter/flutter.git "$DEST"
echo "$DEST/bin" >> "$GITHUB_PATH"
"$DEST/bin/flutter" --version
