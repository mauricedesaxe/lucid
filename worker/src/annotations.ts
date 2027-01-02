import { z } from "zod";

// The public subset of annotations.json (docs/annotations.md, version 1): every field guests may
// see, and nothing else. A mark's private `note`, or any field this schema does not name, makes
// the whole file refused, so a private note never reaches a shared revision.

const fraction = z.number().min(0).max(1);

const point = z.strictObject({ x: fraction, y: fraction });

const box = z.strictObject({ x: fraction, y: fraction, width: fraction, height: fraction });

const screenRect = z.strictObject({ x: z.number(), y: z.number(), width: z.number().positive(), height: z.number().positive() });

const picture = z.strictObject({ name: z.string().min(1), width: z.number().int().positive(), height: z.number().int().positive() });

const mark = z.strictObject({
  id: z.uuid(),
  kind: z.enum(["arrow", "box", "circle", "ink", "highlight", "step", "text", "mask"]),
  box,
  points: z.array(point).min(2).optional(),
  color: z.strictObject({ red: fraction, green: fraction, blue: fraction, alpha: fraction }),
  lineWidth: z.number().gt(0).max(1),
  text: z.string().optional(),
  number: z.number().int().positive().optional(),
  mask: z.enum(["solid", "pixelate"]).optional(),
  start: z.number().nonnegative().optional(),
  end: z.number().nonnegative().optional(),
  source: screenRect.optional(),
  revision: z.number().int().nonnegative().optional(),
});

export const publicAnnotations = z.union([
  z.strictObject({ schema: z.literal("lucid.annotations"), version: z.literal(1), image: picture, marks: z.array(mark) }),
  z.strictObject({ schema: z.literal("lucid.annotations"), version: z.literal(1), video: picture, marks: z.array(mark) }),
]);
