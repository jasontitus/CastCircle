# Full review — 2026-12-22 (build 168, commit 41143d0)

Three reviews of the whole app, done in parallel and then checked against each other:

- [Reliability](reliability.md): 29 findings (3 P0, 8 P1, 14 P2, 4 P3)
- [Usability](usability.md): 31 findings (5 P1, 21 P2, 5 P3)
- [Performance](performance.md): 18 findings (2 P1, 9 P2, 7 P3)

Each finding has its cause with file and line, the evidence, a proposed fix and a way to test it. No app code was changed by the review. [STATUS.md](STATUS.md) says what has been fixed since.

## Overall

The groundwork is sound: transactional migrations, background-isolate database access, atomic model downloads, a demo that needs no account. Most serious problems sit where two parts meet, such as the Dart screen and the native recorder, or the app and the server's row limit. Several lose work without telling the user.

## Do these now, no app release needed

1. **Check the live Supabase row limit** (Project Settings > API > Max rows). If it is 1,000, raise it above your longest script. This limits the damage from R1 for builds already installed.
2. **Take the web editor's Save and Create out of use** until it is repaired (R7). Under this repo's migrations every save there fails.
3. **Decide about the licensed script.** `scripts/Wrinkle in Time by Sie.pdf` is on `main` in a public repository, although `HANDOFF.md` says never to commit it. Deleting it does not remove it from history.
4. **Correct the privacy policy and support page**, which promise in-app account deletion that does not exist (U6).

## Next build

Ordered by harm to users, then by size.

| Order | Finding | What goes wrong | Effort |
|---|---|---|---|
| 1 | [R1](reliability.md) | Scripts over 1,000 lines load cut short, then the next edit deletes the rest for everyone | S–M |
| 2 | R2 | iPhone: closing, jumping or pausing on your own line loses later takes or saves them under the wrong line | S |
| 3 | R3 | A script edit is lost if you leave the editor within about a second | M |
| 4 | R6 | After sign-in, data is still saved under the previous account | S |
| 5 | [U1](usability.md) | Without speech recognition, rehearsal cannot get past the actor's first line | S |
| 6 | U2 | Long lines push the record button off the screen | S |
| 7 | [F1](performance.md) | iPhone: audio prepared for the next line is thrown away, so the system voice may be used | S |
| 8 | F2 | Android: mic levels never reach the app, so end-of-line detection does not work | S |
| 9 | U4 | A signed-out actor loses their invite on tapping Sign In | S |
| 10 | R11 / U20 | "Save Your Performance" replaces studio takes without saying so | S |

## After that

- **One migration and one save path.** R4, R5, R7, R14, U3, F4 and F7 all change how scripts are saved. Design them together, or the same function will be rewritten several times.
- **One change to recording files.** R10, R12, R15 and U17 all depend on how takes are named and replaced.
- **Release safety (R25).** Pin Flutter 3.44.9, get the baseline green and add CI. Doing this early makes the rest safer.
- **Your decision first:** one person playing several parts (R8), sharing a production made while signed out (R9), what happens when an actor goes quiet (U7), and who inherits productions when an account is deleted (U6).

## Baseline at this commit

Flutter 3.44.9, which matches `pubspec.lock`, on Linux.

| Check | Result |
|---|---|
| `flutter test` | 698 passed, 3 skipped, 1 failed |
| `flutter analyze` | 134 issues: 0 errors, 5 warnings |
| `scripts/tests/test_python_tools.py` | 5 of 6 fail |

The one Flutter failure is caused by the test runner on Linux, not by the app. R25 explains it.

## How far to trust the findings

Each finding is labelled by its evidence: reproduced by running, confirmed by reading, or suspected. After the reviews were written, a second pass on unmodified code covered the most serious ones:

- **Reproduced again:** R2, R3, R5, R6, R7, R8, R10, R14, R15, R21, R23, U1, U2, U4, U9, U10, U15, U16, U22, U23, F1, F2 and F4. For F4, the proposed SQL still refuses to drop recorded lines or accept another production's lines.
- **Read again in the source, not rerun:** R1, U5, U6 and U31.
- **Everything else** rests on the original review.

That pass changed two things. U3 dropped from P1 to P2, because the server rules in R7 block its worst case. U31 was added.

**Limits that apply to all three**

- No iPhone or Android device was available. Swift and Kotlin findings come from reading, so confirm R2, F1 and F2 on a device.
- The live Supabase project was never contacted. Its row limit and applied migrations are unknown, and R1 and R7 depend on them.
- Timings come from a shared Linux machine. Trust the ratios more than the absolute numbers.

## Evidence files

`repro-reliability/`, `repro-usability/` and `bench-performance/` hold the tests, scripts and one patch. They are not part of the app or its test suite. Several of the Dart tests assert the correct behaviour, so they fail until the bug is fixed.
