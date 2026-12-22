#!/usr/bin/env bash
# The ship scripts must stop before the version bump when the tree is dirty or
# a check fails. Runs copies of them in a throwaway repo, with a stand-in for
# check.sh and flutter, so nothing is built or uploaded.
set -euo pipefail
repo=$(cd "$(dirname "$0")/../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/castcircle-gate.XXXXXX")
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/bin" "$work/home/.appstoreconnect/private_keys" "$work/repo/scripts" "$work/repo/android/app"
touch "$work/home/.appstoreconnect/private_keys/AuthKey_TEST.p8"
printf '#!/bin/sh\necho "flutter $*" >> "%s/calls"\nexit 1\n' "$work" > "$work/bin/flutter"
printf '#!/bin/sh\necho check >> "%s/calls"\n[ ! -f "%s/broken" ]\n' "$work" "$work" > "$work/repo/scripts/check.sh"
chmod +x "$work/bin/flutter" "$work/repo/scripts/check.sh"
cp "$repo"/scripts/{ship-testflight,ship-play,release-gate}.sh "$work/repo/scripts/"
cd "$work/repo"
printf 'name: app\nversion: 1.0.0+7\n' > pubspec.yaml
printf 'storeFile=k.jks\nstorePassword=x\nkeyAlias=x\nkeyPassword=x\n' > android/key.properties
touch android/app/k.jks
git init -q
git add -A
git -c user.name=t -c user.email=t@example.com commit -qm start

# ship <what must have run> <version afterwards> <script> [options]
ship() {
  local want=$1 version=$2 status=0
  shift 2
  : > "$work/calls"
  HOME="$work/home" ASC_KEY_ID=TEST ASC_ISSUER_ID=TEST PATH="$work/bin:$PATH" \
    bash "scripts/$1" "${@:2}" > "$work/out" 2>&1 || status=$?
  # The stand-in for flutter always fails, so nothing gets past the build.
  local calls
  calls=$(cut -d' ' -f1 "$work/calls" | uniq | paste -sd, -)
  if [[ $status -eq 0 || "$calls" != "$want" || "$(sed -n 's/^version: //p' pubspec.yaml)" != "$version" ]]; then
    echo "✗ $*: ran '$calls', expected '$want'; status $status; $(grep version pubspec.yaml), expected $version" >&2
    cat "$work/out" >&2
    exit 1
  fi
}
reset() { git checkout -q pubspec.yaml; rm -f notes.txt "$work/broken"; }

touch notes.txt
ship "" 1.0.0+7 ship-testflight.sh
ship "" 1.0.0+7 ship-play.sh
echo "extra: 1" >> pubspec.yaml; rm notes.txt
ship "" 1.0.0+7 ship-testflight.sh
ship "check,flutter" 1.0.0+8 ship-testflight.sh --allow-dirty
reset

touch "$work/broken"
ship "check" 1.0.0+7 ship-testflight.sh
ship "check" 1.0.0+7 ship-play.sh
ship "flutter" 1.0.0+8 ship-testflight.sh --skip-checks
reset

ship "check,flutter" 1.0.0+8 ship-testflight.sh
# The bump itself does not block the retry or the Play build.
ship "check,flutter" 1.0.0+8 ship-testflight.sh --no-bump
ship "check,flutter" 1.0.0+8 ship-play.sh
ship "" 1.0.0+8 ship-testflight.sh --no-bmup
echo "✓ release gate"
