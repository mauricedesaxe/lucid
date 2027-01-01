import { z } from "zod";
import demoVideo from "../media/demo.mp4";

export type Share = {
  title: string;
  description: string;
  video: ArrayBuffer;
};

const shareIdPattern = /^[a-z0-9][a-z0-9-]{0,63}$/;

export const shareId = z.string().regex(shareIdPattern);

// Stage 1 has one bundled share. Stage 3 replaces this with grants in D1 and
// media in R2.
const shares: ReadonlyMap<string, Share> = new Map([
  [
    "demo",
    {
      title: "Lucid sample recording",
      description: "A short screen recording of the Lucid spec, played from a fast-start MP4.",
      video: demoVideo,
    },
  ],
]);

export function findShare(id: string): Share | undefined {
  const parsed = shareId.safeParse(id);
  return parsed.success ? shares.get(parsed.data) : undefined;
}
