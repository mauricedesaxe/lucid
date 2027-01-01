import { describe, expect, test } from "vitest";
import { resolveRange } from "../src/range";

// Rule (RFC 9110, section 14): for a single "bytes=" range the answer is exactly
// the bytes it names that exist in the file; 416 when it names none of them;
// and the whole file when the header is not one valid range.
// Bounded check: every file size 0-24 and every header bytes=F-L with F and L
// each empty or 0-27.

const MAX_SIZE = 24;
const MAX_POS = 27;

type Expected = { kind: "full" } | { kind: "unsatisfiable" } | { kind: "bytes"; indices: number[] };

type Spec = { first: number | null; last: number | null };

// Worked out from the RFC's wording as sets of byte indices, not from the code.
function selected({ first, last }: Spec, size: number): number[] {
  const all = Array.from({ length: size }, (_, i) => i);
  if (first === null) return all.filter((i) => i >= size - (last ?? 0));
  return all.filter((i) => i >= first && (last === null || i <= last));
}

function isValid({ first, last }: Spec): boolean {
  if (first === null) return last !== null;
  return last === null || last >= first;
}

function expected(spec: Spec, size: number): Expected {
  if (!isValid(spec)) return { kind: "full" };
  const indices = selected(spec, size);
  return indices.length === 0 ? { kind: "unsatisfiable" } : { kind: "bytes", indices };
}

function actual(header: string, size: number): Expected {
  const result = resolveRange(header, size);
  if (result.kind !== "partial") return result;
  const { start, end } = result.range;
  return { kind: "bytes", indices: Array.from({ length: end - start + 1 }, (_, i) => start + i) };
}

describe("resolveRange, every single range up to the bound", () => {
  test("matches the RFC for every case", () => {
    const positions = [null, ...Array.from({ length: MAX_POS + 1 }, (_, i) => i)];
    let cases = 0;
    for (let size = 0; size <= MAX_SIZE; size++) {
      for (const first of positions) {
        for (const last of positions) {
          const header = `bytes=${first ?? ""}-${last ?? ""}`;
          expect(actual(header, size), `${header} on ${size} bytes`).toEqual(expected({ first, last }, size));
          cases++;
        }
      }
    }
    expect(cases).toBe((MAX_SIZE + 1) * (MAX_POS + 2) ** 2);
  });
});
