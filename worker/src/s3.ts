import { AwsClient } from "aws4fetch";
import { z } from "zod";

// The multipart calls the Worker makes to R2's S3 API (the R2 binding cannot presign a part or
// list an upload's parts). Each part's MD5 is signed into its target as Content-MD5, which R2
// checks on upload; R2 lists a part's MD5 as its ETag, so completion compares them without the
// Worker reading the media itself. R2's UploadPart takes no x-amz-checksum-* header.

const accountIdPattern = /^[0-9a-f]{32}$/;

const config = z.object({
  R2_ACCOUNT_ID: z.string().regex(accountIdPattern),
  R2_ACCESS_KEY_ID: z.string().min(1),
  R2_SECRET_ACCESS_KEY: z.string().min(1),
  R2_BUCKET: z.string().min(1),
});

// Base64 of a 16-byte MD5, as HTTP writes Content-MD5.
const md5Base64Pattern = /^[A-Za-z0-9+/]{22}==$/;

export const md5Base64 = z.string().regex(md5Base64Pattern);

const md5HexPattern = /^[0-9a-f]{32}$/;

const hexPair = /../g;

const hexRadix = 16;

// The part's MD5 in Content-MD5 form, from the ETag R2 lists for it, or undefined when the ETag is
// not an MD5.
export function md5OfEtag(etag: string): string | undefined {
  if (!md5HexPattern.test(etag)) return undefined;
  const bytes = etag.match(hexPair)?.map((pair) => Number.parseInt(pair, hexRadix)) ?? [];
  return btoa(String.fromCharCode(...bytes));
}

export const partTargetSeconds = 3600;

// The status given to an error S3 reports inside a 200 answer.
const lateFailureStatus = 500;

const xmlText = z.string();

const listedPart = z.object({
  number: z.coerce.number().int().positive(),
  etag: z.string().min(1),
  size: z.coerce.number().int().nonnegative(),
});

export type ListedPart = z.infer<typeof listedPart>;

export type CompletedPart = { number: number; etag: string };

// A part's number and the MD5 its bytes must have.
export type PartChecksum = { number: number; md5: string };

// One multipart upload of one object in R2.
export type UploadRef = { key: string; uploadId: string };

export type PartTarget = { number: number; url: string; method: "PUT"; headers: Record<string, string> };

// What went wrong at R2, in the S3 error code R2 answered with.
export class S3Error extends Error {
  constructor(
    readonly status: number,
    readonly code: string,
  ) {
    super(`R2 answered ${status} ${code}`);
  }
}

const xmlEntities: Record<string, string> = { "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": '"', "&apos;": "'" };

const xmlEntityPattern = /&(amp|lt|gt|quot|apos);/g;

function unescapeXml(value: string): string {
  return value.replace(xmlEntityPattern, (entity) => xmlEntities[entity] ?? entity);
}

function escapeXml(value: string): string {
  return value.replaceAll("&", "&amp;").replaceAll("<", "&lt;").replaceAll(">", "&gt;").replaceAll('"', "&quot;");
}

// S3's answers are flat XML documents with no attributes on the elements read here; only the named
// elements are read, and each is validated.
function elements(xml: string, name: string): string[] {
  const open = `<${name}>`;
  const close = `</${name}>`;
  const found: string[] = [];
  let from = xml.indexOf(open);
  while (from !== -1) {
    const start = from + open.length;
    const end = xml.indexOf(close, start);
    if (end === -1) break;
    found.push(xml.slice(start, end));
    from = xml.indexOf(open, end + close.length);
  }
  return found;
}

function element(xml: string, name: string): string | undefined {
  const [first] = elements(xml, name);
  return first === undefined ? undefined : unescapeXml(first);
}

const stripQuotes = /^"|"$/g;

export type S3Config = z.infer<typeof config>;

// The S3 settings, or undefined when any is missing: uploads are then refused, nothing else is.
export function s3Config(env: Cloudflare.Env): S3Config | undefined {
  const parsed = config.safeParse(env);
  return parsed.success ? parsed.data : undefined;
}

export class MultipartStore {
  private readonly client: AwsClient;
  private readonly base: string;

  constructor(settings: S3Config) {
    this.client = new AwsClient({
      accessKeyId: settings.R2_ACCESS_KEY_ID,
      secretAccessKey: settings.R2_SECRET_ACCESS_KEY,
      service: "s3",
      region: "auto",
      retries: 0,
    });
    this.base = `https://${settings.R2_ACCOUNT_ID}.r2.cloudflarestorage.com/${settings.R2_BUCKET}/`;
  }

  private url(key: string, query: Record<string, string>): URL {
    const url = new URL(key, this.base);
    for (const [name, value] of Object.entries(query)) url.searchParams.set(name, value);
    return url;
  }

  private async call(url: URL, init: RequestInit): Promise<string> {
    const response = await fetch(await this.client.sign(url, init));
    const body = await response.text();
    if (!response.ok) throw new S3Error(response.status, element(body, "Code") ?? "Unknown");
    return body;
  }

  async create(key: string, contentType: string): Promise<string> {
    const body = await this.call(this.url(key, { uploads: "" }), {
      method: "POST",
      headers: { "content-type": contentType },
    });
    return xmlText.min(1).parse(element(body, "UploadId"));
  }

  // A URL the client PUTs one part's bytes to, straight into R2. Content-MD5 is signed, so R2
  // refuses any other bytes for it.
  async partTarget({ key, uploadId }: UploadRef, { number, md5 }: PartChecksum): Promise<PartTarget> {
    const headers = { "content-md5": md5 };
    const url = this.url(key, { partNumber: String(number), uploadId, "X-Amz-Expires": String(partTargetSeconds) });
    const signed = await this.client.sign(url, { method: "PUT", headers, aws: { signQuery: true } });
    return { number, url: signed.url, method: "PUT", headers };
  }

  async listParts({ key, uploadId }: UploadRef): Promise<ListedPart[]> {
    const parts: ListedPart[] = [];
    let marker = "0";
    for (;;) {
      const body = await this.call(this.url(key, { uploadId, "part-number-marker": marker }), { method: "GET" });
      for (const part of elements(body, "Part")) {
        parts.push(
          listedPart.parse({
            number: element(part, "PartNumber"),
            etag: element(part, "ETag")?.replace(stripQuotes, ""),
            size: element(part, "Size"),
          }),
        );
      }
      const next = element(body, "NextPartNumberMarker");
      if (element(body, "IsTruncated") !== "true" || next === undefined) return parts;
      marker = next;
    }
  }

  async complete({ key, uploadId }: UploadRef, parts: CompletedPart[]): Promise<void> {
    const xml = parts
      .map((p) => `<Part><PartNumber>${p.number}</PartNumber><ETag>"${escapeXml(p.etag)}"</ETag></Part>`)
      .join("");
    // S3 can answer 200 with an error in the body when completion fails late.
    const body = await this.call(this.url(key, { uploadId }), {
      method: "POST",
      headers: { "content-type": "application/xml" },
      body: `<CompleteMultipartUpload>${xml}</CompleteMultipartUpload>`,
    });
    const code = element(body, "Code");
    if (code !== undefined) throw new S3Error(lateFailureStatus, code);
  }

  // Ends the upload and drops its parts; one R2 already ended counts as aborted.
  async abort({ key, uploadId }: UploadRef): Promise<void> {
    try {
      await this.call(this.url(key, { uploadId }), { method: "DELETE" });
    } catch (error) {
      if (!(error instanceof S3Error) || error.code !== "NoSuchUpload") throw error;
    }
  }
}
