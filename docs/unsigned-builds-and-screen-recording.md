# Unsigned builds and Screen Recording permission

Lucid builds are ad-hoc signed until the project enrolls in the Apple Developer Program, which is planned for much later and blocks no work. This note records what that means for Screen Recording permission, tested on a real Mac.

Tested on a MacBook Pro with macOS 15.8.3, System Integrity Protection on, Xcode 26.3, on 1 January 2027.

## Finding

No process can give Screen Recording permission to a new unsigned Lucid build without a person. But a build started directly from a process that already holds Screen Recording permission runs with that permission, so automated checks can still exercise capture on every new build.

| How the build starts | Screen Recording Lucid reads | Who needs to act |
| --- | --- | --- |
| `open Lucid.app`, Finder or the Dock | Not allowed, for every new build | A person turns Lucid on in System Settings, once per build |
| `Lucid.app/Contents/MacOS/Lucid` run from a terminal or agent that holds Screen Recording | Allowed, for every new build | Nobody, after that terminal or agent was allowed once |

## Why

- An ad-hoc signature has no signing identity, so its designated requirement is the build's own code hash. Two builds of the same source had different hashes (`5bc94f6c…` and `072e20fc…`, the second with only the build number changed). macOS keeps a Screen Recording grant against the designated requirement, so a grant for one build never matches the next.
- macOS checks permission against the responsible process. Started through Launch Services (`open`, Finder, the Dock), Lucid is its own responsible process. Started as a plain child process, the parent app that launched the terminal or agent is responsible, and Lucid inherits its grants. In the test, Microphone also read Allowed for the same reason, and Camera read Not asked yet because the parent had not been granted the camera.
- The permission databases cannot be written around this: the user's and the system's `TCC.db` refused even reads from the test shell, and System Integrity Protection protects the system one. `tccutil` can only reset grants, never add them.

## What this means

- Live proof of capture on a pull request's build can run without a person, by starting the build's executable directly from an agent or terminal that already has Screen Recording permission. It shows the inherited grant, not the prompt a new user sees.
- The first-launch experience a user gets (Not allowed, then System Settings, then a relaunch) is what `open Lucid.app` shows, and testing it needs no grant at all.
- Proving the grant flow itself end to end (turning Lucid on in System Settings) needs a person for each new build while builds stay ad-hoc signed.
- A stable signature would keep one grant across builds: either a Developer ID certificate after enrollment, or a self-signed code-signing certificate kept in the signing Mac's keychain. Either is a later signing decision, not needed for the checks above.

## Reproduce

```sh
xcodebuild -project mac/Lucid.xcodeproj -scheme Lucid -configuration Release -derivedDataPath build build
codesign -d -r- build/Build/Products/Release/Lucid.app   # designated => cdhash H"…"
open build/Build/Products/Release/Lucid.app               # welcome window: Screen Recording Not allowed
# quit Lucid, then from a terminal that has Screen Recording permission:
build/Build/Products/Release/Lucid.app/Contents/MacOS/Lucid   # Screen Recording Allowed
```

Rebuild with `CURRENT_PROJECT_VERSION=2` to see the hash change and the same two results.
