import { z } from "zod";
import { publicAnnotations } from "../annotations";

// What each processing operation asks the model, the JSON schema its answer must follow, and the
// validation every answer passes before it is stored. The model's answer is never trusted: an
// answer that fails these checks fails the job rather than being kept.

export const operations = ["transcript", "images", "summary"] as const;

export type Operation = (typeof operations)[number];

const maxSeconds = 24 * 60 * 60;

const seconds = z.number().min(0).max(maxSeconds);

const maxTiles = 100;

// The keyframe sheet's layout, from recording.json's `keyframes`, sent when the revision completes.
export const keyframeSheet = z
  .strictObject({
    columns: z.number().int().min(1).max(10),
    tileWidth: z.number().int().positive().max(4096),
    tileHeight: z.number().int().positive().max(4096),
    times: z.array(seconds).min(1).max(maxTiles),
  })
  .refine(({ times }) => times.every((t, i) => i === 0 || t >= (times[i - 1] ?? 0)), { message: "times must not go back", path: ["times"] });

export type KeyframeSheet = z.infer<typeof keyframeSheet>;

const text = z.string().trim().min(1).max(4000);

// The shapes asked of the model. Only shapes go into the JSON schema; the checks below add the rest.
const transcriptAnswer = z.object({
  language: z.string().min(2).max(35),
  segments: z.array(z.object({ start: seconds, end: seconds, text })).max(10_000),
});

export const imagesAnswer = z.object({
  frames: z.array(z.object({ tile: z.number().int().min(1).max(maxTiles), description: text, visibleText: z.string().max(4000) })).max(maxTiles),
});

const summaryAnswer = z.object({
  summary: text,
  highlights: z.array(z.object({ start: seconds, text })).max(8),
});

function inOrder(values: number[]): boolean {
  return values.every((value, i) => i === 0 || value >= (values[i - 1] ?? 0));
}

export const transcriptResult = transcriptAnswer
  .refine(({ segments }) => segments.every((s) => s.end >= s.start), { message: "A segment ends before it starts" })
  .refine(({ segments }) => inOrder(segments.map((s) => s.start)), { message: "Segments are out of order" });

export type Transcript = z.infer<typeof transcriptResult>;

// Times come from the sheet's own layout, never from the model.
export const storedFrame = z.object({ tile: z.number().int(), time: seconds.nullable(), description: text, visibleText: z.string() });

export const imagesResult = z.object({ frames: z.array(storedFrame) });

export type Images = z.infer<typeof imagesResult>;

export const summaryResult = summaryAnswer.refine(({ highlights }) => inOrder(highlights.map((h) => h.start)), { message: "Highlights are out of order" });

export type Summary = z.infer<typeof summaryResult>;

export const resultSchemas = { transcript: transcriptResult, images: imagesResult, summary: summaryResult } as const;

// Gemini refuses a schema with bounds on numbers, lengths or item counts ("too many states for
// serving"), so the schema sent holds only the shape; the Zod checks above still apply each bound.
const boundKeywords = new Set(["minimum", "maximum", "exclusiveMinimum", "exclusiveMaximum", "minLength", "maxLength", "minItems", "maxItems"]);

function withoutBounds(schema: object): object {
  return Object.fromEntries(Object.entries(schema).flatMap(([key, inner]) => (boundKeywords.has(key) ? [] : [[key, shapeOnly(inner)]])));
}

function shapeOnly(value: unknown): unknown {
  if (Array.isArray(value)) return value.map(shapeOnly);
  return typeof value === "object" && value !== null ? withoutBounds(value) : value;
}

function jsonSchema(schema: z.ZodType): object {
  const { $schema: _, ...rest } = z.toJSONSchema(schema, { io: "input" });
  return withoutBounds(rest);
}

export const answerSchemas = {
  transcript: jsonSchema(transcriptAnswer),
  images: jsonSchema(imagesAnswer),
  summary: jsonSchema(summaryAnswer),
} as const;

// The most output each call may spend, reserved against the day's cap before the call.
export const maxOutputTokens: Record<Operation, number> = { transcript: 65_536, images: 16_384, summary: 8192 };

type Problem = { problem: string };

export function parsed<T extends z.ZodType>(schema: T, answer: string): z.infer<T> | Problem {
  let value: unknown;
  try {
    value = JSON.parse(answer);
  } catch {
    return { problem: "The model's answer is not JSON" };
  }
  const result = schema.safeParse(value);
  return result.success ? result.data : { problem: `The model's answer failed validation: ${z.prettifyError(result.error)}` };
}

export function isProblem(value: unknown): value is Problem {
  return typeof value === "object" && value !== null && "problem" in value;
}

export function checkImages(answer: string, sheet: KeyframeSheet | undefined): Images | Problem {
  const frames = parsed(imagesAnswer, answer);
  if (isProblem(frames)) return frames;
  const tiles = frames.frames.map((f) => f.tile);
  if (new Set(tiles).size !== tiles.length || !inOrder(tiles)) return { problem: "The model's answer lists tiles twice or out of order" };
  if (sheet !== undefined && tiles.some((tile) => tile > sheet.times.length)) return { problem: `The model described a tile past the sheet's ${sheet.times.length}` };
  return { frames: frames.frames.map((f) => ({ ...f, time: sheet?.times[f.tile - 1] ?? null })) };
}

const secondsPerMinute = 60;

const clockDigits = 2;

export function clock(value: number): string {
  const whole = Math.floor(value);
  return `${String(Math.floor(whole / secondsPerMinute)).padStart(clockDigits, "0")}:${String(whole % secondsPerMinute).padStart(clockDigits, "0")}`;
}

// The public text of annotations.json: each mark that carries text, with its kind and time. Masks
// are left out. A file that is not the public format gives nothing (the upload refuses such a file).
export function markLines(annotations: string | undefined): string[] {
  if (annotations === undefined) return [];
  let value: unknown;
  try {
    value = JSON.parse(annotations);
  } catch {
    return [];
  }
  const file = publicAnnotations.safeParse(value);
  if (!file.success) return [];
  return file.data.marks.flatMap((mark) => {
    const words = mark.text?.trim();
    if (mark.kind === "mask" || words === undefined || words === "") return [];
    const time = mark.start === undefined ? "" : `[${clock(mark.start)}${mark.end === undefined ? "" : `-${clock(mark.end)}`}] `;
    return [`${time}${mark.kind}: ${words}`];
  });
}

export type SummaryInputs = { transcript: Transcript; images: Images; marks: string[] };

export const prompts = {
  transcript:
    "Transcribe every word spoken in the attached audio, verbatim, in the language spoken. Do not summarise, correct, translate or leave out words. " +
    "Split it into segments of one sentence or short phrase each. Give each segment's start and end in seconds from the start of the audio, as exactly as you can. " +
    'If nothing is spoken, return no segments and the language "und"; otherwise the language is the BCP 47 code of the main language spoken.',
  images(sheet: KeyframeSheet | undefined, marks: string[]): string {
    const layout =
      sheet === undefined
        ? "a grid read left to right, then top to bottom"
        : `${sheet.times.length} tiles in a grid of ${sheet.columns} columns, read left to right, then top to bottom`;
    const noted = marks.length === 0 ? "" : ` The author's marks that carry text are:\n${marks.join("\n")}`;
    return (
      `The attached image is a sheet of keyframes from a screen recording: ${layout}. Tile 1 is the top left. ` +
      "For each tile, describe in one or two sentences what the screen shows, including any marks drawn on it, and copy the text readable on it into visibleText." +
      noted
    );
  },
  summary({ transcript, images, marks }: SummaryInputs): string {
    const spoken = transcript.segments.map((s) => `[${clock(s.start)}] ${s.text}`);
    const seen = images.frames.map((f) => `[${f.time === null ? `tile ${f.tile}` : clock(f.time)}] ${f.description}`);
    const section = (title: string, lines: string[]) => `${title}:\n${lines.length === 0 ? "(none)" : lines.join("\n")}`;
    return [
      "Below are the transcript, the keyframe descriptions and the author's marks of one screen recording.",
      "Write a summary of one to three sentences of what the recording shows and says, and up to eight highlights: the moments worth jumping to, each with its start in seconds and one sentence.",
      "Use only what is given here.",
      section("Transcript", spoken),
      section("Keyframes", seen),
      section("Marks", marks),
    ].join("\n\n");
  },
} as const;
