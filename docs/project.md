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

The edited video plays the recording from `trimStart` to `trimEnd`, leaving out each cut, with each sped-up span played `rate` times faster. A trim or cut that would leave less than a tenth of a second is refused. A file that breaks any of these rules is refused as a whole, including one with a revision that leaves less than a tenth of a second of the recording, which Lucid checks against the recording's length when it opens or exports it: the studio leaves it untouched and turns off editing and export for that recording.

### Marks

Marks stay in `annotations.json` on recording time ([format](annotations.md#recordings)). Each mark is shown wherever the edited video plays a recording moment the mark is shown at: a mark across a cut shows on both sides of the join, a mark wholly inside a cut or outside the trim is not shown, and a mark in a sped-up span shows for a shorter time. `export.mp4` is made the same way, so a mask covers every exported frame that shows a moment it covers. In a sped-up span it keeps at most one frame for each frame of the recording's frame rate, as `recording.json` gives it, and always the last frame before and the first frame after a mark starts or ends, so each mark still starts and ends on the same pictures. An edit removes an earlier `export.mp4`. `keyframes.webp` and `audio.m4a` cover the whole recording and do not follow the edit; sharing takes its keyframes from the edit.
