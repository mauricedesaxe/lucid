import { env, exports } from "cloudflare:workers";
import { beforeEach, describe, expect, test } from "vitest";
import { z } from "zod";
import demoVideo from "../media/demo.mp4";
import worker from "../src/index";
import { resolveRange } from "../src/range";
import { completeRevision, owner, ownerToken, resetStorage, startUpload, uploadFile, useS3StandIn } from "./fixtures";
import type { S3StandIn } from "./s3-stand-in";

const demoBytes = new Uint8Array(demoVideo);

const serverError = 500;
const unsatisfiableRange = /^bytes \*\/\d+$/;
const linkPattern = /^https:\/\/lucid\.test\/s\/([A-Za-z0-9_-]{43})$/;

// Every request in these tests must get an answer the Worker chose, never a crash.
async function get(path: string, init?: RequestInit): Promise<Response> {
  const response = await exports.default.fetch(new Request(`https://lucid.test${path}`, init));
  expect(response.status).toBeLessThan(serverError);
  return response;
}

// MP4 boxes start with a 4-byte size and a 4-byte type.
function topLevelBoxes(bytes: Uint8Array): string[] {
  const view = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
  const types: string[] = [];
  for (let offset = 0; offset + 8 <= bytes.byteLength; ) {
    const size = view.getUint32(offset);
    types.push(String.fromCharCode(...bytes.subarray(offset + 4, offset + 8)));
    if (size < 8) break;
    offset += size;
  }
  return types;
}

const created = z.object({ id: z.string() });

const grantCreated = z.object({ id: z.string(), url: z.string() });

const revokedGrant = z.object({ revokedAt: z.string().nullable() });

const shownCapture = z.object({
  approvedRevision: z.number().nullable(),
  revisions: z.array(z.object({ number: z.number() })),
  grants: z.array(z.object({ id: z.string() })),
});

type SharedDemo = { captureId: string; grantId: string; path: string };

const lastCharacter = /.$/;

// Uploads, approves and shares the demo recording through the owner API, as the Mac app will.
async function sharedDemo(): Promise<SharedDemo> {
  const capture = created.parse(await (await owner("/api/captures", { body: { title: "Lucid sample recording", description: "The spec, read aloud." } })).json());
  await uploadFile(capture.id, 1, { file: "rendition", bytes: demoBytes });
  await completeRevision(capture.id, 1, { status: 201 });
  expect((await owner(`/api/captures/${capture.id}/revisions/1/approve`, { body: {} })).status).toBe(200);
  const grant = grantCreated.parse(await (await owner(`/api/captures/${capture.id}/grants`, { body: {} })).json());
  const token = linkPattern.exec(grant.url)?.[1];
  expect(token).toBeDefined();
  return { captureId: capture.id, grantId: grant.id, path: `/s/${token}` };
}

let standIn: S3StandIn;

beforeEach(async () => {
  standIn = useS3StandIn();
  await resetStorage();
});

describe("GET /health", () => {
  test("answers ok", async () => {
    const response = await get("/health");
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ status: "ok" });
  });
});

describe("share player", () => {
  test("serves the player page of a live grant, never cached", async () => {
    const { path } = await sharedDemo();
    const response = await get(path);
    expect(response.status).toBe(200);
    expect(response.headers.get("content-type")).toContain("text/html");
    expect(response.headers.get("cache-control")).toBe("private, no-store");
    const html = await response.text();
    expect(html).toContain(`<video controls playsinline preload="metadata" src="${path}/video.mp4">`);
    expect(html).toContain("Lucid sample recording");
  });

  test.each(["/s/unknown", "/s/demo", "/s/%3Cscript%3E", `/s/${"a".repeat(43)}`, "/nope"])("answers 404 for %s", async (path) => {
    const response = await get(path);
    expect(response.status).toBe(404);
    expect(await response.text()).toContain("This link is not available");
  });

  test("answers 404 for a trailing slash", async () => {
    const { path } = await sharedDemo();
    expect((await get(`${path}/`)).status).toBe(404);
  });

  test("refuses other methods", async () => {
    const { path } = await sharedDemo();
    expect((await get(path, { method: "POST" })).status).toBe(405);
  });
});

describe("shared video", () => {
  test("is the approved fast-start MP4: moov comes before mdat", async () => {
    const { path } = await sharedDemo();
    const response = await get(`${path}/video.mp4`);
    expect(response.status).toBe(200);
    expect(response.headers.get("content-type")).toBe("video/mp4");
    expect(response.headers.get("accept-ranges")).toBe("bytes");
    expect(response.headers.get("cache-control")).toBe("private, no-store");
    const served = new Uint8Array(await response.arrayBuffer());
    expect(served).toEqual(demoBytes);
    const boxes = topLevelBoxes(served);
    expect(boxes.indexOf("moov")).toBeGreaterThan(-1);
    expect(boxes.indexOf("moov")).toBeLessThan(boxes.indexOf("mdat"));
  });

  test("serves a byte range", async () => {
    const { path } = await sharedDemo();
    const response = await get(`${path}/video.mp4`, { headers: { range: "bytes=100-199" } });
    expect(response.status).toBe(206);
    expect(response.headers.get("content-range")).toBe(`bytes 100-199/${demoBytes.byteLength}`);
    expect(new Uint8Array(await response.arrayBuffer())).toEqual(demoBytes.subarray(100, 200));
  });

  test("answers 416 for a range past the end", async () => {
    const { path } = await sharedDemo();
    const response = await get(`${path}/video.mp4`, { headers: { range: "bytes=999999999-" } });
    expect(response.status).toBe(416);
    expect(response.headers.get("content-range")).toMatch(unsatisfiableRange);
  });

  test("sends headers only for HEAD", async () => {
    const { path } = await sharedDemo();
    const response = await get(`${path}/video.mp4`, { method: "HEAD" });
    expect(response.status).toBe(200);
    expect(Number(response.headers.get("content-length"))).toBe(demoBytes.byteLength);
    expect(await response.text()).toBe("");
  });

  // The runtime drops a HEAD body on the way out, so only a direct call shows what the Worker built.
  test("builds no body for HEAD", async () => {
    const { path } = await sharedDemo();
    const request: Request<unknown, IncomingRequestCfProperties> = new Request(`https://lucid.test${path}/video.mp4`, {
      method: "HEAD",
    });
    const response = await worker.fetch(request, env);
    expect(response.body).toBeNull();
  });
});

describe("revoking a grant", () => {
  test("stops the page and the video at the next request, and leaves other grants playing", async () => {
    const { captureId, grantId, path } = await sharedDemo();
    const other = grantCreated.parse(await (await owner(`/api/captures/${captureId}/grants`, { body: {} })).json());
    const revoked = await owner(`/api/grants/${grantId}/revoke`, { body: {} });
    expect(revoked.status).toBe(200);
    expect(revokedGrant.parse(await revoked.json()).revokedAt).not.toBeNull();

    for (const [suffix, init] of [["", {}], ["/video.mp4", {}], ["/video.mp4", { headers: { range: "bytes=0-99" } }]] as const) {
      const response = await get(`${path}${suffix}`, init);
      expect(response.status).toBe(404);
      expect(response.headers.get("cache-control")).toBe("private, no-store");
      expect(response.headers.get("content-type")).toContain("text/html");
    }
    expect((await get(`${new URL(other.url).pathname}/video.mp4`)).status).toBe(200);
  });
});

describe("approving a new revision", () => {
  test("switches the grant to it, and an If-Range for the old one gets the whole new file", async () => {
    const { captureId, path } = await sharedDemo();
    const first = await get(`${path}/video.mp4`, { method: "HEAD" });
    const oldEtag = first.headers.get("etag") ?? "";
    const newer = demoBytes.subarray(0, 5000);
    await uploadFile(captureId, 2, { file: "rendition", bytes: newer });
    await completeRevision(captureId, 2, { status: 201 });
    // Registered but not approved: guests still get revision 1.
    expect(Number((await get(`${path}/video.mp4`, { method: "HEAD" })).headers.get("content-length"))).toBe(demoBytes.byteLength);

    expect((await owner(`/api/captures/${captureId}/revisions/2/approve`, { body: {} })).status).toBe(200);
    const stale = await get(`${path}/video.mp4`, { headers: { range: "bytes=0-9", "if-range": oldEtag } });
    expect(stale.status).toBe(200);
    expect(new Uint8Array(await stale.arrayBuffer())).toEqual(newer);
  });
});

describe("owner API", () => {
  test("shows a capture with its revisions and grants, never a link", async () => {
    const { captureId, grantId } = await sharedDemo();
    const response = await owner(`/api/captures/${captureId}`);
    expect(response.status).toBe(200);
    const shown = shownCapture.parse(await response.json());
    expect(shown.approvedRevision).toBe(1);
    expect(shown.revisions.map((r) => r.number)).toEqual([1]);
    expect(shown.grants.map((g) => g.id)).toEqual([grantId]);
    expect(JSON.stringify(shown)).not.toContain("/s/");
  });

  test("stores only the hash of a link's secret", async () => {
    const { path } = await sharedDemo();
    const rows = await env.DB.prepare("SELECT * FROM grants").all();
    expect(JSON.stringify(rows.results)).not.toContain(path.slice(3));
  });

  test.each([
    ["/api/captures", { title: "" }],
    ["/api/captures", { description: "no title" }],
    ["/api/captures", "not an object"],
  ])("refuses an invalid body for %s", async (path, invalid) => {
    const response = await owner(path, { body: invalid });
    expect(response.status).toBe(400);
  });

  test("refuses to approve a revision that does not exist", async () => {
    const capture = created.parse(await (await owner("/api/captures", { body: { title: "A" } })).json());
    expect((await owner(`/api/captures/${capture.id}/revisions/1/approve`, { body: {} })).status).toBe(404);
  });

  // Everything an owner call could write: captures and their approvals, revisions and grants.
  async function ownerState(): Promise<unknown[]> {
    const rows = await env.DB.batch([
      env.DB.prepare("SELECT id, approved_revision FROM captures ORDER BY id"),
      env.DB.prepare("SELECT capture_id, number, etag FROM revisions ORDER BY capture_id, number"),
      env.DB.prepare("SELECT id, revoked_at FROM grants ORDER BY id"),
      env.DB.prepare("SELECT id, state FROM uploads ORDER BY id"),
      env.DB.prepare("SELECT capture_id, revision, file, etag FROM revision_files ORDER BY capture_id, revision, file"),
    ]);
    return rows.map((r) => r.results);
  }

  // Rule: only the owner token can use the owner API, on every route, and a refused call
  // changes nothing. Bounded check: every route with every kind of credential below.
  test("answers 401 and changes nothing for anyone without the owner token", async () => {
    const { captureId, grantId } = await sharedDemo();
    const { id: uploadId } = await startUpload(captureId, 2, { file: "audio", size: 100 });
    const before = await ownerState();
    const putsBefore = standIn.puts.length;
    const routes: [string, unknown][] = [
      ["/api/captures", { title: "Intruder" }],
      [`/api/captures/${captureId}`, undefined],
      [`/api/captures/${captureId}/revisions/2/uploads`, { file: "rendition", size: 100, partSize: 5 * 1024 * 1024 }],
      [`/api/captures/${captureId}/revisions/2/complete`, {}],
      [`/api/uploads/${uploadId}`, undefined],
      [`/api/uploads/${uploadId}/parts`, { parts: [{ number: 1, md5: "A".repeat(22) + "==" }] }],
      [`/api/uploads/${uploadId}/complete`, { parts: [{ number: 1, md5: "A".repeat(22) + "==" }] }],
      [`/api/uploads/${uploadId}/abort`, {}],
      [`/api/captures/${captureId}/revisions/1/approve`, {}],
      [`/api/captures/${captureId}/grants`, {}],
      [`/api/grants/${grantId}/revoke`, {}],
      ["/api/unknown", {}],
    ];
    const credentials = [null, "", "wrong", ownerToken.slice(1), `${ownerToken}x`, ownerToken.replace(lastCharacter, "1"), "0d4b119cd33d9d601d23e45c6d66b855313570744936dee03a7521fab900d424"];
    for (const [path, payload] of routes) {
      for (const token of credentials) {
        const response = await owner(path, { body: payload, token });
        expect(response.status, `${path} with ${String(token)}`).toBe(401);
      }
      const basic = await get(path, { method: "POST", headers: { authorization: `Basic ${btoa(`owner:${ownerToken}`)}` } });
      expect(basic.status).toBe(401);
    }
    const after = await ownerState();
    expect(after).toEqual(before);
    expect(standIn.puts.length).toBe(putsBefore);
    expect([...standIn.uploads.keys()]).toHaveLength(1);
  });
});

describe("resolveRange", () => {
  test.each([
    [null, { kind: "full" }],
    ["bytes=0-9", { kind: "partial", range: { start: 0, end: 9 } }],
    ["bytes=90-", { kind: "partial", range: { start: 90, end: 99 } }],
    ["bytes=-10", { kind: "partial", range: { start: 90, end: 99 } }],
    ["bytes=-500", { kind: "partial", range: { start: 0, end: 99 } }],
    ["bytes=50-5000", { kind: "partial", range: { start: 50, end: 99 } }],
    ["bytes=100-", { kind: "unsatisfiable" }],
    ["bytes=-0", { kind: "unsatisfiable" }],
    ["bytes=9-3", { kind: "full" }],
    ["bytes=-", { kind: "full" }],
    ["bytes=0-1,5-6", { kind: "full" }],
    ["items=0-1", { kind: "full" }],
  ] as const)("reads %s for a 100-byte file", (header, expected) => {
    expect(resolveRange(header, 100)).toEqual(expected);
  });
});
