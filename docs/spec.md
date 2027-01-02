# Lucid: high-level spec

This is the source of truth for what we are building. It records the product idea, the eleven decisions settled so far, the architecture and the roadmap. When code and this document disagree, change one of them on purpose, in a commit that says which.

Status: building. The Mac app (menu bar app, permission onboarding, region, window and display screenshots, screen recording, camera recording alone or beside the screen, live ink while recording, redacted MP4 export, and a studio with trims, cuts, speed-ups, crop, auto-zoom, a smoothed pointer, camera layouts and backgrounds, exporting up to 4K at 60 fps, saved to a local library) lives in `mac/`, and the `mac` job in `ci.yml` builds and tests it.

Name: Lucid. The product owner chose it; it is decided. Lucid is the product name throughout, and the repository is named lucid.

License: MIT + NO CLAUDE License (MITNC-1.0), the same as Minerva. See `LICENSE`.

## 1. The product owner's original prompt (verbatim)

> Here's a cool idea that I just ideated. You know how Loom works or how Screen Studio works? You probably already know Loom so I won't give you a link to Loom but I will give you one to Screen Studio (https://screen.studio/)
>
> I like Screen Studio a lot. It is so much higher quality than Loom in terms of how it shoots the videos and whatnot. I also use Xnapper (https://xnapper.com/)
>
> But I think there is room in the world for a tool that does what all three of them do together. The idea is that you get the Xnapper and Screen Studio experience for taking a quick screenshot or shooting a video on your screen. But you should be able to also upload that in a Loom-like fashion in a place where then you can share it with anybody. But I want it all to be open source. The client that does that, that lives on your MacBook and does what Screen Studio and Xnapper do, should be open source.
>
> But also the backend that does what the Loom video sharing part should also be open source.
>
> I'm thinking for the client side of things we can use Swift and for the backend we can lean on TypeScript and Cloudflare offerings.
>
> Cloudflare is really good for things that can scale down to zero. It's really good for open source and self-hosted solutions.
>
> We would use the same license like for Minerva.
>
> The sort of jobs to be done by our software are, again, as I said, a bit of a mixed thing. But the core of it is that you should be able to take beautiful screenshots and beautiful videos of whatever it is that you're doing, or maybe also talking head videos from your computer. The screen sharing part can be optional depending on your need.
>
> But then what I really, really want is that these videos and photos that you shoot obviously get stored on your backend so you own the data and also you have backups outside of your machine
>
> But I think the killer jobs to be done or features are going to be the following things...
>
> One of them is going to be searchability. If you look at Minerva I lean hard on searchability by using Turbo Puffer. I think we can make that a default. Maybe we can make it optional but we can bake it into the backend, potentially with an LLM provider of the user's choice. The idea is that whenever you upload a video or you upload an image into your own backend, it automatically will get fully verbatim transcribed. It will also automatically generate an AI-generated description or summary or highlight of the video and/or image. And then these transcripts and descriptions and summaries and whatnot, or highlights, whatever you want to call them, they automatically get indexed in Turbo Puffer similar to how we do with data in Minerva. The idea here is that now your videos, screenshots, and data are very, very searchable, which is amazingly useful.
>
> The other next thing that we should do is obviously make this agentic first. We should absolutely have an MCP and things like that that make it very very easy for individual users or companies to have their agents interact and search through these things.
>
> For the processing of the pictures and videos, the transcriptions, the summaries, all of that, we can offer the user the ability to do it through API calls. They have to provide an API and an endpoint. This way they can use local DeepSeek if they want to or they can use whatever other model provider, whether that's OpenAI, Grok, or whatever they want. But we should also provide them with the ability to do these things with their AI subscriptions through the MCP. This way the processing would happen on their own computer but the storage happens in the backend.
>
> The other killer feature is going to be annotation. I like for example Plannotator (https://plannotator.ai/) a lot But Planottator is specifically for documents. The problem it solves is that sometimes you want to be able to collaborate with your agent and show it something.
>
> This is, I think, where our tool can come in handy because you can take a screenshot and then you should have the proper tooling to easily annotate things on that screenshot. Or you can take a video and while you're taking the video you should be able to annotate things on your screen effectively.
>
> I want us to deeply deeply think through this. It's a very interesting topic. It can be a very interesting product.
>
> Please have Astra 6.3 and Neon do a council about this based on my verbatim prompt here and come back with product questions that are not yet clear, a rough system architecture and a rough roadmap for building all of this

## 2. What we are building

Lucid is:

- A Swift Mac client that does what Screen Studio and Xnapper do: beautiful screenshots and videos of the screen, talking-head videos, and annotation both while recording and on screenshots.
- A TypeScript backend on Cloudflare that does what Loom's sharing does, owned by the user, with backups off the Mac.
- Automatic verbatim transcripts, AI descriptions, summaries and highlights for every video and image, searchable through the user's existing Minerva library.
- An MCP so agents can search and use captures.
- Everything source-available under MITNC-1.0 (see decision 7).

The differentiator to prove: Cap, Loom and Plannotator Inbox already offer MCP or marked frames, so we do not claim those are absent. The test is polished capture plus durable, searchable marks in the owner's existing library. Worked example: at 00:17 someone circles "Export CSV" and says "It's still grey." Days later an agent searches "failed download", with no file name, link or old chat. It gets the permitted frame, crop, mark, exact quote and timestamp, then compares a deliberately linked after-shot, and a reviewer confirms the fix. A camera-only clip works the same way with a timed quote. Retrieval is an acceptance test for the roadmap, not a competing first release.

## 3. The eleven settled decisions

Six come from the product owner's first round of answers to the design council, five from their last round. Each entry gives the product owner's own words where they wrote them, otherwise the choice they picked as worded on the card.

### From the first round of answers

1. **v1 scope.** Picked: "Full Screen Studio auto-zoom timeline editor first, then cloud sharing and MCP." The Mac studio editor is built first. Retrieval becomes an acceptance test, not a separate first release.
2. **Video storage.** Picked: "R2 direct MP4 (~$0.02/GB-mo, $0 egress) with client-packaged audio and keyframes." The Mac app packages the MP4, audio and keyframes, so no server-side ffmpeg.
3. **Search and storage default.** The product owner wrote: "see notes in chat". The note in the same message says: "I wonder if it makes a lot of sense to lean on the existing Minerva for the actual data storage once this new app figures out transcriptions and descriptions and things like that. This way we don't have to recode the data storage and searchability and things like that. We also give users a unitary sort of situation where, if they are also Minerva users, they don't now have data in two different data stores, right? I think that makes sense. We need to figure out how to make that integration between this thing and Minerva." Decision: reuse Minerva for derived records and search; no second searchable store.
4. **MCP processing trigger.** Picked: "Hybrid: Mac app triggers a local CLI hook on upload, and agents pull pending_mcp jobs." Honoured only on supported, authorized hosts; manual pickup stays available.
5. **Auth model.** The product owner wrote: "I think we will have to do something similar to Minerva here. Not sure yet. but we definitely do want to support multiple-user team workspaces." Decision: follow Minerva's workspace model and support multi-user team workspaces, without assuming Minerva's current permissions suffice (see section 4.3, team privacy gate).
6. **Annotation model.** Picked: "Save vector shapes, normalized boxes, timestamps, and notes in annotations.json beside pixels."

### From the last round of answers

7. **License.** Picked: "MITNC-1.0 on both (source-available)". Both new components carry Minerva's MIT + NO CLAUDE License and are called source-available, not OSI open source.
8. **How records reach Minerva.** Picked: "Hybrid: authenticated push to a reachable server, or an outbound Mac bridge for a private Minerva." One writer per job, never two copies.
9. **What works without Minerva.** Picked: "Require Minerva for library search; capture, export, and R2 share links still work independently." No standalone D1 FTS5 catalog in v1.
10. **What survives loss of the Mac.** Picked: "Back up original tracks too, separately encrypted with owner-controlled recovery, for full re-editing." This replaces the council's default of backing up only the redacted master and marks. Originals are never sent to viewers or processors by default.
11. **Speech when the subscription cannot transcribe.** The product owner wrote: "We should enforce that people only use models that can do both image description and speech transcription, depending on if it's a video or image or whatever, so that they always get the full thing". Decision: the processing setup rejects a model that cannot do both image description and speech transcription, so there is no capped-speech-endpoint fallback and no partial "pending transcript" mode.

## 4. Architecture

### 4.1 Swift Mac app, owner's Cloudflare, guest

- The Mac app uses ScreenCaptureKit (region, window, display, system audio) and AVFoundation (camera, microphone, including camera-only without screen permission).
- Screen, camera, audio, pointer and ink share one clock, for cuts, zoom, cursor smoothing and live drawing. Marks transform with the picture through crop, zoom and trim, pinned to a revision, source rectangle and time range. Typed keys are excluded.
- Xnapper-style stills: balanced composition, backgrounds, masks.
- Redaction happens on the Mac before any PNG, MP4, audio, keyframe, thumbnail or text is generated.
- Outputs: fast-start MP4 or PNG, audio.m4a, keyframes.webp, annotations.json (timed marks and redactions for a recording, see `docs/annotations.md`), an export folder (export.mp4 with redactions and marks burned into every frame, up to 4K at 60 fps, with the camera as a bubble or side panel on a background, and its own audio.m4a, keyframes.webp and annotations.json on its clock, see `docs/project.md`), and for a recording cursor.json (pointer positions, clicks and typing bursts on the recording clock), camera.mp4 when the camera records beside the screen, recording.json (what the folder holds), and project.json once the recording is edited in the studio (trims, cuts and sped-up sections, each edit kept as a revision, see `docs/project.md`; the recording's own files never change). A camera-only recording keeps the camera with the microphone in the MP4 and has no cursor.json. Saving is private; sharing publishes one reviewed rendition.
- Direct resumable multipart uploads go to the owner's private R2 bucket.
- One TypeScript Worker checks the grant and revision on every guest and agent read and serves the player. Thin D1 tracks object revisions, revocable share grants, job state and team ACLs; it is not a second library.
- Guests see only the approved rendition, playable before AI processing finishes. They never see private notes, original tracks or Minerva tokens.

### 4.2 Processing, Minerva, people and agents

- Route A: Cloudflare Workflows call the user's own API endpoint (any provider, including a local model on their own machine) with a spend cap and only the inputs needed. Built for endpoints that speak the Gemini API: see `docs/processing.md`.
- Route B: an authorized Mac host claims scoped jobs through MCP, runs the user's AI subscription locally and submits validated results. [Subscription setup](processing.md#route-b-process-on-a-subscription) uses Codex on `gpt-6.3-astra` first and Antigravity Gemini if Codex is unavailable. MCP Sampling was deprecated in July 2026 and is not used. MCP supplies tools, not entitlement, unattended execution, speech or embeddings. Offline, unsupported, silent and failed are distinct visible states. Retries are keyed by revision and operation; superseded or deleted results are rejected.
- By decision 11, every configured processing model must do both image description and speech transcription.
- Results go into one private Minerva library, as a searchable `capture` collection in the existing Python/SQLite service. Use stable capture and moment keys, an explicit workspace, `request_key` for retries and `expected_version` for edits. Time-coded verbatim speech, visible text, human notes and separately labelled AI descriptions, summaries and highlights go in searchable text. Times, boxes, mark IDs, provenance and an opaque media reference go in structured data. Save approved moments, not every frame.
- Minerva gives word search without another account and hybrid lexical plus vector Turbopuffer ranking (RRF) when configured. No second vector or text pipeline.
- Minerva's MCP search finds notes and captures together. A scoped media tool resolves a hit through the Worker after rechecking access and revision. Agent replies need a separate write grant.
- If Minerva is offline, sync is queued with visible status, links keep working, and incomplete search is never shown as "no matches".

### 4.3 Gates and constraints

- Team privacy is a release gate. Minerva at `d3648db` has workspace filters (LIB-41, merged) and separate index namespaces, but every server token still reaches every workspace until LIB-42 (per-token workspace scoping) ships. Use a trusted isolated deployment until scoped access is verified, enforce grants at the Worker, and define retention and erasure, since deleted Minerva records stay readable by version.
- R2 is off-Mac storage, not independent recovery. Back up approved media, encrypted originals, manifests and Minerva records separately, and test a blank restore. Keep ordinary D1 rows independent of any rebuildable index.
- Original tracks are encrypted separately with owner-controlled recovery keys.

## 5. Roadmap

Studio first, verified at every stage. CI and Cloudflare previews exist from the start of stage 1 (see section 6).

| Stage | Scope | Gate |
| --- | --- | --- |
| 1. Capture | Stills, video, live ink, offline local save, CI and previews | No redacted text in any export |
| 2. Studio | Auto-zoom timeline, cursor smoothing, camera layout, cuts, 4K60 export | Ink stays aligned after zoom |
| 3. Cloud and AI | R2 resumable upload, share links, Route A and Route B processing, encrypted original backup | Revoking a link works; blank restore test passes |
| 4. Minerva | Capture collection sync (decision 8), search, MCP, agent replies | A prior mark is found among near-duplicates by meaning |
| 5. Teams | Multi-user workspaces and RBAC after LIB-42 ships; optional Loom and Cap importers | Workspace isolation and audit tested |

The product owner kicked off the build on 1 January 2027; it proceeds stage by stage as above.

## 6. CI and previews

Per the project's CI-first rule: GitHub Actions, no custom local systems, simple, and the right checks at the right times.

- `.github/workflows/ci.yml` runs on pull requests, pushes to `main` and manual dispatch. Its first job, `changes`, reads which paths a change touches (`ci/changes.py`) and each later job runs only for its own paths: `ci-checks` for `.github/` and `ci/`, `repo-checks` for the docs, README and license, `mac` for `mac/`, `docs/annotations.md` (LucidKit's tests decode its example) and `ci/swift_checks.py`, which it runs, `worker` (typecheck and tests) for `worker/`. A change to `ci.yml` or `ci/changes.py` runs every job. The `mac` job first runs `ci/swift_checks.py`: it has whichever lazar-lint build is installed lint an empty Swift file, so lazar-lint checks its own SwiftLint and swift-syntax builds, checks swift-format is the pinned version, runs lazar-lint on the Swift under `mac/` against the change's merge base (new findings block, inherited ones advise, and Worker tools are never needed), and requires every Swift file the change adds or edits to match `mac/.swift-format`, read-only. It then runs LucidKit's tests, builds Lucid.app, checks its ad-hoc signature and uploads it as the `Lucid-app` artifact.
- Every job runs on the owner's self-hosted runners, never on GitHub-hosted machines: Linux jobs on `[self-hosted, linux, lucid-linux]` (two slots on the owner's Linux server, 4 CPUs and 4 GB each) and macOS jobs on `[self-hosted, macOS, lucid-macos]` (the owner's Mac).
- `ci/runner_cleanup.py` is the Linux runners' cleanup. Their server is shared, so the setup script's generic timer (which deletes old files in `/tmp`) is not used. A systemd timer (`ci/runner-cleanup/`) runs it daily as the runners' own account (`ghrunner`) with the two runner folders as arguments; it removes entries older than three days from only `_work/_temp` and `_diag` inside each runner folder, skips a runner while a job runs, refuses any folder without a `.runner` file and never follows symlinks.
- The repository is public and its runners are the owner's machines. In this repository's own workflow files, every job starts only when the owner's account (`mauricedesaxe`) started the run and re-ran it, and never for a pull request from a fork. Each job repeats the guard in its own `if`; workflows listen only to `pull_request`, `push` and `workflow_dispatch`, never `pull_request_target`. `ci/test_workflow_guards.py` runs every job's guard against every combination of event, actor and fork in its bound, so a new job without the guard fails CI.
- A pull request from a fork runs the fork's own copy of the workflow files, which can drop the guard. What stops forks is GitHub's approval hold: every outside contributor's run waits for the owner's approval. Approving a fork's run runs that fork's code on the owner's machines, so approve one only after reading its workflow changes.
- `.github/workflows/preview.yml` deploys a Cloudflare Worker preview for each pull request that touches `worker/`, using `wrangler versions upload`, and comments the preview URL. Previews run as their own Worker, `lucid-preview`, with their own D1 database and R2 bucket (`env.preview` in `worker/wrangler.jsonc`), so a preview never reads production data; the job applies D1 migrations to the preview database and sets the preview bucket's lifecycle rules first. The job fails when the `CLOUDFLARE_API_TOKEN` or `CLOUDFLARE_ACCOUNT_ID` secret is missing, so a revoked key shows as a red check rather than a silent skip.
- `.github/workflows/deploy.yml` deploys the production Worker, `lucid`, on every push to `main` that touches `worker/`: it runs the Worker's typecheck and tests, applies D1 migrations to the production database, sets the media bucket's lifecycle rules (`worker/r2-lifecycle.json` aborts uploads unfinished after 7 days), then deploys to its workers.dev address. The production Worker has no preview URLs, since an old version would read production data. Share links, resumable uploads and the owner API are described in `docs/share-links.md`, and Route A processing, its Workflow and its `PROCESSING_SEAL_KEY` secret in `docs/processing.md`.
- The repository is public on GitHub as `lucid`, and the workflows run there.

## 7. Sources

- Design council: two independent AI council members and a joint synthesis, answered by the product owner in two rounds. The decisions above are the settled outcome.
- Background research (screen capture and sharing landscape, shared capture evidence portability, Cap and Loom migrations) is kept outside this repository.
