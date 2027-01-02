# Annotations format (annotations.json)

Lucid saves the marks drawn on a screenshot or a recording in a JSON file, as decision 6 in the [spec](spec.md) chose: vector shapes, normalized boxes and notes, never pixels. A screenshot keeps its marks beside its PNG, as below; a recording keeps them in its own folder, as [Recordings](#recordings) describes. The PNG or video stays the untouched original, and the marks can be edited again at any time.

- **Where:** `<name>.annotations.json` in the same folder as `<name>.png`, for example `Lucid 2027-01-01 at 17.05.03.annotations.json`. Deleting a screenshot from the library moves both to the Trash.
- **When:** written after every change in the still editor, replacing the file in one step.
- **Bytes:** UTF-8 JSON, pretty-printed with sorted keys, so the same marks always give the same file.

## Version 1

```json
{
  "image" : {
    "height" : 1176,
    "name" : "Lucid 2027-01-01 at 17.05.03.png",
    "width" : 1800
  },
  "marks" : [
    {
      "box" : { "height" : 0.049, "width" : 0.254, "x" : 0.118, "y" : 0.232 },
      "color" : { "alpha" : 1, "blue" : 0.12, "green" : 0.11, "red" : 0.11 },
      "id" : "0B6E2A4C-0000-4000-8000-000000000001",
      "kind" : "mask",
      "lineWidth" : 0.006,
      "mask" : "solid",
      "note" : "Customer email"
    },
    {
      "box" : { "height" : 0.049, "width" : 0.297, "x" : 0.4, "y" : 0.232 },
      "color" : { "alpha" : 1, "blue" : 0.12, "green" : 0.11, "red" : 0.11 },
      "id" : "0B6E2A4C-0000-4000-8000-000000000002",
      "kind" : "mask",
      "lineWidth" : 0.006,
      "mask" : "pixelate"
    },
    {
      "box" : { "height" : 0.05, "width" : 0.1, "x" : 0.16, "y" : 0.33 },
      "color" : { "alpha" : 1, "blue" : 0.188, "green" : 0.231, "red" : 1 },
      "id" : "0B6E2A4C-0000-4000-8000-000000000003",
      "kind" : "arrow",
      "lineWidth" : 0.006,
      "points" : [ { "x" : 0.26, "y" : 0.38 }, { "x" : 0.16, "y" : 0.33 } ]
    },
    {
      "box" : { "height" : 0.07, "width" : 0.12, "x" : 0.045, "y" : 0.295 },
      "color" : { "alpha" : 1, "blue" : 0.188, "green" : 0.231, "red" : 1 },
      "id" : "0B6E2A4C-0000-4000-8000-000000000004",
      "kind" : "circle",
      "lineWidth" : 0.006,
      "note" : "It's still grey."
    },
    {
      "box" : { "height" : 0.06, "width" : 0.3, "x" : 0.05, "y" : 0.12 },
      "color" : { "alpha" : 1, "blue" : 1, "green" : 0.518, "red" : 0.039 },
      "id" : "0B6E2A4C-0000-4000-8000-000000000005",
      "kind" : "box",
      "lineWidth" : 0.006
    },
    {
      "box" : { "height" : 0.03, "width" : 0.2, "x" : 0.05, "y" : 0.44 },
      "color" : { "alpha" : 1, "blue" : 0.349, "green" : 0.78, "red" : 0.204 },
      "id" : "0B6E2A4C-0000-4000-8000-000000000006",
      "kind" : "ink",
      "lineWidth" : 0.006,
      "points" : [ { "x" : 0.05, "y" : 0.47 }, { "x" : 0.15, "y" : 0.44 }, { "x" : 0.25, "y" : 0.46 } ]
    },
    {
      "box" : { "height" : 0.03, "width" : 0.53, "x" : 0.05, "y" : 0.21 },
      "color" : { "alpha" : 1, "blue" : 0, "green" : 0.8, "red" : 1 },
      "id" : "0B6E2A4C-0000-4000-8000-000000000007",
      "kind" : "highlight",
      "lineWidth" : 0.006
    },
    {
      "box" : { "height" : 0.045, "width" : 0.0294, "x" : 0.17, "y" : 0.31 },
      "color" : { "alpha" : 1, "blue" : 0.188, "green" : 0.231, "red" : 1 },
      "id" : "0B6E2A4C-0000-4000-8000-000000000008",
      "kind" : "step",
      "lineWidth" : 0.006,
      "number" : 1
    },
    {
      "box" : { "height" : 0.036, "width" : 0.11, "x" : 0.21, "y" : 0.385 },
      "color" : { "alpha" : 1, "blue" : 1, "green" : 1, "red" : 1 },
      "id" : "0B6E2A4C-0000-4000-8000-000000000009",
      "kind" : "text",
      "lineWidth" : 0.006,
      "text" : "Still grey"
    }
  ],
  "schema" : "lucid.annotations",
  "version" : 1
}
```

### The document

| Field | Type | Meaning |
| --- | --- | --- |
| `schema` | string | Always `lucid.annotations`. |
| `version` | integer | `1`. A reader refuses any other version rather than guess at it. |
| `image` | object | The screenshot the marks belong to: its file `name` and its size in pixels (`width`, `height`). |
| `marks` | array | The marks, drawn in this order, last on top. Mark `id`s are unique. |

### A mark

Every position is a fraction of the screenshot's width (`x`) or height (`y`), from 0 to 1, measured from the top-left corner, so marks stay in place at any export size.

| Field | Type | Kinds | Meaning |
| --- | --- | --- | --- |
| `id` | UUID string | all | Stable across edits. |
| `kind` | string | all | `arrow`, `box`, `circle`, `ink` (freehand), `highlight`, `step` (numbered badge), `text` or `mask`. |
| `box` | `{x, y, width, height}` | all | The normalized bounding box, inside the screenshot. For a box, circle, highlight, mask or step it is the shape itself. For text it is where the line of text sits; its height sets the font size. For an arrow or ink stroke it is written for other readers, and Lucid works it out again from `points` when reading. |
| `points` | `[{x, y}]` | `arrow`, `ink` | An arrow's tail then head (exactly two), or an ink stroke in drawing order (two or more). Left out for every other kind. |
| `color` | `{red, green, blue, alpha}` | all | sRGB, each 0 to 1. A highlight draws at 35% of it; a solid mask is always near-black. |
| `lineWidth` | number | all | Stroke width as a fraction of the screenshot's shorter side, above 0 and at most 1. |
| `text` | string | `text` only | The words drawn. |
| `number` | integer | `step` only | The step's number, from 1. |
| `mask` | string | `mask` only | `solid` fills the area; `pixelate` fills it with blocks of the whole mask's average colour, each a little lighter or darker by a variation seeded from the mark's `id`, so no block carries anything of what was under it. |
| `note` | string | any, optional | A private note about the mark. It is never drawn. |

Each kind reads only its own fields; a field that belongs to another kind is ignored. A file that breaks any of these rules is refused as a whole. The editor then leaves it untouched and turns off marking, copy and export for that screenshot; the library shows no thumbnail for it and refuses to copy it, since its masks are unknown.

### Masks and privacy

Masks are burned into a copy of the pixels before anything else happens, underneath every other mark, whatever their order in `marks`. Every image Lucid makes from a screenshot with marks starts from that copy: the styled PNG export, Copy in the editor, Copy in the library (which then puts only the PNG on the pasteboard, never the original file), the library thumbnail and text reading. So text under a mask cannot appear in any of them (spec section 4.1). The original PNG beside this file keeps its pixels and stays on this Mac.

## Recordings

A recording keeps its marks in `annotations.json` in its own folder, beside `recording.mp4`: the ink, arrows, boxes and highlights drawn over the screen while recording, and the areas to redact picked before recording or in the studio afterwards. It is the same format, version 1, with a `video` in place of `image`, and each mark adds when it shows and where the recorded picture sat.

- **When:** written when recording starts (with the areas to redact picked before it), after every mark drawn, when drawing is turned off, when recording stops, and after every change in the studio, replacing the file in one step each time. A recording Lucid quit during keeps every mark saved so far.
- **Clock:** times are seconds of recording time, the clock `recording.mp4`, `audio.m4a` and `cursor.json` use, so a pause removes the same span from the marks as from the picture.

```json
{
  "marks" : [
    {
      "box" : { "height" : 0.06, "width" : 0.3, "x" : 0.11, "y" : 0.23 },
      "color" : { "alpha" : 1, "blue" : 0.118, "green" : 0.11, "red" : 0.11 },
      "id" : "5D1E3B7A-0000-4000-8000-000000000001",
      "kind" : "mask",
      "lineWidth" : 0.006,
      "mask" : "solid",
      "source" : { "height" : 588, "width" : 900, "x" : 310, "y" : 180 },
      "start" : 0
    },
    {
      "box" : { "height" : 0.08, "width" : 0.2, "x" : 0.05, "y" : 0.3 },
      "color" : { "alpha" : 1, "blue" : 0.188, "green" : 0.231, "red" : 1 },
      "end" : 6.2,
      "id" : "5D1E3B7A-0000-4000-8000-000000000002",
      "kind" : "ink",
      "lineWidth" : 0.006,
      "points" : [ { "x" : 0.05, "y" : 0.38 }, { "x" : 0.15, "y" : 0.3 }, { "x" : 0.25, "y" : 0.36 } ],
      "source" : { "height" : 588, "width" : 900, "x" : 310, "y" : 180 },
      "start" : 2.75
    },
    {
      "box" : { "height" : 0.05, "width" : 0.3, "x" : 0.44, "y" : 0.23 },
      "color" : { "alpha" : 1, "blue" : 0.118, "green" : 0.11, "red" : 0.11 },
      "end" : 4,
      "id" : "5D1E3B7A-0000-4000-8000-000000000003",
      "kind" : "mask",
      "lineWidth" : 0.006,
      "mask" : "pixelate",
      "start" : 1.5
    }
  ],
  "schema" : "lucid.annotations",
  "version" : 1,
  "video" : {
    "height" : 1176,
    "name" : "recording.mp4",
    "width" : 1800
  }
}
```

| Field | Type | Meaning |
| --- | --- | --- |
| `video` | object | The recording the marks belong to: its file `name` in the folder and its size in pixels. |
| `start` | number | Seconds of recording time at which the mark appears, 0 or more. |
| `end` | number, optional | Seconds at which it goes, not before `start`. Left out, the mark stays to the end of the recording, as an area redacted from the whole recording does. |
| `source` | `{x, y, width, height}`, optional | Where the recorded picture sat on screen when the mark was made, in global points from the top-left of the main display, as in `cursor.json`. The mark's positions are fractions of that picture, so they stay on what they point at in the video. For a window recording they follow the window. Left out for a mark drawn on the finished video. |
| `revision` | integer, optional | The studio revision ([project.json](project.md)) shown when the mark was placed or last moved in the studio, 0 while the recording has no edits. Left out for a mark drawn while recording. Its times stay recording time, so every revision shows it wherever the edited video plays them. |

Every other field is a still mark's. A drawn mark appears when the drag ends and goes when drawing is turned off; one still on screen when recording stops stays to the end.

### Redaction and sharing

`recording.mp4` stays the untouched original on this Mac, like a screenshot's PNG. The files meant for sharing are made from it with the marks burned in, masks first: `keyframes.webp`, made when the recording is saved and made again after every change to the marks, and the `export` folder, made by Export MP4 in the studio, whose `export.mp4` plays the studio edit as [project.json](project.md#marks) describes and whose `keyframes.webp`, `audio.m4a` and `annotations.json` follow that edit ([the export](project.md#the-export)). `keyframes.webp`, like `audio.m4a`, covers the whole recording and does not follow the studio edit; the export's own keyframes follow the edit. Export MP4 writes its frames on a fixed grid of 30 or 60 a second, and each frame carries every mark shown at any moment it is on screen for, every mask included. A keyframe carries the masks of the frames near its time and the other marks shown at that time. A change to the marks removes an earlier export, so no shared file misses a newer mask. When `annotations.json` is there but cannot be read, no keyframes are made (`recording.json` names them missing), export is refused and the editor leaves the file as it is.
