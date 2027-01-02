import { vi } from "vitest";
import { z } from "zod";
import { S3StandIn, s3Host } from "./s3-stand-in";

// A stand-in for the owner's model endpoint in the Gemini API's shape: the Files API (resumable
// upload, get, delete), countTokens and generateContent. It keeps every file uploaded and every
// call made, so tests can see exactly what left the Worker, and answers like a model that hears
// and sees unless a test scripts another answer. The live run calls the real Gemini API.

export const geminiHost = "generativelanguage.googleapis.com";

export type StandInPart = { text?: string; inline_data?: { mime_type: string; data: string }; file_data?: { mime_type: string; file_uri: string } };

export type Call = { method: "countTokens" | "generateContent"; model: string; apiKey: string | null; parts: StandInPart[] };

export type StoredFile = { name: string; displayName: string; mimeType: string; bytes: Uint8Array; deleted: boolean };

// What kind of call it is, from what it carries.
export type CallKind = "speech-check" | "image-check" | "transcript" | "images" | "summary";

export type Answer = { status: number; body: unknown } | { text: string; inputTokens?: number; outputTokens?: number };

export const spokenTranscript = {
  language: "en",
  segments: [
    { start: 1.2, end: 4.8, text: "I'm trying to download the report as a CSV." },
    { start: 17.1, end: 18.4, text: "It's still grey." },
  ],
};

export const describedFrames = {
  frames: [
    { tile: 1, description: "A reports page with an Export CSV button.", visibleText: "Reports Export CSV" },
    { tile: 2, description: "The Export CSV button is circled in red and still grey.", visibleText: "Export CSV" },
  ],
};

export const summarised = {
  summary: "The author shows that the Export CSV button stays grey, so the report cannot be downloaded.",
  highlights: [{ start: 17.1, text: "Export CSV is circled and still grey." }],
};

const defaultAnswers: Record<CallKind, string> = {
  "speech-check": JSON.stringify({ answer: "Houston, Tranquility Base here. The Eagle has landed." }),
  "image-check": JSON.stringify({ answer: "An orange circle beside the words ORCHID 58." }),
  transcript: JSON.stringify(spokenTranscript),
  images: JSON.stringify(describedFrames),
  summary: JSON.stringify(summarised),
};

const created = 200;

const badRequest = 400;

const notFound = 404;

const defaultTokens = 1000;

const defaultOutputTokens = 200;

const filePath = /^\/v1beta\/(files\/[\w-]+)$/;

const modelPath = /^\/v1beta\/models\/([^:]+):(countTokens|generateContent)$/;

const standInPart = z.object({
  text: z.string().optional(),
  inline_data: z.object({ mime_type: z.string(), data: z.string() }).optional(),
  file_data: z.object({ mime_type: z.string(), file_uri: z.string() }).optional(),
});

const modelRequest = z.object({
  contents: z.array(z.object({ parts: z.array(standInPart) })),
  generationConfig: z.object({ responseJsonSchema: z.unknown() }).optional(),
});

// Bounds the real Gemini API refuses in a response schema, answering 400 "too many states".
const refusedSchemaBound = /"(minimum|maximum|exclusiveMinimum|exclusiveMaximum|minLength|maxLength|minItems|maxItems)":/;

const modelMethod = z.enum(["countTokens", "generateContent"]);

const uploadStart = z.object({ file: z.object({ display_name: z.string() }) });

export type StandIns = { s3: S3StandIn; gemini: GeminiStandIn };

export class GeminiStandIn {
  readonly files = new Map<string, StoredFile>();
  readonly calls: Call[] = [];
  readonly bodies: Uint8Array[] = [];
  tokens = defaultTokens;
  // A test replaces this to script answers, such as a refusal or an invalid result.
  answer: (kind: CallKind, call: Call) => Answer = (kind) => ({ text: defaultAnswers[kind] });
  private pending = new Map<string, { displayName: string; mimeType: string }>();
  private nextId = 1;

  kindOf(parts: StandInPart[]): CallKind {
    const media = parts.find((p) => p.inline_data !== undefined || p.file_data !== undefined);
    const mime = media?.inline_data?.mime_type ?? media?.file_data?.mime_type;
    if (media?.inline_data !== undefined) return mime?.startsWith("audio/") ? "speech-check" : "image-check";
    if (mime === undefined) return "summary";
    return mime.startsWith("audio/") ? "transcript" : "images";
  }

  generateCalls(): Call[] {
    return this.calls.filter((c) => c.method === "generateContent");
  }

  fetch = async (input: RequestInfo | URL, init?: RequestInit): Promise<Response> => {
    const request = new Request(input, init);
    const url = new URL(request.url);
    const body = new Uint8Array(await request.arrayBuffer());
    this.bodies.push(body);
    if (url.pathname === "/upload/v1beta/files" && url.searchParams.has("upload_id")) return this.finishUpload(url, request, body);
    if (url.pathname === "/upload/v1beta/files") return this.startUpload(request, body);
    const file = filePath.exec(url.pathname)?.[1];
    if (file !== undefined) return this.fileCall(file, request.method);
    const model = modelPath.exec(url.pathname);
    if (model === null) return Response.json({ error: { message: "Not found" } }, { status: notFound });
    const [, name = "", method = ""] = model;
    const parsed = modelRequest.parse(JSON.parse(new TextDecoder().decode(body)));
    const call: Call = { method: modelMethod.parse(method), model: decodeURIComponent(name), apiKey: request.headers.get("x-goog-api-key"), parts: parsed.contents[0]?.parts ?? [] };
    this.calls.push(call);
    if (call.method === "countTokens") return Response.json({ totalTokens: this.tokens });
    if (refusedSchemaBound.test(JSON.stringify(parsed.generationConfig?.responseJsonSchema ?? {})))
      return Response.json({ error: { message: "The specified schema produces a constraint that has too many states for serving." } }, { status: badRequest });
    const answer = this.answer(this.kindOf(call.parts), call);
    if ("status" in answer) return Response.json(answer.body, { status: answer.status });
    return Response.json({
      candidates: [{ content: { parts: [{ text: answer.text }] }, finishReason: "STOP" }],
      usageMetadata: { promptTokenCount: answer.inputTokens ?? this.tokens, candidatesTokenCount: answer.outputTokens ?? defaultOutputTokens },
    });
  };

  private startUpload(request: Request, body: Uint8Array): Response {
    const id = `up${this.nextId++}`;
    const meta = uploadStart.parse(JSON.parse(new TextDecoder().decode(body)));
    this.pending.set(id, { displayName: meta.file.display_name, mimeType: request.headers.get("x-goog-upload-header-content-type") ?? "" });
    return new Response(null, { status: created, headers: { "x-goog-upload-url": `https://${geminiHost}/upload/v1beta/files?upload_id=${id}` } });
  }

  private finishUpload(url: URL, request: Request, bytes: Uint8Array): Response {
    const id = url.searchParams.get("upload_id") ?? "";
    const pending = this.pending.get(id);
    if (pending === undefined || request.headers.get("x-goog-upload-command") !== "upload, finalize") return Response.json({ error: { message: "Bad upload" } }, { status: badRequest });
    const name = `files/f${this.nextId++}`;
    this.files.set(name, { name, ...pending, bytes, deleted: false });
    return Response.json({ file: this.shown(name) });
  }

  private shown(name: string) {
    const file = this.files.get(name);
    return { name, uri: `https://${geminiHost}/v1beta/${name}`, mimeType: file?.mimeType ?? "", state: "ACTIVE" };
  }

  private fileCall(name: string, method: string): Response {
    const file = this.files.get(name);
    if (file === undefined || file.deleted) return Response.json({ error: { message: "No such file" } }, { status: notFound });
    if (method === "DELETE") {
      file.deleted = true;
      return Response.json({});
    }
    return Response.json(this.shown(name));
  }
}

// Sends the Worker's calls to R2's S3 endpoint and to the model endpoint to fresh stand-ins.
export function useStandIns(): StandIns {
  const s3 = new S3StandIn();
  const gemini = new GeminiStandIn();
  vi.spyOn(globalThis, "fetch").mockImplementation((input, init) => {
    const host = new URL(input instanceof Request ? input.url : String(input)).host;
    if (host === s3Host) return s3.fetch(input, init);
    if (host === geminiHost) return gemini.fetch(input, init);
    return Promise.reject(new Error(`No stand-in for ${host}`));
  });
  return { s3, gemini };
}
