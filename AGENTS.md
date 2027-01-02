# Working on Lucid

Read [CONTRIBUTING.md](CONTRIBUTING.md) and [docs/spec.md](docs/spec.md) first. This file is the method everyone working on Lucid follows for tests, proofs and recordings. It exists because the maintainer works on the same Mac that the Mac tests run on, and must never hear a beep or see a window or a recording they did not start.

## Where each check runs

- **Not macOS** (the worker, `ci/` scripts, docs checks, the web side): run them on the Linux machine behind the `lucid-linux` runner, never on the Mac the maintainer works on. CI already does this for its worker, CI-script and docs jobs. By hand, run `npm test` in `worker/` and `python3 -B -m unittest discover -s ci` on that machine.
- **Needs macOS** (`swift test`, `xcodebuild`, ScreenCaptureKit, the built app): only the Mac behind the `lucid-macos` runner has it. Run it the way below.

## Where the noise came from

- The `lucid-macos` runner runs each job in its own launchd session with no window server access, so its jobs cannot draw windows, but they share the Mac's speakers. Live proofs run by hand from the maintainer's login session are the window risk.
- `LiveMicrophoneTake` plays a 1 kHz tone through `afplay` to the speakers for the microphone proof, and records the main display.
- Live proofs start the built `Lucid.app` (welcome, recording and editor windows, overlays), post real clicks and key events and record a display.
- `swift test` alone opens no window and plays nothing (measured: 133 tests, no window).

## How to run Mac checks silently

1. Run every Mac-side command through the wrapper: `python3 -B ci/quiet_mac.py -- swift test --package-path mac/LucidKit -Xswiftc -warnings-as-errors`. It mutes the output (the first wrapped run saves the mute as it was and the last one restores it, so overlapping runs cannot leave the Mac muted; a run killed with SIGKILL leaves it muted until the next wrapped run restores it), watches the command and its children for windows on a physical display and exits 3 if one showed, and exits 1 if the watch or the mute could not work. A session with no window server access (the runner's) is reported as such and the run exits with the command's own code. CI's LucidKit test step uses it.
2. Muting is shared: the output device belongs to the whole Mac, so while a wrapped run is going the maintainer's own audio is silent too. Keep wrapped runs short, and move them off the maintainer's Mac session when that becomes possible.
3. The wrapper only sees the command's own process tree. Anything started with `open` or Launch Services (`open -n Lucid.app`) escapes both the mute guard's `LUCID_QUIET` and the window watch: never use `open` for a check; start the executable (`Lucid.app/Contents/MacOS/Lucid`) from the wrapped shell.
4. Never play sound: no `afplay`, `say` or tone test. The acoustic microphone proof (`LiveMicrophoneTests`) needs real speakers and the main display, so it is not run while the maintainer works at the Mac; `LiveMicrophoneTake` refuses before recording when `LUCID_QUIET=1`, which the wrapper sets. Prove audio tracks with generated files and the system-audio track instead.
5. Live proofs that need the app window or a display recording: wrap them the same way and record a virtual display placed beside the real one (`CGVirtualDisplay`, as in [the whole-display proof](docs/whole-display-live-ink-proof.md)), never the maintainer's display. Create it with vendor number `0x4C55`; the wrapper does not count windows on a display with that vendor. If a proof cannot avoid a window on a physical display, say so in the report and do not run it while the maintainer works.
6. Screen Recording comes from the launching process: start the build's executable directly from the wrapped shell (see [unsigned builds](docs/unsigned-builds-and-screen-recording.md)).
7. Keep proof frames and logs out of viewer apps on the maintainer's screen.

## Gate

`python3 -B -m unittest discover -s ci`, the wrapped `swift test`, and for worker changes `npm run typecheck && npm test` in `worker/`.
