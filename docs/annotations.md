# Still annotations format (annotations.json)

Lucid saves the marks drawn on a screenshot in a JSON file beside its PNG, as decision 6 in the [spec](spec.md) chose: vector shapes, normalized boxes and notes, never pixels. The PNG stays the untouched original, and the marks can be edited again at any time.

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

Timestamps and time ranges, which decision 6 also names, belong to recordings and will come in a later version of this format.
