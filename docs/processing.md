# Processing

Use Route A by default, or [Route B on an authorized Mac](#route-b-process-on-a-subscription) for an individual upload.

## Route A: model endpoint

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
| `pending_mcp` | Route B awaits an authorized host, including after a lease expires. | Connect a Mac or pick up manually. |
| `leased_mcp` | One host holds the Route B job. | Wait for the result or lease expiry. |
| `done` | All three results are kept. No speech in a valid transcript is not a tool failure. | |
| `offline` | The endpoint could not be reached after retries, or the subscription tool was offline. | Restore access, then restart the job. |
| `silent` | The subscription command returned no answer. | Check the tool, then restart the job. |
| `unsupported` | The tool or the processing inputs are unsupported. | Check the Mac setup and uploaded files before restarting. |
| `failed` | A command or call failed, or an answer did not validate. | Read the reason and fix the tool, model or key. |
| `over_cap` | The next call would pass today's cap. | Raise the cap or wait for tomorrow, then start it again. |
| `unconfigured` | No model was set up when the revision completed. | Set one up, then start it again. |
| `superseded` | A newer revision of the capture completed. | Nothing, unless that newer revision is deleted: then start it again. |
| `deleted` | The revision was deleted. | |

`POST /api/captures/<id>/revisions/<number>/process` with `{}` restarts `offline`, `failed`, `silent`, `unsupported`, `over_cap` or `unconfigured` jobs, and `superseded` ones once no newer completed revision remains. Route A starts a new Workflow that keeps any results already stored. Route B returns to `pending_mcp` with a new run ID and no Workflow. Other states answer 409.

Only the first result for each revision and operation is stored. Route A requires the current run in `running`; Route B requires the current authorized host and an unexpired lease in `leased_mcp`. Both reject late results after a retry, supersession or deletion. `worker/test/processing.bounded.test.ts` checks Route A run and result orderings. `worker/test/mcp.test.ts` checks Route B against D1 across both hosts' claim attempts, submission and each of expiry, revocation, supersession and deletion.

## Deleting a revision

`POST /api/captures/<id>/revisions/<number>/delete` with `{}` deletes a completed revision guests are not shown: its R2 objects, its rows and its processing results. The revision guests see answers 409.

## Keyframe times

`POST /api/captures/<id>/revisions/<number>/complete` takes an optional `{"keyframes": {"columns", "tileWidth", "tileHeight", "times"}}`: the sheet's grid (at most 10 columns and 100 tiles) and each tile's time in seconds. With it, each description carries its keyframe's time; without it, descriptions are in order with no times.

## Environments

Each Worker has its own Workflow: `lucid-processing` for production and `lucid-preview-processing` for previews. `wrangler deploy` registers a Workflow and its instances run the deployed version of the Worker. A preview made by `wrangler versions upload` therefore runs processing with the code last deployed to `lucid-preview`, not with the pull request's own code. Each Worker needs its own `PROCESSING_SEAL_KEY` secret.

## Route B: process on a subscription

Route A remains the default. To use the subscription for one revision, include `"route": "b"` alongside the optional `keyframes` in the revision [completion request](share-links.md#uploading-a-revision). Upload the redacted audio and keyframe sheet as well as the rendition. Completing the revision queues `pending_mcp` instead of starting a Workflow. This does not change guest playback or configure an API key.

1. On a trusted Mac, install and sign in to Codex (`codex`, `gpt-6.3-astra`) or Antigravity (`agy`, `gemini-4-carbon-medium`). Lucid looks in `~/.local/bin`, `/opt/homebrew/bin` and `/usr/local/bin`. These are local commands using remote subscriptions, not local models. Use only a trusted account and CLI configuration. The provider may retain the supplied media or conversation.
2. As owner, `POST /api/processing/hosts` with `{}` for **one Mac**. Keep the returned `id` for revocation. The owner can recover IDs and creation times with `GET /api/processing/hosts`; this never returns tokens or hashes. Give only the one-time `token` to that Mac using a secure channel. It authorizes pickup of any pending subscription job on this Worker, not owner operations, Route A jobs or guest links. Treat it as a secret: possession authorizes a host. Do not put either token in a prompt, shell argument or log.
3. In Lucid Settings → Subscription Settings enter the Worker's HTTPS origin and the host token. Connect with automatic pickup to check the queue now and every 30 seconds while Lucid runs, even with Settings closed. For manual processing only, turn automatic pickup off before connecting. **Pick Up Next Job** checks once. Only one job runs at a time on this Mac. After authorization, Lucid saves the host token, Worker address and pickup mode together in the Mac's login Keychain. After launch Lucid reads the saved grant and checks it with that Worker before resuming the selected mode. Manual pickup stays manual. Lucid removes a revoked token. Because [each update has a new code identity](unsigned-builds-and-screen-recording.md), macOS asks for Keychain access once per update if you choose **Always Allow** for the trusted Lucid build. **Allow** grants access just once. If you decline, pickup stays off. Choose **Retry Connection** and allow this version of Lucid to access the Keychain. Saving a new host token also requires that permission. If the login Keychain is locked, unlock it before retrying.
4. On first use per connection Lucid checks the tool with the same speech and picture samples as Route A, before sending it any capture. Codex receives the PNG directly and the public context on standard input. For audio, Lucid grants only its own `listen` tool for that invocation. It takes no arguments and returns the fixed M4A from that job as an MCP audio block. No JavaScript, file picker, user-configured servers, hooks, plugins or persistent trust changes are needed. Gemini uses `read_file`. If Codex is unavailable or cannot pass setup, Lucid tries Gemini, which must pass on its own. A malformed capture answer is a failure, not permission to send that recording to another provider. Lucid supplies a private temporary directory with only that job's inputs and removes it when the command ends. The Mac accepts up to 64 MiB per media input. Neither the host credential nor the lease goes into the command.
5. **Disconnect** stops pickup on this Mac and removes its Keychain entry. If removal fails, pickup stays off. Choose **Retry Removal** and allow this version of Lucid to remove the token. If you enter a replacement token, macOS also asks for access to the same Keychain item. Replacing the token does not revoke the old grant. To invalidate a token everywhere, `POST /api/processing/hosts/<id>/revoke` as owner with `{}`. This immediately frees its outstanding leases and stops further reads or submissions. It cannot recall inputs already received by a host or provider.

### Manual MCP client

Use stateless Streamable HTTP at `POST /mcp` with the host token as a Bearer credential. Initialize, send `notifications/initialized`, then use `tools/list` for the exact JSON schemas and `tools/call` for the following operations. No Sampling or server-initiated calls are required. The host, not the model, manages the tokens. A tool error returns `isError: true`; successful data is in `structuredContent` and JSON text.

- `setup_samples` returns base64 M4A and PNG. `check_model` takes `model`, `speech` and `image` from the actual tool's answer. This capability test is not device attestation. Grant access only to trusted hosts.
- `list_pending` lists the first 50 available job IDs. `claim_job` takes `jobId` and a checked `model`. The winner receives `jobToken` and `expiresAt` (Unix seconds). Keep the token with its `jobId` for all remaining calls. A claim expires in 30 minutes; the next claim replaces it. The Mac requires time for the full six-minute command and a submission margin before starting a media run. Disconnecting without a result leaves that job available again at expiry.
- `read_input` takes `input: "context"` for the sheet layout and public mark lines, or `"audio"` or `"keyframes"` with a byte `offset` (default 0). Append each base64-decoded `data` chunk until reaching `size`, the total bytes; zero means absent. There is no rendition, original, object key or private note tool.
- `submit_results` takes the checked `model`, `transcript`, `images` and `summary` together. The same validators as Route A check the answers, including ordered times and tile numbers. Lucid assigns frame times from the uploaded sheet. An empty transcript with a valid visual summary can mean a silent recording; the job finishes `done`. Results have zero API spend. The owner sees `route: "b"` and the model on the processing response.
- `stop_job` reports `offline` (reconnect), `unsupported` (check the tool and input formats), `silent` (the tool did not answer) or `failed` (the command or answer failed). A stopped job needs the owner's `POST .../process` to retry; it stays on Route B. If setup failed before a claim the job remains pending. A temporary queue connection failure retries automatically. A tool failure pauses automatic pickup. Fix the problem, have the owner restart a stopped job, then pick up manually or reconnect to resume automatic pickup. If submission could not be confirmed, check the owner's processing response first.

The Worker stores hashes of both secrets. Every input and result needs the same live host, job and unexpired lease. Superseding or deleting a revision cuts off outstanding work. The three results are stored in one transaction, never as a partial transcript awaiting another service.
