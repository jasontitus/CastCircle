# Releasing CastCircle

Canonical build + upload recipe for every platform. **Read this before shipping** — don't improvise.

App identity: bundle/package `com.tiltastech.castcircle` · Apple team `A6G8H8NGAM` · Firebase project `castcircle-app`.

---

## Before every build

Both ship scripts do this for you, before they change the build number:

1. **Refuse uncommitted changes.** A build must match a commit. Only a bumped
   build number in `pubspec.yaml` and the Play release notes for that number may
   still be uncommitted. This is checked again after step 2, so leave the
   project folder alone while the checks run.
2. **Run `./scripts/check.sh`**: the Flutter version, whether each
   `Podfile.lock` belongs to its `Podfile`, locked dependencies, analyzer, and
   the Flutter, Python, release gate, database and web editor tests. CI runs the
   same script and also compiles the iOS and Android apps.

Nothing runs these for you: the native tests in `ios/RunnerTests` and
`macos/RunnerTests` (Xcode), `integration_test/` (needs a device or simulator),
and `scripts/tests/test_silence_trim_harness.py` (needs a Mac).

In an emergency, `--allow-dirty` and `--skip-checks` turn these off one by
one. The script prints a warning, and the build number still goes up.

`check.sh` needs the Flutter version pinned in `.fvmrc` on your PATH; another
3.44 release is refused too. It also needs Ruby and Python 3, which a Mac with
Xcode has, and these once per machine. It never contacts Supabase.

```bash
brew install postgresql@16        # only the binaries; no server needs to run
npm install -g playwright@1.63.0 && playwright install chromium   # version as in CI
```

Android releases also need fastlane, which uploads, and Pillow, which checks the
icons:

```bash
brew install fastlane
python3 -m pip install pillow     # Homebrew's Python also wants --break-system-packages
```

To change the Flutter version, change `.fvmrc`, the range in `pubspec.yaml` and
`pubspec.lock` in one commit.

---

## Server and web editor

### Set up once per machine

```bash
brew install supabase/tap/supabase && npm install -g firebase-tools
supabase login
firebase login
supabase link --project-ref vngpbmqymdaxxnvqptsk   # from the project folder
```

The link asks for the database password (Supabase dashboard → Project Settings →
Database). `vngpbmqymdaxxnvqptsk` is the live project: the first part of the
address in `lib/main.dart`. There is no test project, so every command below
changes what people use now. `supabase db dump` also needs Docker running.

### Order for the release after build 168

The [checklist](reviews/2026-12-22-build-168/UPDATE.md) says what to expect at
each step, when to stop, and what to try on a phone before shipping.

Do all of it from one commit: the newest one on `main`, once its CI run is green.

```bash
git switch main && git pull --ff-only
git status --short       # must print nothing
git rev-parse HEAD       # write it down; compare it with the green CI run
```

1. **Back up the database.** Keep the files outside the project folder and never
   commit them: they contain people's names and email addresses.

   ```bash
   mkdir -p ~/castcircle-backup && chmod 700 ~/castcircle-backup
   supabase db dump --role-only -f ~/castcircle-backup/roles.sql
   supabase db dump -f ~/castcircle-backup/schema.sql
   supabase db dump --data-only --use-copy -f ~/castcircle-backup/data.sql
   ls -l ~/castcircle-backup    # three files, none empty
   ```

   The dashboard may also have daily backups (Database → Backups). Neither
   includes the recorded audio files.
2. **Apply the migration** `20261222120000_script_sync_and_accounts.sql`
   before shipping the next app build. Check first what would be applied:

   ```bash
   supabase migration list
   supabase db push --dry-run
   ```

   Only the migrations from 20261222120000 on may be listed as missing on the
   server. If older ones are, or if a command reports an error, stop and find
   out why before going on. The migration is applied completely or not at all.
   Otherwise:

   ```bash
   supabase db push
   supabase migration list      # both columns now match
   ```

   **There is no way back, only forward.** The old database allowed one part
   per person. As soon as somebody has two, that rule cannot be put back, and
   restoring the backup would lose everything people saved after it. If
   something is wrong afterwards, correct it with a new migration. The backup is
   for a disaster, and to look up what a row was before.

   Build 168 keeps working against the new database. The next build also works
   against the old one, but without account deletion and the protection
   against two people overwriting each other's script. So there is no hurry
   between this step and the last one.
3. **Raise Max rows** in the Supabase dashboard (Project Settings → Data API)
   from 1000 to 10000. Installed builds up to 168 load a script in one
   request, so a longer script arrives cut short.
4. **Allow the password reset page**: Authentication → URL Configuration →
   Redirect URLs → add `https://castcircle-app.web.app/?reset-password=1`.
   Without it, reset emails open the editor's front page instead of the
   form. This is the only auth setting to change.
5. **Deploy the web editor**, from the same commit:

   ```bash
   firebase deploy --only hosting --project castcircle-app
   ```

   It first checks that the page and its security headers in `firebase.json`
   belong together. If it stops there, run `node scripts/web_editor_csp.js` and
   commit the result. Then open the page and sign in: it must not stay empty.
   To undo a bad one: Firebase console → Hosting → release history → Roll back.
6. **Try it** with a test account: save a script in the web editor, request a
   password reset and set a new password from the email.
7. **Ship the app builds**, still from that commit: iOS first, because
   `ship-testflight.sh` raises the build number that Android then uses too.

Merging to `main` publishes the support and privacy pages. They are worded to
be true before and after the app offers account deletion.

---

## iOS → TestFlight

**One command — do NOT hand-run xcodebuild and do NOT use fastlane for iOS:**

```bash
./scripts/ship-testflight.sh            # bumps build number, builds, exports IPA, uploads
./scripts/ship-testflight.sh --no-bump  # reuse current build number (rare)
```

Prereqs (already on the build Mac):
- ASC API key **7C7256MDM6**, issuer **69a6de81-894e-47e3-e053-5b8c7c11a4d1**, key at `~/.appstoreconnect/private_keys/AuthKey_7C7256MDM6.p8`.
- Signing is provisioned on the fly via `-allowProvisioningUpdates` + the API key. The local keychain has **no** "iOS Distribution" cert and never needs one. `security find-identity` showing only "Apple Development" is normal.

Expected (not an error): `flutter build ipa` always "fails" at its own export sub-step (`exportArchive Copy failed`) — the `.xcarchive` is still produced and the script exports the IPA manually. Success line: `✓ build NN shipped to TestFlight`. Then go on to Android, or without an Android build:

```bash
git commit -m "Build NN" pubspec.yaml
git push                                # else the next `git pull --ff-only` can fail
```

---

## macOS → notarized DMG (sideload / direct distribution)

macOS has no App Store build here; it's a notarized Developer ID app shipped as a DMG. Kokoro is NOT on macOS (system TTS).

```bash
./scripts/release-gate.sh        # no ship script here, so run the checks yourself
flutter build macos --release
# deep-sign inside-out (nested dylibs, then frameworks, then the app last) with:
#   codesign --force --options runtime --timestamp \
#     --entitlements macos/Runner/Release.entitlements \
#     --sign "Developer ID Application: Jason Titus (A6G8H8NGAM)"  <app>
# then:
xcrun notarytool submit <app>.zip --key ~/.appstoreconnect/private_keys/AuthKey_7C7256MDM6.p8 \
  --key-id 7C7256MDM6 --issuer 69a6de81-894e-47e3-e053-5b8c7c11a4d1 --wait
xcrun stapler staple <app>
# package: hdiutil create -volname CastCircle -srcfolder <stage> -format UDZO Out.dmg
# notarize + staple the DMG too, then verify: spctl -a -vvv -t exec <app>  → "Notarized Developer ID"
```

Notes: hardened runtime (`--options runtime`) + secure timestamp are required. `codesign` is set to "Always Allow" for the Developer ID key, so signing runs unattended. The signing identity is `9BD82FF2CFBF77A58566C98CBA6B8116DDB9FECB`.

---

## Android → Google Play

After the TestFlight build, which has raised the build number:

```bash
./scripts/play-changelog.sh "What changed"   # 1. release notes for THIS build number (at most 500 characters)
git add pubspec.yaml fastlane/metadata/android/en-US/changelogs
git commit -m "Build NN"                     # 2. keep the number and the notes on record
./scripts/ship-play.sh                       # 3. checks, signed AAB, preflight, upload to internal
git push                                     # 4. else the next `git pull --ff-only` can fail
```

If the push is refused because `main` has moved on, run `git pull --no-rebase`
and push again. Do not rebase: "Build NN" must stay the commit that was built.

For an Android build without a TestFlight build, raise the number after the `+`
in `pubspec.yaml` by hand first. Without text, `play-changelog.sh` takes the
notes from the top section of `CHANGELOG.md`; that section must then be headed
`## 0.1.1+NN — YYYY-MM-DD`, not `## Unreleased`.

Instead of the plain step 3:

```bash
./scripts/ship-play.sh --closed              # → CLOSED testing (alpha) as a DRAFT release
./scripts/ship-play.sh --closed --validate   # dry run: Google validates it, nothing ships
./scripts/ship-play.sh --closed --live       # → closed testing, rolled out to testers now
./scripts/ship-play.sh --build               # build the signed AAB only, no upload
```

Only when needed:

```bash
./scripts/generate-play-screenshots.sh       # new phone screenshots (device attached); commit them before step 3
( cd fastlane && fastlane android metadata ) # push listing text + graphics + screenshots
( cd fastlane && fastlane android promote )  # internal → production, the build testers already have
```

### Signing (set up once — DONE 2026-06-22)
- Upload keystore: `android/app/castcircle-upload.jks` (alias `upload`), password in `android/key.properties`. **Both git-ignored.** The password is the only copy — losing it means resetting the upload key in Play (fine for Play App Signing; fatal for sideloaded/Amazon builds).
- `android/app/build.gradle.kts` wires `key.properties` → `signingConfigs.release` → `buildTypes.release`. Since 2026-07-30 a release build **fails loudly** when `key.properties` is missing (it used to fall back silently to debug signing). Use a debug build for local work.
- `storeFile` is relative to `android/app/`, not `android/`.
- Upload key fingerprints (register with Play App Signing / Firebase if needed):
  - SHA-1 `22:F4:9D:A5:55:E5:BF:AB:44:A7:35:96:18:A4:F6:DE:0B:69:93:E9`
  - SHA-256 `DF:88:96:A3:A7:86:7B:37:7B:51:63:21:2A:92:6B:89:05:ED:FF:62:76:6D:61:D9:70:64:99:87:38:02:8D:64`

### Build
```bash
./scripts/release-gate.sh            # these two do not run the checks themselves
flutter build appbundle --release   # → build/app/outputs/bundle/release/app-release.aab (signed)
flutter build apk --release          # sideload/Amazon APK instead
```

### Upload
Always through `./scripts/ship-play.sh`. The fastlane lanes `beta` and
`closed_beta` only call that script, so they run the same checks. It builds the
bundle, verifies it, and hands exactly that file to `upload_internal` or
`upload_closed`; those two refuse any other file.

**Track names.** Play's UI names and the API's names differ, which makes the
lanes look mismatched:

| Play Console | API / fastlane `track:` | Lane |
|---|---|---|
| Internal testing | `internal` | `beta` |
| **Closed testing** | `alpha` | **`closed_beta`** |
| Open testing | `beta` | — |
| Production | `production` | `promote` |

`closed_beta` defaults to `release_status: draft`: the build and listing are
staged in Play Console and the roll-out button stays yours. Pass
`status:completed` (or `ship-play.sh --closed --live`) to push it to testers
in the same step, and `validate:true` to have Google validate the whole
upload and then discard the edit. Unlike the internal lane it also uploads
the store listing and graphics, since closed testers see the listing page.
Needs the Play service-account JSON at `~/.google-play/play-store-key.json`
(set up 2026-07-30, copied from the open-testimony project — same Play
developer account).

Fastfile paths: `sh()` commands run inside `fastlane/`, so they start with
`cd ..`, while fastlane *actions* resolve relative paths from the repo root.

### Play Console checklist (the parts no script can do)

`ship-play.sh` runs `./scripts/play-preflight.sh` after the build and refuses to
upload until it passes. It verifies everything checkable from this machine
(signing, credentials, metadata limits, release notes for THIS versionCode,
store graphics, screenshot aspect ratios, the AAB) and names what to fix. Run on
its own before a build, it also complains about the missing or old AAB.

What preflight CANNOT check, because it only exists in Play Console:

| Step | Where | Notes |
|---|---|---|
| ~~Create the app~~ **DONE 2026-08-14** | Console → All apps → Create app | |
| Opt into Play App Signing + grab its SHA-1 | Test and release → Setup → App integrity | Google re-signs the AAB, so Play-delivered builds present *that* cert. The SHA-1 is what's still missing to restrict the Android API key (see `docs/OPEN_DECISIONS.md` §3) |
| ~~First upload must be through the Console~~ | — | **Not true here.** Long-standing guidance says the API can't upload a new app's first bundle; build 150 went up via `ship-play.sh --closed` as the first bundle on 2026-08-14, validated first with `--validate`. Only *creating* the app needs the Console. |
| **Data safety** form | Policy → App content | Declare: audio recordings + email, stored on Supabase, not shared/sold. Rehearsal audio never leaves the device unless the user shares with their cast. |
| **Content rating** questionnaire | Policy → App content | Utility/productivity; no ads, no UGC feed |
| Target audience + ads declaration | Policy → App content | No ads |
| Privacy policy URL | Store presence → Main store listing | Same URL as the App Store listing |
| Countries / pricing (free) | Release → Production | |
| App access (test credentials) | Policy → App content | Reviewers need a login OR the "Continue without account" path documented — the app works fully offline without one |

### Closed beta (closed testing) — what still needs a human

`./scripts/ship-play.sh --closed` stages the build, the listing text, the
graphics and the screenshots. What it *cannot* do, because it lives behind
Console forms:

1. **Create the tester list.** Test and release → Testing → Closed testing →
   Testers. Either an email list (paste addresses) or a Google Group. A build
   in the track is invisible until someone is on that list.
2. **Complete App content** (see the table above). A closed-testing release
   can be *uploaded* without these, but the roll-out is blocked until data
   safety, content rating, target audience, privacy policy, and app access
   are signed off.
3. **Countries/regions** for the closed track.
4. **Send the opt-in link.** Console gives a `play.google.com/apps/testing/…`
   URL; testers must accept it before Play will show them the app.

If this is a **personal** (individual) developer account created after Nov
2023, Google additionally requires ≥12 testers opted in and the closed test
running ≥14 continuous days before production access unlocks — worth knowing
before planning the public launch date, since the clock starts at roll-out,
not at upload.

### Assets and how they're produced

| Asset | Path | Made by |
|---|---|---|
| Icon 512×512 (no alpha) | `fastlane/metadata/android/en-US/images/icon.png` | `python3 scripts/generate-icons.py` |
| Feature graphic 1024×500 | `.../images/featureGraphic.png` | `python3 scripts/generate-icons.py` (icon + wordmark on a gradient sampled from the artwork) |
| Phone screenshots (≥2) | `.../images/phoneScreenshots/` | `./scripts/generate-play-screenshots.sh` — drives a CONNECTED device, then letterboxes each frame onto 1080×2160 |
| Release notes | `.../changelogs/<versionCode>.txt` | `./scripts/play-changelog.sh "…"` (or from a matching CHANGELOG.md section) |

**Why screenshots are regenerated rather than reused from iOS:** Play rejects
anything more extreme than a 2:1 aspect ratio. iPhone 6.9" shots are 1:2.17
and a raw Galaxy capture is 1:2.17 — both too tall. The script letterboxes
onto an exact 1:2 canvas in the app's surface colour instead of cropping
(cropping cut off the app bar).

### Download size (measured 2026-08-14, build 148)

The 231 MB figure from `flutter build apk` is the **universal** APK — every
ABI and density in one file. What Play actually delivers, measured with
bundletool on the real AAB:

| ABI | Download |
|---|---|
| arm64-v8a | ~60 MB |
| armeabi-v7a | ~58 MB |
| x86_64 | ~62 MB |

Comfortably under Play's 200 MB limit, so no asset packs / Play Asset
Delivery are needed. (Re-measure if the bundled models grow: the PaddleOCR
assets alone are 30 MB.)

```bash
# how that was measured
java -jar bundletool.jar build-apks --bundle=build/app/outputs/bundle/release/app-release.aab \
  --output=/tmp/app.apks --mode=default
java -jar bundletool.jar get-size total --apks=/tmp/app.apks --dimensions=SDK,ABI
```

---

## Version numbers
`pubspec.yaml` `version: 0.1.1+NN` drives both iOS `CFBundleVersion` and Android `versionCode`. `ship-testflight.sh` auto-bumps `NN`. Keep Android's `versionCode` ahead of whatever Play has already seen.

---

## Supabase auth email (Resend SMTP)

Email confirmation is **required** for signup, and mail goes out through
Resend on the shared `tiltastech.com` sending domain (same Resend account
as `whats-goin-on`, which already verified the domain).

**Change live auth settings in the Supabase dashboard, never with
`supabase config push`.** `supabase/config.toml` is for local development, and
pushing it can overwrite the live project's settings. It also stores
`pass = "env(RESEND_API_KEY)"`, so a push without that variable sends an empty
password and silently breaks every auth email (signup confirmations, password
resets). If auth emails stop arriving, check the SMTP password in the
dashboard first (Authentication → Emails → SMTP Settings).

Verify a change end to end:
1. `POST /auth/v1/signup` with an address on a verified domain → expect
   HTTP 200 with `confirmation_sent_at` set and **no** `access_token`
   (a broken SMTP config returns HTTP 500 instead).
2. `GET https://api.resend.com/emails?limit=3` with the key → the
   "Confirm Your Signup" message should be listed as `delivered`
   (a nonexistent test mailbox will show `bounced`, which still proves
   the pipeline works — avoid repeating it, bounces cost reputation).
