import { z } from "zod";
import type { Usage } from "./gemini";

// The daily spend cap. Before each call its most possible cost is reserved against the UTC day's
// cap in one conditional write, so calls running at once can never pass it together; after the
// call the reservation is settled to what the endpoint reported it used. D1 names the UTC day
// (date('now')), so every statement counts against the same clock.

const spendRow = z.object({ day: z.string(), micros: z.number().int() });

const dayRow = z.object({ day: z.string() });

export const defaultDailyCapMicros = 1_000_000;

export const microsPerUsd = 1_000_000;

export type Prices = { inputUsdPerMTok: number; outputUsdPerMTok: number };

export type Reservation = { day: string; micros: number };

export type Spend = { day: string; micros: number };

type ReserveOptions = { micros: number; capMicros: number };

type SettleOptions = { reservation: Reservation; actualMicros: number };

// USD per million tokens is millionths of a USD per token.
export function costMicros(prices: Prices, { inputTokens, outputTokens }: Usage): number {
  return Math.ceil(inputTokens * prices.inputUsdPerMTok + outputTokens * prices.outputUsdPerMTok);
}

// Reserves the amount, or answers undefined when it would take the day past the cap.
export async function reserve(db: D1Database, { micros, capMicros }: ReserveOptions): Promise<Reservation | undefined> {
  const row = await db
    .prepare(
      `INSERT INTO processing_spend (day, micros) SELECT date('now'), ?1 WHERE ?1 <= ?2
       ON CONFLICT (day) DO UPDATE SET micros = micros + excluded.micros WHERE micros + excluded.micros <= ?2
       RETURNING day`,
    )
    .bind(micros, capMicros)
    .first();
  return row === null ? undefined : { day: dayRow.parse(row).day, micros };
}

// Replaces the reservation with what the call cost: nothing when the endpoint refused it.
export async function settle(db: D1Database, { reservation, actualMicros }: SettleOptions): Promise<void> {
  await db
    .prepare("UPDATE processing_spend SET micros = MAX(0, micros - ?2 + ?3) WHERE day = ?1")
    .bind(reservation.day, reservation.micros, actualMicros)
    .run();
}

// Records a call's cost without checking the cap, as for the owner's own setup check.
export async function record(db: D1Database, micros: number): Promise<void> {
  await db
    .prepare("INSERT INTO processing_spend (day, micros) VALUES (date('now'), ?1) ON CONFLICT (day) DO UPDATE SET micros = micros + excluded.micros")
    .bind(micros)
    .run();
}

export async function spentToday(db: D1Database): Promise<Spend> {
  const row = await db
    .prepare("SELECT date('now') AS day, COALESCE((SELECT micros FROM processing_spend WHERE day = date('now')), 0) AS micros")
    .first();
  return spendRow.parse(row);
}
