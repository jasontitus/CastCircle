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
printf '#!/bin/sh\necho check >> "%s/calls"\n[ ! -f "%s/during" ] || . "%s/during"\n[ ! -f "%s/broken" ]\n' "$work" "$work" "$work" "$work" > "$work/repo/scripts/check.sh"
chmod +x "$work/bin/flutter" "$work/repo/scripts/check.sh"
cp "$repo"/scripts/{ship-testflight,ship-play,release-gate}.sh "$work/repo/scripts/"
notes=fastlane/metadata/android/en-US/changelogs
mkdir -p "$work/repo/$notes"
touch "$work/repo/$notes/7.txt"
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
reset() { git checkout -q pubspec.yaml; rm -f notes.txt "$notes/8.txt" "$work/broken"; }

touch notes.txt
ship "" 1.0.0+7 ship-testflight.sh
ship "" 1.0.0+7 ship-play.sh
echo "extra: 1" >> pubspec.yaml; rm notes.txt
ship "" 1.0.0+7 ship-testflight.sh
ship "check,flutter" 1.0.0+8 ship-testflight.sh --allow-dirty
reset

# Personal git settings do not hide a change.
export GIT_CONFIG_GLOBAL="$work/gitconfig"
personal() { : > "$GIT_CONFIG_GLOBAL"; git config --global "$1" "$2"; }
personal status.showUntrackedFiles no; touch notes.txt
ship "" 1.0.0+7 ship-play.sh
rm notes.txt; echo "extra: 1" >> pubspec.yaml
personal color.ui always
ship "" 1.0.0+7 ship-play.sh
personal diff.external true
ship "" 1.0.0+7 ship-play.sh
reset
echo private.dart > "$work/ignore"; personal core.excludesFile "$work/ignore"
mkdir lib; touch lib/private.dart
ship "" 1.0.0+7 ship-play.sh
rm -r lib
for flag in assume-unchanged skip-worktree; do
  git update-index "--$flag" android/key.properties
  ship "" 1.0.0+7 ship-play.sh
  git update-index "--no-$flag" android/key.properties
done
unset GIT_CONFIG_GLOBAL

# A change made while the checks run is noticed too.
echo 'touch notes.txt' > "$work/during"
ship "check" 1.0.0+7 ship-play.sh
rm notes.txt
ship "check" 1.0.0+7 ship-testflight.sh
rm notes.txt
echo 'git -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m other' > "$work/during"
ship "check" 1.0.0+7 ship-play.sh
ship "check" 1.0.0+7 ship-testflight.sh --allow-dirty
rm "$work/during"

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

# Neither do the release notes for that number; other notes do.
touch "$notes/8.txt"
ship "check,flutter" 1.0.0+8 ship-play.sh
touch "$notes/9.txt"
ship "" 1.0.0+8 ship-play.sh
rm "$notes/9.txt"
CASTCIRCLE_ORT_PODS=/x ship "" 1.0.0+8 ship-play.sh --skip-checks
reset

fail() { echo "✗ $1" >&2; cat "$work/out" >&2; exit 1; }

# Play gets the bundle that was verified. Every tool here is a stand-in.
tool() { printf '#!/bin/bash\n%s\n' "$2" > "$work/bin/$1"; chmod +x "$work/bin/$1"; }
aab=build/app/outputs/bundle/release/app-release.aab
echo '/build/' > .git/info/exclude
sed -i.bak 's#/usr/libexec/java_home#/no/java_home#' scripts/ship-play.sh; rm scripts/ship-play.sh.bak
printf '#!/bin/sh\n' > scripts/play-preflight.sh
chmod +x scripts/play-preflight.sh
git add -A; git -c user.name=t -c user.email=t@example.com commit -qm stand-ins
mkdir -p "$work/home/.google-play"; touch "$work/home/.google-play/play-store-key.json"
tool flutter "mkdir -p ${aab%/*}; echo bundle > $aab"
tool unzip 'case "$1" in -Z1) echo META-INF/K.RSA ;; *) echo signature ;; esac'
tool keytool 'case "$1" in -exportcert) echo cert ;; *) echo "-----BEGIN CERTIFICATE-----" ;; esac'
tool openssl 'echo cert'
tool fastlane "echo \"\$* \$CASTCIRCLE_VERIFIED_AAB \$CASTCIRCLE_VERIFIED_SHA256\" > '$work/fastlane'"
sha=$(echo bundle | shasum -a 256 | awk '{print $1}')
play() { # <lane and options fastlane must get> [ship-play.sh options]
  rm -f "$work/fastlane"
  HOME="$work/home" PATH="$work/bin:$PATH" bash scripts/ship-play.sh "${@:2}" > "$work/out" 2>&1 || fail "ship-play.sh ${*:2}"
  [[ "$(cat "$work/fastlane")" == "android $1 $PWD/$aab $sha" ]] || fail "fastlane was called with: $(cat "$work/fastlane")"
}
play upload_internal
play upload_closed --closed
play "upload_closed status:completed" --closed --live

# The lanes: each one that sends a bundle sends the verified one, or nothing.
CASTCIRCLE_VERIFIED_AAB="$PWD/$aab" SHA=$sha ruby - "$repo/fastlane/Fastfile" > "$work/out" 2>&1 <<'RUBY' || fail "Fastfile"
$lanes = {}; $platform = nil; $did = []
module UI; def self.user_error!(message); raise message; end; end
def default_platform(*); end
def desc(*); end
def platform(name); $platform = name; yield; end
def lane(name, &body); $lanes[[$platform, name]] = body; end
def private_lane(name, &body); define_method(name) { |*args| body.call(*args) }; end
def sh(command); $did << command; end
def upload_to_play_store(**options); $did << options[:aab]; end
eval(File.read(ARGV[0]), binding, ARGV[0])

run = lambda do |platform, name, **options|
  $did = []
  begin
    $lanes.fetch([platform, name]).call(options)
  rescue RuntimeError
    $did << :refused
  end
  $did
end
check = ->(got, want) { got == want or abort "got #{got}, expected #{want}" }
check.(run.(:android, :beta), ["cd .. && ./scripts/ship-play.sh"])
check.(run.(:android, :closed_beta), ["cd .. && ./scripts/ship-play.sh --closed"])
check.(run.(:android, :closed_beta, status: "completed", validate: true),
       ["cd .. && ./scripts/ship-play.sh --closed --live --validate"])
check.(run.(:android, :closed_beta, status: "halted"), [:refused])
check.(run.(:ios, :beta), [:refused])
[["wrong", [:refused]], [nil, [:refused]],
 [ENV["SHA"], [ENV["CASTCIRCLE_VERIFIED_AAB"]]]].each do |sum, want|
  ENV["CASTCIRCLE_VERIFIED_SHA256"] = sum
  check.(run.(:android, :upload_internal), want)
  check.(run.(:android, :upload_closed), want)
end
RUBY

# check-versions.sh notices another Flutter and an outdated Podfile.lock.
cp "$repo/scripts/check-versions.sh" scripts/
echo '{ "flutter": "1.2.3" }' > .fvmrc
for dir in ios macos; do
  mkdir -p "$dir"; echo "pod 'x'" > "$dir/Podfile"
  echo "PODFILE CHECKSUM: $(shasum "$dir/Podfile" | awk '{print $1}')" > "$dir/Podfile.lock"
done
versions() { PATH="$work/bin:$PATH" bash scripts/check-versions.sh > "$work/out" 2>&1; }
tool flutter "echo '  \"frameworkVersion\": \"1.2.3\",'"
versions || fail "matching versions refused"
echo "pod 'y'" >> ios/Podfile
! versions || fail "outdated ios/Podfile.lock not noticed"
echo "pod 'x'" > ios/Podfile
tool flutter "echo '  \"frameworkVersion\": \"1.2.4\",'"
! versions || fail "another Flutter version not noticed"
echo "✓ release gate"
