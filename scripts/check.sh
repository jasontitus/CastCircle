#!/usr/bin/env bash
# Everything that must pass before a build ships. Run by CI and by the ship
# scripts. Needs the Flutter version pinned in .fvmrc, Postgres 16 or later and
# Playwright with Chromium (docs/RELEASING.md says how to install them).
set -euo pipefail
cd "$(dirname "$0")/.."

echo "▶ versions";      bash scripts/check-versions.sh
echo "▶ dependencies";  flutter pub get --enforce-lockfile
echo "▶ analyzer";      flutter analyze --no-pub --no-fatal-infos
echo "▶ tests";         flutter test --no-pub
echo "▶ python tools";  python3 scripts/tests/test_python_tools.py
echo "▶ release gate";  bash scripts/tests/release_gate_test.sh
echo "▶ database";      bash scripts/tests/sql/run.sh
echo "▶ web editor";    node scripts/tests/web_editor_test.js
echo "✓ all checks passed"
