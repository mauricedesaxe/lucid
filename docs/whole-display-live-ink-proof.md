# Live ink while recording a whole display: live proof

Drawing with Shift-Command-7 was first proved live while recording one window. This note records the same proof for a whole-display recording, tested on a MacBook Pro with macOS 15.8.3 and Xcode 26.3, on 2 January 2027.

## Finding

Lucid's own overlay never reaches `recording.mp4` when the whole display is recorded, and the exported MP4 holds each mark from its start to its end, in the place it was drawn.

| Claim | Result |
| --- | --- |
| The overlay was on the recorded display while drawing | A screenshot of the display shows the ink, arrow, box and highlight and the overlay's red frame |
| `recording.mp4` holds none of it | 344 frames decoded: no frame has a pixel of the overlay's red or its frame, and none differs from the undrawn picture by more than 50 of 1,600,000 pixels (the ticking counter is left out); each mark's own region is clean on every frame |
| The export burns the marks in at their times | 347 frames decoded: each mark is on every frame from its start to its end, within 3 ms, and on none outside it, inside the region where it was drawn |
| The recording is untouched by the export | `recording.mp4` was last written 23 s before `export.mp4` |

Both frame checks were shown to fail on a file that breaks them: the overlay-absence check fails on `export.mp4` (14,873 stray red pixels), and the marks-present check fails on `recording.mp4` (490 mismatches).

## How it ran

- **A virtual display.** A 1600x1000 display made with a small tool (`CGVirtualDisplay`, a private interface used only by this test) to the left of the main display, so nothing of the person's own screen was recorded. A fixture backdrop covered the display's desktop.
- **A disposable fixture.** A window of fake text on the backdrop, with a counter that ticks five times a second so the recording holds hundreds of frames instead of two.
- **The built app.** The Debug `Lucid.app` run directly from a shell that holds Screen Recording permission (see [unsigned builds](unsigned-builds-and-screen-recording.md)), with Microphone and System audio off.
- **Real input.** Clicks and drags posted as events, and Shift-Command-7 posted as a raw key event. System Events' `keystroke` does not reach the global shortcut.
- **A 35 s take.** New Recording, Display, Record; the overlay turned on with Shift-Command-7; an ink stroke, an arrow, a box and a highlight, three seconds apart; the overlay turned off; Stop; then Redact and Export, Export MP4.

## Things the run showed

- In an earlier take, a highlight dragged in a straight line had no height. Lucid saved it as a mark with no area that draws nothing but is listed in the editor as a Highlight. The recorded take does not show it.
- When the test sandbox starts Lucid, it ends the process as soon as it opens the microphone, and the Microphone switch in New Recording starts on. A proof run turns it off first.
