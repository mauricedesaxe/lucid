# Lucid

Lucid takes beautiful screenshots and screen recordings on your Mac and shares them from a backend you own.

- A Swift Mac app for polished screenshots, screen and camera recordings, and annotation both on stills and while recording.
- A TypeScript backend on Cloudflare that stores your captures in your own account, backs them up off the Mac and serves share links.
- Automatic verbatim transcripts, AI descriptions, summaries and highlights for every capture, searchable through Minerva, a separate self-hosted library and search service.
- An MCP server so agents can search and use your captures.

## Status

Spec and early build. The [spec](docs/spec.md) is written and the first pieces are being built; nothing is ready to install yet. The studio editor on the Mac comes first, then cloud sharing, AI processing and search (see the [roadmap](docs/spec.md#5-roadmap)).

The [eleven settled decisions](docs/spec.md#3-the-eleven-settled-decisions) record what has been chosen and why.

## Layout

Every path below exists.

| Path | What it holds |
| --- | --- |
| `mac/` | The Mac app, in Swift |
| `worker/` | The Cloudflare Worker that stores and shares captures, in TypeScript |
| `docs/` | The spec |
| `.github/workflows/` | CI and pull request previews |

## Building

Each part has its own build and test instructions here, and CI runs them on every pull request from this repository's own branches that touches it.

The Mac app needs macOS 15 or later and Xcode 16 or later. From the repository root:

```sh
swift test --package-path mac/LucidKit
xcodebuild -project mac/Lucid.xcodeproj -scheme Lucid -configuration Release -derivedDataPath mac/build build
```

The app lands in `mac/build/Build/Products/Release/Lucid.app`, ad-hoc signed. CI attaches it zipped as the `Lucid-app` artifact.

CI also lints the Swift files a change touches. These block when the change adds them: force unwraps, force casts and force tries; a catch block that is empty with no comment saying why; a SwiftLint suppression that covers a whole file or gives no rule and reason; a test disabled or skipped unconditionally; and a new function, or one made more complex, whose complexity is above 20. Findings already on the base branch only advise. Every Swift file a change adds or edits must also match `mac/.swift-format` with swift-format 6.2.3, the formatter that ships with Xcode 26.3 (`xcrun swift-format --version`). Check a file as CI does, and fix it in place by replacing `lint --strict` with `format --in-place`:

```sh
xcrun swift-format lint --strict --configuration mac/.swift-format path/to/File.swift
```

The Worker needs Node.js 22 or later:

```sh
cd worker
npm ci
npx wrangler d1 migrations apply DB --local
npm run dev        # serves the Worker locally, with local D1 and R2
npm run typecheck
npm test
```

Share links, resumable uploads and the owner API are described in [docs/share-links.md](docs/share-links.md).

## Contributing and security

See [CONTRIBUTING.md](CONTRIBUTING.md). Report vulnerabilities privately as described in [SECURITY.md](SECURITY.md).

## License

Lucid is source-available under the MIT + NO CLAUDE License ([MITNC-1.0](LICENSE)). It is not an OSI-approved open source license: it grants MIT-style rights to everyone except the excluded parties named in the license. Read [LICENSE](LICENSE) before using or redistributing the code.
