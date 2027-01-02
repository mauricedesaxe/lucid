# Processing (Route A)

Route A turns each completed revision into a time-coded transcript, descriptions of its keyframes, a summary and highlights, using the owner's own model endpoint ([spec](spec.md), section 4.2). A Cloudflare Workflow runs each revision's job, so it survives restarts and retries each call on its own. The owner API routes below need the owner token, like those in [share links and uploads](share-links.md).

## What the model gets

Only three inputs go to the model, each in its own call:

| Call | Sends | Stores |
| --- | --- | --- |
| `transcript` | `audio.m4a` | segments with start and end in seconds and their words |
| `images` | `keyframes.webp` and the public text of `annotations.json` (each mark's kind, times and text; masks send nothing) | a description of each keyframe, with its time when the revision names the sheet's layout |
| `summary` | the stored transcript, image descriptions and mark text | a summary and at most 8 time-coded highlights |

The rendition, the original, object keys, links and a mark's private `note` never leave the Worker. Media goes to the endpoint's file store, is used once and is deleted after the call. Every answer is read as JSON and validated; an answer that does not fit, or whose times run backwards, stops the job as failed rather than storing it.

Only the Gemini API's shape (`generateContent`, `countTokens` and its Files API) is built. The endpoint can be any `https` address that speaks it.

## Setting up the model

`POST /api/processing/setup` with `{"endpoint"?, "model", "apiKey", "prices": {"inputUsdPerMTok", "outputUsdPerMTok"}, "dailyCapUsd"?}`. The endpoint defaults to `https://generativelanguage.googleapis.com` and the cap to $1.00 a day.

Setup makes two real calls first (decision 11): the model must transcribe a short recording (`worker/media/setup-check.m4a`, NASA's public-domain "The Eagle has landed") and read a picture (`worker/media/setup-check.png`). A model that cannot do both answers 422 with each check and its answer, and the earlier model is kept. When the endpoint refuses both calls the same way, as for a wrong key or an unknown model, setup answers 422 with the endpoint's own message and no checks. An endpoint that is unreachable or overloaded answers 502. The checks' cost counts toward today's spend.

The key is sealed with AES-GCM under the Worker secret `PROCESSING_SEAL_KEY` (32 random bytes, base64) before D1 stores it, and no route shows it. Without that secret, setup answers 503. A new seal key makes the stored key unreadable, so jobs read as `unconfigured` until setup runs again.

`GET /api/processing` shows the endpoint, model, prices, cap and today's spend. `POST /api/processing/cap` with `{"dailyCapUsd"}` changes the cap.

## The daily spend cap

Spend is counted in millionths of a dollar for each UTC day, from the prices given at setup. Before each call, the Worker counts the call's input tokens and reserves the most it could cost (those tokens plus its output limit), in one statement that refuses to pass the cap. After the call, the reservation becomes the real cost. A call that would pass the cap is never made: the job stops as `over_cap`, and its reason names the call's most, today's spend and the cap.

## States

`GET /api/captures/<id>/revisions/<number>/processing` answers the job's `state`, `reason` and the results kept so far. `GET /api/captures/<id>` shows each revision's state too, and completing a revision answers its first state.

| State | Means | What to do |
| --- | --- | --- |
| `queued`, `running` | The Workflow is on it. | Wait. |
| `done` | All three results are kept. | |
| `offline` | The endpoint could not be reached or was overloaded after the retries (3, starting 30 s apart). | Start it again later. |
| `failed` | The endpoint refused a call, or an answer did not validate. | Read the reason; fix the model or key. |
| `over_cap` | The next call would pass today's cap. | Raise the cap or wait for tomorrow, then start it again. |
| `unconfigured` | No model was set up when the revision completed. | Set one up, then start it again. |
| `superseded` | A newer revision of the capture completed. | Nothing, unless that newer revision is deleted: then start it again. |
| `deleted` | The revision was deleted. | |

`POST /api/captures/<id>/revisions/<number>/process` with `{}` starts an `offline`, `failed`, `over_cap` or `unconfigured` job again, as a new run that keeps the results already stored, and a `superseded` one once no newer completed revision of the capture remains. Other states answer 409.

Each run has its own id. A result is stored only while its run is the job's current one and is running, and only the first for each revision and operation; a late answer from an older run, a superseded revision or a deleted one is dropped. `worker/test/processing.bounded.test.ts` checks this over every ordering of completions, runs, stops, retries, deletes and late answers up to its bound.

## Deleting a revision

`POST /api/captures/<id>/revisions/<number>/delete` with `{}` deletes a completed revision guests are not shown: its R2 objects, its rows and its processing results. The revision guests see answers 409.

## Keyframe times

`POST /api/captures/<id>/revisions/<number>/complete` takes an optional `{"keyframes": {"columns", "tileWidth", "tileHeight", "times"}}`: the sheet's grid (at most 10 columns and 100 tiles) and each tile's time in seconds. With it, each description carries its keyframe's time; without it, descriptions are in order with no times.

## Environments

Each Worker has its own Workflow: `lucid-processing` for production and `lucid-preview-processing` for previews. `wrangler deploy` registers a Workflow and its instances run the deployed version of the Worker. A preview made by `wrangler versions upload` therefore runs processing with the code last deployed to `lucid-preview`, not with the pull request's own code. Each Worker needs its own `PROCESSING_SEAL_KEY` secret.
