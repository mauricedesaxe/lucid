import { z } from "zod";
import speech from "../../media/setup-check.m4a";
import picture from "../../media/setup-check.png";
import { base64 } from "./base64";
import { type Endpoint, EndpointError, type Part, type Usage, generate } from "./gemini";

// Decision 11: a processing model must both transcribe speech and describe pictures, so setup
// makes one real call of each kind and refuses the model unless both answers show it heard and saw
// the test media. The sound is NASA's Apollo 11 landing call (1969, public domain): "Houston,
// Tranquility Base here. The Eagle has landed." The picture is an orange circle beside the words
// "ORCHID 58", drawn for this check.

export type Capability = "speech" | "image";

export type CapabilityCheck = { capability: Capability; passed: boolean; answer: string };

export type SetupCheck = { checks: CapabilityCheck[]; usage: Usage[] };

const tests: Record<Capability, { media: Part; ask: string; words: string[] }> = {
  speech: {
    media: { inline_data: { mime_type: "audio/mp4", data: base64(speech) } },
    ask: "Write down exactly the words spoken in the attached audio.",
    words: ["eagle", "landed"],
  },
  image: {
    media: { inline_data: { mime_type: "image/png", data: base64(picture) } },
    ask: "Describe the attached picture and copy any text written on it.",
    words: ["orchid", "58"],
  },
};

const answerSchema = { type: "object", properties: { answer: { type: "string" } }, required: ["answer"] };

const answer = z.object({ answer: z.string() });

const maxOutputTokens = 1024;

// Enough of an answer to show why a check failed.
const shownAnswerChars = 500;

// refused holds the endpoint's refusal, when it refused the call outright.
type CheckOutcome = { check: CapabilityCheck; usage?: Usage; refused?: string };

const nonWord = /[^a-z0-9]+/g;

function heardAll(text: string, words: string[]): boolean {
  const said = new Set(text.toLowerCase().split(nonWord));
  return words.every((word) => said.has(word));
}

export function subscriptionSamples() {
  return { audio: base64(speech), picture: base64(picture) };
}

export function passesSetup(speechAnswer: string, imageAnswer: string): boolean {
  return heardAll(speechAnswer, tests.speech.words) && heardAll(imageAnswer, tests.image.words);
}

async function checkOne(endpoint: Endpoint, capability: Capability): Promise<CheckOutcome> {
  const test = tests[capability];
  try {
    const result = await generate(endpoint, { parts: [test.media, { text: test.ask }], schema: answerSchema, maxOutputTokens });
    let said = "";
    try {
      said = answer.parse(JSON.parse(result.text)).answer;
    } catch {
      said = result.text;
    }
    return { check: { capability, passed: heardAll(said, test.words), answer: said.slice(0, shownAnswerChars) }, usage: result.usage };
  } catch (error) {
    // A model that cannot take the media is refused by its endpoint; that is a failed check.
    if (error instanceof EndpointError && error.kind === "refused") return { check: { capability, passed: false, answer: error.message }, refused: error.message };
    throw error;
  }
}

// Both test calls; an endpoint that cannot be reached throws EndpointError "offline". When the
// endpoint refuses both calls the same way, as for a wrong key or an unknown model, that says
// nothing about what the model can do, so the refusal is thrown as it is.
export async function checkModel(endpoint: Endpoint): Promise<SetupCheck> {
  const results = await Promise.all((["speech", "image"] as const).map((capability) => checkOne(endpoint, capability)));
  const [first, ...rest] = results.map((r) => r.refused);
  if (first !== undefined && rest.every((refused) => refused === first)) throw new EndpointError("refused", first);
  return { checks: results.map((r) => r.check), usage: results.flatMap((r) => (r.usage === undefined ? [] : [r.usage])) };
}
