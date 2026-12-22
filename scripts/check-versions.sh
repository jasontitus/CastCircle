#!/usr/bin/env bash
# The Flutter on PATH is the pinned one, and each Podfile.lock belongs to its
# Podfile. An outdated lock is rewritten by the first build on a Mac, so that
# build matches no commit and the next ship script refuses to run.
set -euo pipefail
cd "$(dirname "$0")/.."

want=$(sed -nE 's/.*"flutter": *"([^"]+)".*/\1/p' .fvmrc)
have=$(flutter --version --machine | sed -nE 's/.*"frameworkVersion": *"([^"]+)".*/\1/p')
if [[ -z "$want" || "$have" != "$want" ]]; then
  echo "✗ Flutter ${have:-(unknown)} is on PATH, but .fvmrc pins ${want:-nothing}" >&2
  exit 1
fi

for dir in ios macos; do
  locked=$(sed -n 's/^PODFILE CHECKSUM: //p' "$dir/Podfile.lock")
  actual=$(shasum "$dir/Podfile" | awk '{print $1}')
  if [[ "$locked" != "$actual" ]]; then
    echo "✗ $dir/Podfile.lock does not belong to $dir/Podfile. On a Mac: cd $dir && pod install, then commit it." >&2
    exit 1
  fi
done
