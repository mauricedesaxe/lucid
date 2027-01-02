# Share links and uploads

The owner's Mac uploads each revision of a capture straight into the private R2 bucket, in resumable parts (see [Uploading a revision](#uploading-a-revision)). A share link plays one capture's approved rendition from the owner's private R2 bucket. Revoking the link stops it at the next request, for the page and the video alike (spec section 4.1; stage 3 gate "Revoking a link works").

## What a guest gets

- `GET /s/<link secret>`: the player page.
- `GET /s/<link secret>/video.mp4`: the rendition, with byte ranges (`Range`, `If-Range`) and `HEAD`.

Every request reads the grant again. A guest gets media only when the link's grant is not revoked, its capture has an approved revision, and the object in R2 is still the one registered for that revision. Anything else answers 404 with the same page, so a revoked link and one that never existed look alike. Every answer carries `cache-control: private, no-store`, so no shared cache keeps a page or video that a revoke should stop.

The video's `ETag` is the revision's R2 etag. After the owner approves a new revision, a range request whose `If-Range` names the old revision gets the whole new file rather than a mix of both.

## Owner API

Every route needs `Authorization: Bearer <owner token>`. The token is 43 characters of unpadded base64url (32 random bytes). The Worker keeps only its SHA-256, as the hex secret `OWNER_TOKEN_SHA256`; without that secret every owner request answers 401. Bodies are JSON and are validated; an invalid one answers 400.

| Route | Body | Does |
| --- | --- | --- |
| `POST /api/captures` | `{"title", "description"?}` | Adds a capture. Answers its `id`. |
| `GET /api/captures/<id>` | | Shows the capture, its revisions and its grants. Never a link. |
| `POST /api/captures/<id>/revisions/<number>/uploads` | `{"file", "size", "partSize"?}` | Starts a resumable upload of one file of that revision. See below. |
| `GET /api/uploads/<upload id>` | | Shows the upload and the parts R2 already holds. |
| `POST /api/uploads/<upload id>/parts` | `{"parts": [{"number", "md5"}]}` | Answers a signed target for each part, at most 10 at a time. |
| `POST /api/uploads/<upload id>/complete` | `{"parts": [{"number", "md5"}]}` | Completes the upload once every part R2 holds has its declared size and MD5, and records the file. |
| `POST /api/uploads/<upload id>/abort` | `{}` | Ends the upload and drops its parts. |
| `POST /api/captures/<id>/revisions/<number>/complete` | `{"keyframes"?, "route"?}` | Makes the uploaded revision one that can be approved and shared, and starts its processing. See [processing](processing.md). |
| `POST /api/captures/<id>/revisions/<number>/delete` | `{}` | Deletes a revision guests are not shown, with its files and processing results. |
| `POST /api/captures/<id>/revisions/<number>/approve` | `{}` | Makes that revision the one guests see. |
| `POST /api/captures/<id>/grants` | `{}` | Creates a grant. Answers its `id` and its `url`, which holds the link secret; the Worker stores only the secret's SHA-256, so the link is shown once. |
| `POST /api/grants/<grant id>/revoke` | `{}` | Revokes the grant. Revoking again keeps the first time. |

The processing routes (`/api/processing`, `/api/processing/setup`, `/api/processing/cap`, and each revision's `processing` and `process`) are in [processing](processing.md).

## Uploading a revision

A revision holds up to four files. The client names only which one it sends; the Worker derives every object key from the capture and revision, never from a file name.

| `file` | Object key | Type |
| --- | --- | --- |
| `rendition` (required) | `captures/<id>/r<number>/rendition.mp4` | `video/mp4`, the fast-start MP4 guests play |
| `audio` | `captures/<id>/r<number>/audio.m4a` | `audio/mp4` |
| `keyframes` | `captures/<id>/r<number>/keyframes.webp` | `image/webp` |
| `annotations` | `captures/<id>/r<number>/annotations.json` | `application/json`, at most 1 MiB |

1. **Start.** `POST /api/captures/<id>/revisions/<number>/uploads` with the file's `size` in bytes and, optionally, a `partSize` from 5 MiB to 5 GiB, with at most 100 parts. Without one, the Worker picks the smallest whole number of MiB, at least 5 MiB, that fits the file in 100 parts: 322 MiB for 30 minutes at 150 Mbit/s. It answers the upload's `id`, `partSize`, `partCount` and `expiresAt`. Each file has at most one open upload; a second start answers 409 with the open one's `uploadId`. A revision already completed, or a file already uploaded, answers 409.
2. **Send the parts.** Part `n` is bytes `(n - 1) * partSize` up to `n * partSize` of the file; every part but the last is `partSize` long. Ask `POST /api/uploads/<upload id>/parts` for targets with each part's MD5 (base64, as `Content-MD5` carries it), then `PUT` each part's bytes to its `url` with its `headers`. The request goes straight to R2; R2 refuses bytes whose MD5 differs from the one signed into the target. R2's part upload takes only this checksum, not the `x-amz-checksum-*` headers. A target is valid for an hour; ask again for a new one. The limits of 100 parts and 10 targets a call keep each call within the 10 ms of CPU a request gets on Workers Free.
3. **Resume.** After an interruption, `GET /api/uploads/<upload id>` lists the parts R2 holds, with each one's size and MD5 (R2 lists a part's MD5 as its ETag). Send only the parts missing or different. Sending a part again replaces it.
4. **Complete.** `POST /api/uploads/<upload id>/complete` with every part, 1 to `partCount` in order, and its MD5. The Worker checks each part R2 holds against the declared size and MD5 and answers 409 naming the parts missing or different, leaving the upload open; otherwise R2 joins the parts, and D1 records the file. `annotations.json` must hold only the public fields of [the annotations format](annotations.md), never a mark's private `note`: otherwise it answers 422 and the object is deleted.
5. **Complete the revision.** `POST /api/captures/<id>/revisions/<number>/complete` once the rendition is uploaded and no file of the revision is still uploading. The revision can then be approved and shared like any other.

An upload not completed within 7 days expires: the Worker answers 410 for it, and the bucket's lifecycle rule (`worker/r2-lifecycle.json`, set by the deploy and preview workflows) makes R2 drop its parts. A file can then be started again. An upload R2 no longer holds also answers 410, unless R2 already joined its parts into an object of the declared size after the upload started, as when the connection drops during step 4: the next `GET` or `complete` then records that object and answers the upload as completed, without a parts list.

The Worker reaches R2's S3 API with a key pair limited to its own bucket. Without the Worker secrets `R2_ACCOUNT_ID`, `R2_ACCESS_KEY_ID` and `R2_SECRET_ACCESS_KEY`, upload routes answer 503 and nothing else changes; the bucket's name is the `R2_BUCKET` variable in `wrangler.jsonc`.

## Storage

D1 holds ten tables (`worker/migrations/`): `captures`, `revisions` (the R2 key, size and etag of each revision's rendition), `grants` (the hash of each link secret, and when it was revoked), `uploads` (each multipart upload and its state), `revision_files` (the files each revision holds), and for [processing](processing.md) `processing_settings`, `processing_spend`, `processing_jobs`, `processing_results` and `subscription_hosts`. It is not a library: search and derived records live in Minerva.

## Environments

| | Worker | D1 | R2 bucket | Address |
| --- | --- | --- | --- | --- |
| Production | `lucid` | `lucid` | `lucid-media` | workers.dev, deployed on pushes to `main` |
| Pull request previews | `lucid-preview` | `lucid-preview` | `lucid-preview-media` | a preview URL per pull request |

Each Worker has its own owner token and its own R2 key pair, limited to its own bucket. Locally, `npm run dev` uses local D1 and R2; put `OWNER_TOKEN_SHA256=<hex>` in `worker/.dev.vars` to use the owner API.
