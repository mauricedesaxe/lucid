import { exports } from "cloudflare:workers";
import { describe, expect, test } from "vitest";
import demoVideo from "../media/demo.mp4";
import worker from "../src/index";
import { resolveRange } from "../src/range";

const demoBytes = new Uint8Array(demoVideo);

const serverError = 500;
const unsatisfiableRange = /^bytes \*\/\d+$/;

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

describe("GET /health", () => {
  test("answers ok", async () => {
    const response = await get("/health");
    expect(response.status).toBe(200);
    expect(await response.json()).toEqual({ status: "ok" });
  });
});

describe("share player", () => {
  test("serves the demo player page", async () => {
    const response = await get("/s/demo");
    expect(response.status).toBe(200);
    expect(response.headers.get("content-type")).toContain("text/html");
    const html = await response.text();
    expect(html).toContain('<video controls playsinline preload="metadata" src="/s/demo/video.mp4">');
  });

  test.each(["/s/unknown", "/s/DEMO", "/s/%3Cscript%3E", "/s/demo/", "/nope"])("answers 404 for %s", async (path) => {
    const response = await get(path);
    expect(response.status).toBe(404);
    expect(await response.text()).toContain("This link does not exist");
  });

  test("refuses other methods", async () => {
    expect((await get("/s/demo", { method: "POST" })).status).toBe(405);
  });
});

describe("demo video", () => {
  test("is a fast-start MP4: moov comes before mdat", async () => {
    const response = await get("/s/demo/video.mp4");
    expect(response.status).toBe(200);
    expect(response.headers.get("content-type")).toBe("video/mp4");
    expect(response.headers.get("accept-ranges")).toBe("bytes");
    const served = new Uint8Array(await response.arrayBuffer());
    expect(served).toEqual(demoBytes);
    const boxes = topLevelBoxes(served);
    expect(boxes.indexOf("moov")).toBeGreaterThan(-1);
    expect(boxes.indexOf("moov")).toBeLessThan(boxes.indexOf("mdat"));
  });

  test("serves a byte range", async () => {
    const response = await get("/s/demo/video.mp4", { headers: { range: "bytes=100-199" } });
    expect(response.status).toBe(206);
    expect(response.headers.get("content-range")).toBe(`bytes 100-199/${demoBytes.byteLength}`);
    expect(new Uint8Array(await response.arrayBuffer())).toEqual(demoBytes.subarray(100, 200));
  });

  test("answers 416 for a range past the end", async () => {
    const response = await get("/s/demo/video.mp4", { headers: { range: "bytes=999999999-" } });
    expect(response.status).toBe(416);
    expect(response.headers.get("content-range")).toMatch(unsatisfiableRange);
  });

  test("sends headers only for HEAD", async () => {
    const response = await get("/s/demo/video.mp4", { method: "HEAD" });
    expect(response.status).toBe(200);
    expect(Number(response.headers.get("content-length"))).toBe(demoBytes.byteLength);
    expect(await response.text()).toBe("");
  });

  // The runtime drops a HEAD body on the way out, so only a direct call shows what the Worker built.
  test("builds no body for HEAD", async () => {
    const request: Request<unknown, IncomingRequestCfProperties> = new Request("https://lucid.test/s/demo/video.mp4", {
      method: "HEAD",
    });
    const response = await worker.fetch(request);
    expect(response.body).toBeNull();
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
