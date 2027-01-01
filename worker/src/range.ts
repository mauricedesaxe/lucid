import { z } from "zod";

export type ByteRange = { start: number; end: number };

// One "bytes=" range as RFC 9110 section 14.1.2 writes it: first-last,
// first- (to the end) or -suffix (the last suffix bytes).
const rangePattern = /^bytes=(\d*)-(\d*)$/;

const singleRange = z
  .string()
  .trim()
  .regex(rangePattern)
  .transform((value) => {
    const [, first = "", last = ""] = rangePattern.exec(value) ?? [];
    return { first, last };
  })
  .refine(({ first, last }) => first !== "" || last !== "");

export type RangeResult =
  | { kind: "full" }
  | { kind: "partial"; range: ByteRange }
  | { kind: "unsatisfiable" };

// A missing or malformed Range header is ignored, as RFC 9110 allows, and
// the whole file is served.
export function resolveRange(header: string | null, size: number): RangeResult {
  if (header === null) return { kind: "full" };
  const parsed = singleRange.safeParse(header);
  if (!parsed.success) return { kind: "full" };
  const { first, last } = parsed.data;
  if (first === "") {
    const suffix = Number(last);
    if (suffix === 0 || size === 0) return { kind: "unsatisfiable" };
    return { kind: "partial", range: { start: Math.max(size - suffix, 0), end: size - 1 } };
  }
  const start = Number(first);
  if (last !== "" && Number(last) < start) return { kind: "full" };
  if (start >= size) return { kind: "unsatisfiable" };
  const end = last === "" ? size - 1 : Math.min(Number(last), size - 1);
  return { kind: "partial", range: { start, end } };
}
