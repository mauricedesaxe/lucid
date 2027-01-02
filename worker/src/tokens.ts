import { z } from "zod";

export const TokenBytes = { secret: 32, record: 16 } as const;

// Unpadded base64url of TokenBytes.secret (43 characters) and TokenBytes.record (22 characters).
const secretTokenPattern = /^[A-Za-z0-9_-]{43}$/;

const recordIdPattern = /^[A-Za-z0-9_-]{22}$/;

const base64Padding = /=+$/;

const hexRadix = 16;

const hexDigitsPerByte = 2;

export const secretToken = z.string().regex(secretTokenPattern);

export const recordId = z.string().regex(recordIdPattern);

// Random bytes from the runtime's CSPRNG, as unpadded base64url.
export function randomToken(byteLength: number): string {
  const bytes = crypto.getRandomValues(new Uint8Array(byteLength));
  return btoa(String.fromCharCode(...bytes))
    .replaceAll("+", "-")
    .replaceAll("/", "_")
    .replace(base64Padding, "");
}

export async function sha256Hex(value: string): Promise<string> {
  const digest = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(value));
  return [...new Uint8Array(digest)].map((b) => b.toString(hexRadix).padStart(hexDigitsPerByte, "0")).join("");
}

const bearerPattern = /^Bearer \S+$/;

export const bearer = z.string().regex(bearerPattern).transform((value) => value.slice("Bearer ".length)).pipe(secretToken);
