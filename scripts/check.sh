#!/usr/bin/env bash
# Everything that must pass before a build ships. Run by CI and by the ship
# scripts. Needs the Flutter version pinned in .fvmrc.
set -euo pipefail
cd "$(dirname "$0")/.."

echo "▶ dependencies";  flutter pub get --enforce-lockfile
echo "▶ analyzer";      flutter analyze --no-pub --no-fatal-infos
echo "▶ tests";         flutter test --no-pub
echo "▶ python tools";  python3 scripts/tests/test_python_tools.py
echo "✓ all checks passed"
