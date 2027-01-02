# Studio project format (project.json)

A recording opened in the studio keeps its edits in `project.json` in the recording's folder, beside `recording.mp4`. The edits are non-destructive: `recording.mp4`, `camera.mp4`, `audio.m4a` and `cursor.json` are never written, and the edited video is worked out from them whenever it is played or exported (spec section 4.1).

- **When:** written after every edit, undo and redo in the studio, replacing the file in one step. A recording with no edits has no file.
- **Bytes:** UTF-8 JSON, pretty-printed with sorted keys, so the same project always gives the same file.
- **Clock:** every time is seconds of recording time, the clock `recording.mp4`, `annotations.json` and `cursor.json` use.

## Version 1

This project cut 0:10 to 0:20, trimmed the start, undid the trim and then sped up 0:30 to 0:40. The undone trim stays as revision 2.

```json
{
  "current" : 3,
  "revisions" : [
    {
      "change" : "Recorded",
      "edit" : { "cuts" : [ ], "speeds" : [ ], "trimStart" : 0 },
      "made" : "2027-01-02T09:14:05Z",
      "number" : 0
    },
    {
      "change" : "Cut 0:10.00–0:20.00",
      "edit" : { "cuts" : [ { "end" : 20, "start" : 10 } ], "speeds" : [ ], "trimStart" : 0 },
      "made" : "2027-01-02T09:14:31Z",
      "number" : 1,
      "parent" : 0
    },
    {
      "change" : "Trimmed the start to 0:02.00",
      "edit" : { "cuts" : [ { "end" : 20, "start" : 10 } ], "speeds" : [ ], "trimStart" : 2 },
      "made" : "2027-01-02T09:14:40Z",
      "number" : 2,
      "parent" : 1
    },
    {
      "change" : "Sped up 0:30.00–0:40.00 2×",
      "edit" : {
        "cuts" : [ { "end" : 20, "start" : 10 } ],
        "speeds" : [ { "end" : 40, "rate" : 2, "start" : 30 } ],
        "trimStart" : 0
      },
      "made" : "2027-01-02T09:15:02Z",
      "number" : 3,
      "parent" : 1
    }
  ],
  "schema" : "lucid.project",
  "version" : 1,
  "video" : "recording.mp4"
}
```

### The document

| Field | Type | Meaning |
| --- | --- | --- |
| `schema` | string | Always `lucid.project`. |
| `version` | integer | `1`. A reader refuses any other version rather than guess at it. |
| `video` | string | The recording's video file in the folder. |
| `revisions` | array | Every edit ever made, oldest first. None is ever removed. |
| `current` | integer | The revision the studio shows and Export MP4 exports. |

### A revision

| Field | Type | Meaning |
| --- | --- | --- |
| `number` | integer | Its place in `revisions`, from 0. Revision 0 is the recording as it was recorded. |
| `parent` | integer | The revision it was made on, always an earlier one. Left out only for revision 0. |
| `made` | ISO 8601 date | When it was made; for revision 0, when the recording was made, as in `recording.json`. |
| `change` | string | What changed, in a few words, as the studio lists it. |
| `edit` | object | The whole edit at this revision, below. |

Undo moves `current` to its revision's `parent`. Redo moves it to the newest revision whose `parent` is `current`. An edit made after an undo becomes a new revision on the current one, so the undone revisions stay in the file, as revision 2 above does.

### An edit

| Field | Type | Meaning |
| --- | --- | --- |
| `trimStart` | number | Recording time the video starts at, 0 or more. |
| `trimEnd` | number, optional | Recording time it ends at, after `trimStart`. Left out, it plays to the end of the recording. |
| `cuts` | `[{start, end}]` | Spans of recording time left out, each ending after it starts, in order and apart. |
| `speeds` | `[{start, end, rate}]` | Spans played faster: `rate` seconds of recording per second of video, above 1 and at most 16, in order and not overlapping. Sped-up speech keeps its pitch. |
| `zooms` | `[zoom]`, optional | Spans shown closer, below, in order and not overlapping. Left out when there are none. |
| `crop` | `{x, y, width, height}`, optional | The part of the picture the video shows, in fractions of the picture with y down from the top. It has the picture's shape, so `width` equals `height`, and keeps at least a tenth of each side. Left out, the whole picture shows. |
| `cursor` | `{shown, smoothed}`, optional | Whether Lucid draws the pointer from `cursor.json`, and whether its path is smoothed. Left out, both are true. Recordings never capture the pointer themselves. |
| `camera` | [camera layout](#a-camera-layout), optional | Where `camera.mp4` shows in the video. Left out, a recording with a camera beside the screen shows it as a circle bubble, 0.28 in size, in the bottom-right corner. A recording without one ignores it. |
| `frame` | [frame](#a-frame), optional | What the picture sits on. Left out, the picture fills the video alone. |

The edited video plays the recording from `trimStart` to `trimEnd`, leaving out each cut, with each sped-up span played `rate` times faster. A trim or cut that would leave less than a tenth of a second is refused. A file that breaks any of these rules is refused as a whole, including one with a revision that leaves less than a tenth of a second of the recording, which Lucid checks against the recording's length when it opens or exports it: the studio leaves it untouched and turns off editing and export for that recording.

### A zoom

| Field | Type | Meaning |
| --- | --- | --- |
| `id` | UUID | Names the zoom, so the studio can change it. |
| `start`, `end` | number | The recording time it covers, `end` after `start`. |
| `level` | number | How many times the picture is enlarged, from 1.25 to 4. |
| `focus` | `{x, y}` | The point of the picture it zooms on, in fractions of the picture. |
| `easing` | string | `smooth`, `linear` or `instant`: how it moves in over its first 0.6 s and out over its last 0.6 s, or half its length when it is shorter than 1.2 s. |
| `followsCursor` | boolean | When true, it zooms on the pointer's slowly smoothed path instead of on `focus`. |

The part shown keeps the picture's shape, centred on the focus and moved back inside the crop at its edges, so the video keeps the recording's size. **Auto Zoom** proposes zooms from `cursor.json`: one over each group of presses at most 3 s apart, from 0.8 s before the first to 1.8 s after the last, on where they were pressed; one over each typing burst, from 0.6 s before to 1.2 s after, on the last press up to 15 s before it, or following the pointer when there is none. Proposals at most 1 s apart become one, which follows the pointer when its points are too far apart for one view. The proposals replace the zooms there were, as one revision.

### A camera layout

| Field | Type | Meaning |
| --- | --- | --- |
| `shown` | boolean | Whether the camera shows at all. |
| `placement` | string | `bubble`, over the picture in a corner, or `side`, in a panel of its own beside the picture. |
| `shape` | string | A bubble's shape: `circle`, `square` or `rectangle` (4:3), the last two with rounded corners. |
| `size` | number | From 0.15 to 0.5, a share of the picture's shorter side: a bubble's height, or a side panel's width. |
| `corner` | string | `topLeft`, `topRight`, `bottomLeft` or `bottomRight`: a bubble's corner, 4% of the picture's shorter side in from its edges; a side panel takes the corner's side. |
| `hidden` | `[{start, end}]` | Spans of recording time the camera is hidden in, in order and apart. Hiding over a span joins it with those it touches; showing over part of one splits it. |

The camera fills its place without stretching, cut to its shape. A side panel is as tall as the picture, with a gap of the padding, or 2% of the picture's shorter side, between them, on the frame's background or on charcoal without a frame.

### A frame

| Field | Type | Meaning |
| --- | --- | --- |
| `background` | string | One of the screenshot editor's backgrounds by key: `gradient-dusk`, `gradient-ocean`, `gradient-sunset`, `gradient-mint`, `gradient-candy`, `gradient-graphite`, `solid-white`, `solid-charcoal` or `wallpaper` (the desktop wallpaper, blurred). Transparent is refused, since an MP4 has no transparency. |
| `padding` | number | From 0 to 0.25: the space around the picture as a share of the geometric mean of its sides. |
| `cornerRadius` | number | From 0 to 40 points, drawn at 2 pixels of the recorded picture per point. |
| `shadow` | number | From 0 to 1; its reach follows the padding. |
| `aspect` | string | The canvas's shape: `auto` (the picture's own, plus padding), `16:9`, `4:3` or `1:1`. The canvas is widened or heightened to it, the picture centred. |

### The export

Export MP4 writes the `export` folder beside `recording.mp4`, replacing an earlier one only once the new one is complete, so a failed or cancelled export leaves the earlier one as it was and nothing half-written:

| File | What it is |
| --- | --- |
| `export.mp4` | The edited video, fast start (moov before mdat), H.264 with the sound of every track mixed into AAC. |
| `audio.m4a` | The sound of `export.mp4` alone. |
| `keyframes.webp` | Stills taken from `export.mp4`'s own frames, in the grid `recording.json` describes for a recording. |
| `annotations.json` | The marks on the export's clock: each mark once for every span of the export that plays it. Positions stay fractions of the recorded picture, which `video` names. |
| `export.json` | What the folder holds: the revision exported, its length, `export.mp4`'s size, frame rate and fast start, and the keyframes grid. |

The studio exports at a size of 720p, 1080p, 1440p or 4K, the canvas fitted into 1280 by 720, 1920 by 1080, 2560 by 1440 or 3840 by 2160 (turned for a tall canvas), or at the recorded picture's own pixels, and at 30 or 60 frames a second. Every frame then sits on that grid, and each carries every mark shown at any moment it is on screen for. The studio's player draws its frames the same way, at 1080p.

### Marks

Marks stay in `annotations.json` on recording time ([format](annotations.md#recordings)). Marks are placed on the picture, so a crop or zoom moves and scales them with it: masks are burned into the recording's own pixels before the picture is scaled, and other marks and the pointer are drawn over the scaled picture at the video's resolution. Each mark is shown wherever the edited video plays a recording moment the mark is shown at: a mark across a cut shows on both sides of the join, a mark wholly inside a cut or outside the trim is not shown, and a mark in a sped-up span shows for a shorter time. `export.mp4` is made the same way, so a mask covers every exported frame that shows a moment it covers; a sped-up span plays faster on the same fixed grid of frames. An edit removes an earlier export. The recording's own `keyframes.webp` and `audio.m4a` cover the whole recording and do not follow the edit; the export's do ([the export](#the-export)).
