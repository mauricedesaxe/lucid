import { z } from "zod";
import type { Endpoint } from "./gemini";
import { base64 } from "./base64";
import { type Prices, microsPerUsd } from "./spend";

// The owner's processing model: its endpoint, API key, prices and daily cap, kept in one D1 row.
// The API key is sealed with AES-GCM under the PROCESSING_SEAL_KEY Worker secret, so a copy of the
// database alone does not give it away, and it is never shown again once set.

export const defaultEndpoint = "https://generativelanguage.googleapis.com";

// A model id as the Gemini API names one; it becomes part of the call's path.
const modelPattern = /^[A-Za-z0-9][A-Za-z0-9._-]{0,99}$/;

export const modelId = z.string().regex(modelPattern);

const sealKeyBytes = 32;

const ivBytes = 12;

const sealedPattern = /^v1\.([A-Za-z0-9+/=]+)\.([A-Za-z0-9+/=]+)$/;

// Bound to its use, so a sealed value cannot be passed off as anything else.
const additionalData = new TextEncoder().encode("lucid.processing.apiKey");

const sealKey = z
  .string()
  .base64()
  .transform((value) => Uint8Array.from(atob(value), (c) => c.charCodeAt(0)))
  .refine((bytes) => bytes.byteLength === sealKeyBytes, { message: `PROCESSING_SEAL_KEY must be ${sealKeyBytes} bytes` });

const settingsRow = z.object({
  endpoint: z.string(),
  model: z.string(),
  sealed_key: z.string().regex(sealedPattern),
  input_usd_per_mtok: z.number().nonnegative(),
  output_usd_per_mtok: z.number().nonnegative(),
  daily_cap_micros: z.number().int().nonnegative(),
  checked_at: z.string(),
});

export type Settings = { endpoint: Endpoint; prices: Prices; capMicros: number; checkedAt: string };

export type StoredSettings = Omit<Settings, "endpoint"> & { endpoint: Omit<Endpoint, "apiKey"> };

type Sealed = { iv: Uint8Array; data: Uint8Array };

// The IV and ciphertext of a stored "v1.<iv>.<ciphertext>" value.
function sealedParts(value: string): Sealed | undefined {
  const match = sealedPattern.exec(value);
  if (match === null) return undefined;
  const [iv, data] = match.slice(1).map((part) => Uint8Array.from(atob(part), (c) => c.charCodeAt(0)));
  return iv === undefined || data === undefined ? undefined : { iv, data };
}

async function cryptoKey(env: Cloudflare.Env): Promise<CryptoKey | undefined> {
  const parsed = sealKey.safeParse(env.PROCESSING_SEAL_KEY);
  if (!parsed.success) return undefined;
  return crypto.subtle.importKey("raw", parsed.data, "AES-GCM", false, ["encrypt", "decrypt"]);
}

export async function canSeal(env: Cloudflare.Env): Promise<boolean> {
  return (await cryptoKey(env)) !== undefined;
}

async function seal(key: CryptoKey, secret: string): Promise<string> {
  const iv = crypto.getRandomValues(new Uint8Array(ivBytes));
  const sealed = await crypto.subtle.encrypt({ name: "AES-GCM", iv, additionalData }, key, new TextEncoder().encode(secret));
  return `v1.${base64(iv)}.${base64(sealed)}`;
}

async function unseal(key: CryptoKey, value: string): Promise<string | undefined> {
  const sealed = sealedParts(value);
  if (sealed === undefined) return undefined;
  try {
    const opened = await crypto.subtle.decrypt({ name: "AES-GCM", iv: sealed.iv, additionalData }, key, sealed.data);
    return new TextDecoder().decode(opened);
  } catch {
    // A seal key other than the one that sealed it: the owner sets the model up again.
    return undefined;
  }
}

async function readRow(env: Cloudflare.Env) {
  const row = await env.DB.prepare("SELECT * FROM processing_settings WHERE id = 1").first();
  return row === null ? undefined : settingsRow.parse(row);
}

function fromRow(row: z.infer<typeof settingsRow>): StoredSettings {
  return {
    endpoint: { base: row.endpoint, model: row.model },
    prices: { inputUsdPerMTok: row.input_usd_per_mtok, outputUsdPerMTok: row.output_usd_per_mtok },
    capMicros: row.daily_cap_micros,
    checkedAt: row.checked_at,
  };
}

// The settings without the key, for showing.
export async function storedSettings(env: Cloudflare.Env): Promise<StoredSettings | undefined> {
  const row = await readRow(env);
  return row === undefined ? undefined : fromRow(row);
}

// The settings with the key opened, or undefined when none are set up or the seal key changed.
export async function loadSettings(env: Cloudflare.Env): Promise<Settings | undefined> {
  const row = await readRow(env);
  const key = await cryptoKey(env);
  if (row === undefined || key === undefined) return undefined;
  const apiKey = await unseal(key, row.sealed_key);
  if (apiKey === undefined) return undefined;
  const stored = fromRow(row);
  return { ...stored, endpoint: { ...stored.endpoint, apiKey } };
}

// Replaces the settings with ones whose model just passed the setup check.
export async function saveSettings(env: Cloudflare.Env, settings: Settings): Promise<void> {
  const key = await cryptoKey(env);
  if (key === undefined) throw new Error("PROCESSING_SEAL_KEY is not set");
  const { endpoint, prices, capMicros, checkedAt } = settings;
  await env.DB.prepare(
    `INSERT INTO processing_settings (id, endpoint, model, sealed_key, input_usd_per_mtok, output_usd_per_mtok, daily_cap_micros, checked_at)
     VALUES (1, ?1, ?2, ?3, ?4, ?5, ?6, ?7)
     ON CONFLICT (id) DO UPDATE SET endpoint = excluded.endpoint, model = excluded.model, sealed_key = excluded.sealed_key,
       input_usd_per_mtok = excluded.input_usd_per_mtok, output_usd_per_mtok = excluded.output_usd_per_mtok,
       daily_cap_micros = excluded.daily_cap_micros, checked_at = excluded.checked_at`,
  )
    .bind(endpoint.base, endpoint.model, await seal(key, endpoint.apiKey), prices.inputUsdPerMTok, prices.outputUsdPerMTok, capMicros, checkedAt)
    .run();
}

export async function setCap(env: Cloudflare.Env, capMicros: number): Promise<boolean> {
  const result = await env.DB.prepare("UPDATE processing_settings SET daily_cap_micros = ?1 WHERE id = 1").bind(capMicros).run();
  return result.meta.changes > 0;
}

export function usd(micros: number): number {
  return micros / microsPerUsd;
}
