# Update after build 168: checklist

Tick these off in order. The commands are in
[RELEASING.md, "Order for the release after build 168"](../../RELEASING.md#order-for-the-release-after-build-168);
this page says what to expect at each step, when to stop, and what to try first.

**State on 2026-12-23:** everything is merged. Commit `012c60b` on `main` passed
CI: 1,458 app tests, 163 web editor tests, the database checks, and the iOS and
Android builds. Nothing has run on a real phone or Mac, in Safari, or against
the live server. The migration is not applied, the web editor is not deployed,
and no build has been made.

Build 168 keeps working throughout, so you can stop after any step and go on
another day.

## 1. Get ready

- [ ] Read the [privacy policy](https://jasontitus.github.io/CastCircle/privacy-policy.html).
      The new version is already public. Two sentences are yours to decide:
      [open decisions 4 and 5](../../OPEN_DECISIONS.md).
- [ ] Mac: Flutter 3.44.9 exactly, and the tools listed in RELEASING.md under
      "Before every build" and "Set up once per machine". Docker is running.
- [ ] Newest `main`, nothing uncommitted, CI green for that commit. Write the
      commit down: `____________`
- [ ] A phone that still has build 168, with a script and some takes on it. It
      is needed for the first device check. Turn off automatic updates.
- [ ] Two test accounts whose data may be lost.

## 2. Server

- [ ] **Backup** (step 1). Three files, none empty.
- [ ] **Dry run** (step 2). It lists `20261222120000` and nothing older.
      **Stop** if an older migration is listed or there is an error.
- [ ] **Apply the migration** (step 2). Do it soon, and at a time when nobody
      is rehearsing. There is no way back, only forward.
- [ ] `supabase migration list` shows the same in both columns.
- [ ] Phone with build 168: open a production, change a line, record a take. All
      of it still works. **If not, stop here** and keep the error message.
- [ ] **Max rows** is 10000 (step 3).
- [ ] The **password reset address** is allowed (step 4).

## 3. Web editor

- [ ] **Deploy** (step 5), from the same commit.
- [ ] Open the page and sign in. If it stays empty, roll back in the Firebase
      console (Hosting → release history) and look at the browser's console.
- [ ] Type in a line and wait: it saves by itself. Reload: the text is there.
- [ ] Rename a character: the part in the cast has the new name too.
- [ ] Ask for a password reset and set a new password from the email.
- [ ] The same typing test in Safari, on the Mac and on an iPhone.

## 4. Try the app before testers get it

An upload to TestFlight or Play can reach testers by itself, so try the app from
the project folder first, on a connected phone:

```bash
flutter devices                      # shows the id of each phone
flutter run --release -d DEVICE_ID
```

An iPhone should take this over build 168 and keep its data; use one whose data
you can afford to lose. An Android phone refuses it when build 168 came from
Google Play, because Google signs that one. **Do not
uninstall build 168 to get around this: that deletes its scripts and takes.**
Check the update on that phone with the internal test build in step 5.

The numbers are those in [STATUS.md](STATUS.md#try-on-a-device-before-shipping),
where each check is described.

**These must work before you ship:**

- [ ] 14: update from build 168; every script and take is still there
- [ ] 1: iPhone, jump, pause and close during your own line
- [ ] 16: iPhone, a phone call during a studio recording
- [ ] 17: Android, listen to a take to its end, then record again
- [ ] 21: invite links on iPhone and Android, app closed and open
- [ ] 11: open an invite signed out, create an account, join
- [ ] 9: edit a script on two devices, one of them offline
- [ ] 27: test account, create, change dialect, record, delete the account
- [ ] 13: delete a test account that runs a production with another member

**Then, while testers have it:** 2 to 8, 10, 12, 15, 18 to 20, 22 to 26 and 28.
Number 4 decides whether Android hears quiet speakers, and needs two devices.

If something fails, note the number, the phone, what you did and what happened,
and send the debug log from the app.

## 5. Ship

- [ ] iOS: `./scripts/ship-testflight.sh`. It raises the build number.
- [ ] Android: release notes, "Build NN" commit, then `./scripts/ship-play.sh`,
      which goes to internal testing.
- [ ] `git push`, so that "Build NN" is on `main`.
- [ ] Install both from TestFlight and Play and repeat check 14. On Android this
      is the first real update from build 168.
- [ ] Give the Android build to the closed testers: in Play Console, promote the
      internal release to closed testing. Play does not take the same build
      number twice, so do not run `ship-play.sh --closed` for it as well.
- [ ] CHANGELOG: turn "Unreleased" into the build number and date.

The corrected store descriptions do not go out with these builds. Send them
separately, from the project folder:

```bash
( cd fastlane && fastlane ios metadata_only )
( cd fastlane && fastlane android metadata_only )
```

## Afterwards

Small things that are known and left are in
[STATUS.md](STATUS.md#adversarial-review). None of them stops this update.
