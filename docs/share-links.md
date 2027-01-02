# Share links

A share link plays one capture's approved rendition from the owner's private R2 bucket. Revoking the link stops it at the next request, for the page and the video alike (spec section 4.1; stage 3 gate "Revoking a link works").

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
| `POST /api/captures/<id>/revisions` | `{"objectKey"}` | Registers the rendition already uploaded to R2 at `captures/<id>/<name>`, with content type `video/mp4`, as the next revision. Answers its `number`. 409 when the object is missing or not an MP4. |
| `POST /api/captures/<id>/revisions/<number>/approve` | `{}` | Makes that revision the one guests see. |
| `POST /api/captures/<id>/grants` | `{}` | Creates a grant. Answers its `id` and its `url`, which holds the link secret; the Worker stores only the secret's SHA-256, so the link is shown once. |
| `POST /api/grants/<grant id>/revoke` | `{}` | Revokes the grant. Revoking again keeps the first time. |

## Storage

D1 holds three tables (`worker/migrations/`): `captures`, `revisions` (the R2 key, size and etag of each rendition) and `grants` (the hash of each link secret, and when it was revoked). It is not a library: search and derived records live in Minerva.

## Environments

| | Worker | D1 | R2 bucket | Address |
| --- | --- | --- | --- | --- |
| Production | `lucid` | `lucid` | `lucid-media` | workers.dev, deployed on pushes to `main` |
| Pull request previews | `lucid-preview` | `lucid-preview` | `lucid-preview-media` | a preview URL per pull request |

Each Worker has its own owner token. Locally, `npm run dev` uses local D1 and R2; put `OWNER_TOKEN_SHA256=<hex>` in `worker/.dev.vars` to use the owner API.
