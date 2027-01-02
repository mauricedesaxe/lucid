import { z } from "zod";

// The owner's model endpoint, spoken to in the Gemini API's shape: generateContent and countTokens
// for calls, and the Files API for media, which the Worker streams from R2 without reading it, so a
// call stays within Workers Free's CPU time however long the recording is.

export type Endpoint = { base: string; model: string; apiKey: string };

export type ErrorKind = "offline" | "refused";

// Why a call gave no answer: the endpoint could not be reached or was busy ("offline", worth
// retrying later), or it refused the request ("refused", which the same request will not change).
export class EndpointError extends Error {
  constructor(
    readonly kind: ErrorKind,
    message: string,
  ) {
    super(message);
  }
}

export type Part =
  | { text: string }
  | { inline_data: { mime_type: string; data: string } }
  | { file_data: { mime_type: string; file_uri: string } };

export type Usage = { inputTokens: number; outputTokens: number };

export type Generated = { text: string; usage: Usage };

export type UploadedFile = { name: string; uri: string; mimeType: string };

export type Upload = { body: ReadableStream; size: number; mimeType: string; displayName: string };

export type Generation = { parts: Part[]; schema: object; maxOutputTokens: number };

const retryableStatuses = new Set([408, 429, 500, 502, 503, 504]);

const activePolls = { attempts: 30, intervalMs: 2000 } as const;

const tokenCount = z.number().int().nonnegative();

const endpointError = z.object({ error: z.object({ message: z.string() }) });

const counted = z.object({ totalTokens: tokenCount });

const generated = z.object({
  candidates: z
    .array(
      z.object({
        content: z.object({ parts: z.array(z.object({ text: z.string().optional(), thought: z.boolean().optional() })) }).optional(),
        finishReason: z.string().optional(),
      }),
    )
    .min(1),
  usageMetadata: z.object({
    promptTokenCount: tokenCount.default(0),
    candidatesTokenCount: tokenCount.default(0),
    thoughtsTokenCount: tokenCount.default(0),
  }),
});

const fileState = z.enum(["STATE_UNSPECIFIED", "PROCESSING", "ACTIVE", "FAILED"]);

const trailingSlashes = /\/+$/;

const fileName = /^files\/[A-Za-z0-9_-]+$/;

const fileInfo = z.object({ name: z.string().regex(fileName), uri: z.string().url(), mimeType: z.string(), state: fileState.optional() });

const uploadedFile = z.object({ file: fileInfo });

function url({ base }: Endpoint, path: string): string {
  return `${base.replace(trailingSlashes, "")}/${path}`;
}

async function refusal(response: Response): Promise<EndpointError> {
  const body = await response.text();
  const parsed = endpointError.safeParse(safeJson(body));
  const message = parsed.success ? parsed.data.error.message : body.slice(0, 300);
  const kind: ErrorKind = retryableStatuses.has(response.status) ? "offline" : "refused";
  return new EndpointError(kind, `The model endpoint answered ${response.status}: ${message}`);
}

function safeJson(text: string): unknown {
  try {
    return JSON.parse(text);
  } catch {
    return undefined;
  }
}

async function send(endpoint: Endpoint, target: string, init: RequestInit): Promise<Response> {
  const headers = new Headers(init.headers);
  headers.set("x-goog-api-key", endpoint.apiKey);
  let response: Response;
  try {
    response = await fetch(target, { ...init, headers });
  } catch (error) {
    throw new EndpointError("offline", `The model endpoint could not be reached: ${String(error)}`);
  }
  if (!response.ok) throw await refusal(response);
  return response;
}

async function json<T extends z.ZodType>(response: Response, schema: T): Promise<z.infer<T>> {
  const parsed = schema.safeParse(safeJson(await response.text()));
  if (!parsed.success) throw new EndpointError("refused", `The model endpoint's answer is not in the Gemini API's shape: ${z.prettifyError(parsed.error)}`);
  return parsed.data;
}

function modelPath({ model }: Endpoint, method: string): string {
  return `v1beta/models/${encodeURIComponent(model)}:${method}`;
}

export async function countTokens(endpoint: Endpoint, parts: Part[]): Promise<number> {
  const response = await send(endpoint, url(endpoint, modelPath(endpoint, "countTokens")), {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({ contents: [{ role: "user", parts }] }),
  });
  return (await json(response, counted)).totalTokens;
}

// One call whose answer is JSON in the given schema. Thinking tokens count as output.
export async function generate(endpoint: Endpoint, { parts, schema, maxOutputTokens }: Generation): Promise<Generated> {
  const response = await send(endpoint, url(endpoint, modelPath(endpoint, "generateContent")), {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({
      contents: [{ role: "user", parts }],
      generationConfig: { responseMimeType: "application/json", responseJsonSchema: schema, maxOutputTokens, temperature: 0 },
    }),
  });
  const answer = await json(response, generated);
  const { promptTokenCount, candidatesTokenCount, thoughtsTokenCount } = answer.usageMetadata;
  const usage = { inputTokens: promptTokenCount, outputTokens: candidatesTokenCount + thoughtsTokenCount };
  const [candidate] = answer.candidates;
  const text = (candidate?.content?.parts ?? [])
    .filter((part) => part.thought !== true)
    .map((part) => part.text ?? "")
    .join("");
  return { text, usage };
}

// Streams the bytes to the Files API and waits until the file can be used in a call.
export async function uploadFile(endpoint: Endpoint, { body, size, mimeType, displayName }: Upload): Promise<UploadedFile> {
  const started = await send(endpoint, url(endpoint, "upload/v1beta/files"), {
    method: "POST",
    headers: {
      "content-type": "application/json",
      "x-goog-upload-protocol": "resumable",
      "x-goog-upload-command": "start",
      "x-goog-upload-header-content-length": String(size),
      "x-goog-upload-header-content-type": mimeType,
    },
    body: JSON.stringify({ file: { display_name: displayName } }),
  });
  const target = started.headers.get("x-goog-upload-url");
  if (target === null) throw new EndpointError("refused", "The model endpoint gave no upload address");
  const { readable, writable } = new FixedLengthStream(size);
  const piping = body.pipeTo(writable);
  const finished = await send(endpoint, target, {
    method: "POST",
    headers: { "x-goog-upload-offset": "0", "x-goog-upload-command": "upload, finalize" },
    body: readable,
  });
  await piping;
  const { file } = await json(finished, uploadedFile);
  return waitUntilActive(endpoint, file);
}

async function waitUntilActive(endpoint: Endpoint, first: z.infer<typeof fileInfo>): Promise<UploadedFile> {
  let file = first;
  for (let attempt = 0; file.state === "PROCESSING" && attempt < activePolls.attempts; attempt++) {
    await new Promise((resolve) => setTimeout(resolve, activePolls.intervalMs));
    file = await json(await send(endpoint, url(endpoint, `v1beta/${file.name}`), { method: "GET" }), fileInfo);
  }
  if (file.state === "PROCESSING") throw new EndpointError("offline", `The model endpoint is still processing ${file.name}`);
  if (file.state === "FAILED") throw new EndpointError("refused", `The model endpoint could not read ${file.name}`);
  return { name: file.name, uri: file.uri, mimeType: file.mimeType };
}

// Files are deleted as soon as the call is done; one the endpoint already dropped is gone anyway.
export async function deleteFile(endpoint: Endpoint, name: string): Promise<void> {
  try {
    await send(endpoint, url(endpoint, `v1beta/${name}`), { method: "DELETE" });
  } catch (error) {
    // The Files API drops every file after 48 hours on its own; the Worker's log shows the miss.
    console.warn(`Could not delete ${name} from the model endpoint: ${String(error)}`);
  }
}
