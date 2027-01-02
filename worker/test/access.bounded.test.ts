import { env, exports } from "cloudflare:workers";
import { describe, expect, test } from "vitest";
import { sha256Hex } from "../src/tokens";
import { mp4, resetStorage } from "./fixtures";

// Rule (spec section 4.1, "checks the grant and revision on every guest read"): a guest request
// to a share link gets media only when its grant is live and what it gets is exactly the
// capture's current approved revision as registered; every other request is refused with the
// not-found page and no media, and no answer may be kept by a shared cache.
//
// Bounded check: every combination of
//   grant     none (unknown link) | live | revoked
//   revisions {1} | {1, 2} registered
//   approved  none | 1 | 2
//   object    the approved revision's object intact | replaced with other bytes | deleted
//   request   each path in `requests` below, an unsatisfiable range included
// run against the real Worker with its real D1 and R2 bindings.

const token = "bounded-check-link-secret-00000000000000000";
const captureId = "boundedcheckcapture000";
const other = "bounded-check-other-secret-0000000000000000";

const revisionBytes = {
  1: Uint8Array.from({ length: 40 }, (_, i) => i + 1),
  2: Uint8Array.from({ length: 56 }, (_, i) => 200 - i),
} as const;

type Revision = keyof typeof revisionBytes;

type GrantState = "none" | "live" | "revoked";

type ObjectState = "intact" | "replaced" | "deleted";

type State = { grant: GrantState; revisions: Revision[]; approved: Revision | null; object: ObjectState };

type Request = { name: string; path: string; init: RequestInit; media: "page" | "full" | "range" | "head" | "past-end" };

const rangeHeader = { range: "bytes=5-14" };

const requests: Request[] = [
  { name: "page", path: "", init: {}, media: "page" },
  { name: "page HEAD", path: "", init: { method: "HEAD" }, media: "page" },
  { name: "video", path: "/video.mp4", init: {}, media: "full" },
  { name: "video range", path: "/video.mp4", init: { headers: rangeHeader }, media: "range" },
  { name: "video HEAD", path: "/video.mp4", init: { method: "HEAD" }, media: "head" },
  { name: "video range past the end", path: "/video.mp4", init: { headers: { range: "bytes=999-" } }, media: "past-end" },
  { name: "video range, stale If-Range", path: "/video.mp4", init: { headers: { ...rangeHeader, "if-range": '"stale"' } }, media: "full" },
];

// Worked out from the rule, not from the code.
function granted(state: State): Revision | undefined {
  if (state.grant !== "live" || state.approved === null) return undefined;
  if (!state.revisions.includes(state.approved) || state.object !== "intact") return undefined;
  return state.approved;
}

async function arrange(state: State): Promise<void> {
  await resetStorage();
  await env.DB.prepare("INSERT INTO captures (id, title, description, approved_revision, created_at) VALUES (?1, 'T', 'D', ?2, 'now')")
    .bind(captureId, state.approved)
    .run();
  for (const number of state.revisions) {
    const key = `captures/${captureId}/r${number}.mp4`;
    const object = await env.MEDIA.put(key, revisionBytes[number], mp4);
    await env.DB.prepare("INSERT INTO revisions VALUES (?1, ?2, ?3, 'video/mp4', ?4, ?5, 'now')")
      .bind(captureId, number, key, object.size, object.etag)
      .run();
  }
  const approvedKey = `captures/${captureId}/r${state.approved ?? 1}.mp4`;
  if (state.object === "replaced") await env.MEDIA.put(approvedKey, Uint8Array.from({ length: 40 }, () => 7), mp4);
  if (state.object === "deleted") await env.MEDIA.delete(approvedKey);
  // Another capture's live grant is always present, so a refused link never falls through to it.
  await env.DB.prepare("INSERT INTO captures VALUES ('boundedcheckothercaptu', 'O', 'D', NULL, 'now')").run();
  await env.DB.prepare("INSERT INTO grants VALUES ('boundedcheckothergrant', ?1, 'boundedcheckothercaptu', 'now', NULL)").bind(await sha256Hex(other)).run();
  if (state.grant !== "none") {
    await env.DB.prepare("INSERT INTO grants VALUES ('boundedcheckgrant00000', ?1, ?2, 'now', ?3)")
      .bind(await sha256Hex(token), captureId, state.grant === "revoked" ? "then" : null)
      .run();
  }
}

const revisionSets: Revision[][] = [[1], [1, 2]];

function* states(): Generator<State> {
  for (const grant of ["none", "live", "revoked"] as const) {
    for (const revisions of revisionSets) {
      for (const approved of [null, 1, 2] as const) {
        for (const object of ["intact", "replaced", "deleted"] as const) yield { grant, revisions, approved, object };
      }
    }
  }
}

async function check(state: State, request: Request): Promise<void> {
  const label = `${JSON.stringify(state)} ${request.name}`;
  const response = await exports.default.fetch(new Request(`https://lucid.test/s/${token}${request.path}`, request.init));
  const bytes = new Uint8Array(await response.arrayBuffer());
  expect(response.headers.get("cache-control"), label).toBe("private, no-store");
  const revision = granted(state);
  if (revision === undefined) {
    expect(response.status, label).toBe(404);
    expect(response.headers.get("content-type"), label).toContain("text/html");
    return;
  }
  const expected = revisionBytes[revision];
  switch (request.media) {
    case "page":
      expect(response.status, label).toBe(200);
      expect(response.headers.get("content-type"), label).toContain("text/html");
      break;
    case "full":
      expect([response.status, bytes], label).toEqual([200, expected]);
      break;
    case "range":
      expect([response.status, bytes], label).toEqual([206, expected.subarray(5, 15)]);
      break;
    case "past-end":
      expect([response.status, response.headers.get("content-range"), bytes.byteLength], label).toEqual([416, `bytes */${expected.byteLength}`, 0]);
      break;
    case "head":
      expect([response.status, response.headers.get("content-length")], label).toEqual([200, String(expected.byteLength)]);
      break;
  }
}

describe("guest access, every state up to the bound", () => {
  const all = [...states()];

  test("covers every state and request up to the bound", () => {
    expect(all.length * requests.length).toBe(3 * 2 * 3 * 3 * requests.length);
  });

  // One test per state keeps each inside the per-test timeout on a slow runner.
  for (const state of all) {
    test(`serves media only for a live grant at its capture's current approved revision: ${JSON.stringify(state)}`, async () => {
      await arrange(state);
      for (const request of requests) await check(state, request);
    });
  }
});
