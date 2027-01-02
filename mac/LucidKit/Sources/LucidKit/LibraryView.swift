import AppKit
import SwiftUI

/// The library window: every saved screenshot and recording, newest first. Screenshots have style,
/// copy, reveal and delete; recordings have play, redact and export, and reveal.
public struct LibraryView: View {
    let screenshots: ScreenshotController
    let recordings: RecordingController?
    @State private var failure: String?
    @State private var savedRecordings: [LibraryRecording] = []

    private var library: CaptureLibrary { screenshots.library }

    public init(screenshots: ScreenshotController, recordings: RecordingController? = nil) {
        self.screenshots = screenshots
        self.recordings = recordings
    }

    private var entries: [LibraryEntry] {
        (library.items.map(LibraryEntry.screenshot) + savedRecordings.map(LibraryEntry.recording))
            .sorted { $0.created > $1.created }
    }

    public var body: some View {
        Group {
            if entries.isEmpty {
                ContentUnavailableView(
                    "No Captures Yet",
                    systemImage: "photo.on.rectangle.angled",
                    description: Text(
                        "Press \(screenshots.shortcut.description) or choose New Screenshot or New Recording from the menu bar. Captures are saved on this Mac only."
                    )
                )
            } else {
                ScrollViewReader { proxy in
                    List(entries) { entry in
                        switch entry {
                        case .screenshot(let item):
                            LibraryRow(item: item, marksRevision: library.marksRevision(for: item)) { action in
                                perform(action, on: item)
                            }
                            .contextMenu {
                                ForEach(LibraryAction.allCases) { action in
                                    Button(action.title) { perform(action, on: item) }
                                }
                            }
                        case .recording(let recording):
                            RecordingRow(recording: recording) { screenshots.openRecordingEditor(for: recording) }
                        }
                    }
                    // A new capture is inserted above the rows in view; scroll up so it shows.
                    .onChange(of: entries.first?.id) { _, newest in
                        if let newest { proxy.scrollTo(newest, anchor: .top) }
                    }
                }
            }
        }
        .frame(minWidth: 560, minHeight: 320)
        .task(id: [screenshots.libraryOpenings, recordings?.libraryVersion ?? 0]) {
            savedRecordings = recordings?.library.recordings() ?? []
        }
        .alert("Lucid", isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button("OK") { failure = nil }
        } message: {
            Text(failure ?? "")
        }
    }

    private func perform(_ action: LibraryAction, on item: LibraryItem) {
        do {
            switch action {
            case .style: screenshots.openEditor(for: item)
            case .copy: try library.copy(item)
            case .reveal: library.revealInFinder(item)
            case .delete: try library.delete(item)
            }
        } catch {
            failure = error.localizedDescription
        }
    }
}

/// One row of the library: a screenshot or a recording.
enum LibraryEntry: Identifiable {
    case screenshot(LibraryItem)
    case recording(LibraryRecording)

    var id: URL {
        switch self {
        case .screenshot(let item): item.id
        case .recording(let recording): recording.id
        }
    }

    var created: Date {
        switch self {
        case .screenshot(let item): item.created
        case .recording(let recording): recording.manifest.createdAt
        }
    }
}

enum LibraryAction: String, CaseIterable, Identifiable {
    case style
    case copy
    case reveal
    case delete

    var id: String { rawValue }

    var title: String {
        switch self {
        case .style: "Style…"
        case .copy: "Copy"
        case .reveal: "Show in Finder"
        case .delete: "Move to Trash"
        }
    }

    var systemImage: String {
        switch self {
        case .style: "wand.and.stars"
        case .copy: "doc.on.doc"
        case .reveal: "folder"
        case .delete: "trash"
        }
    }
}

struct LibraryRow: View {
    let item: LibraryItem
    var marksRevision = 0
    let perform: (LibraryAction) -> Void

    var body: some View {
        HStack(spacing: 12) {
            Thumbnail(url: item.url, marksRevision: marksRevision)
                .frame(width: 96, height: 60)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).lineLimit(1)
                Text(item.pixelSize.map { "\($0.description) px" } ?? "")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            ForEach(LibraryAction.allCases) { action in
                Button {
                    perform(action)
                } label: {
                    Image(systemName: action.systemImage)
                }
                .buttonStyle(.borderless)
                .help(action.title)
                .accessibilityLabel(action.title)
                .accessibilityIdentifier("library-\(action.rawValue)")
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("library-item-\(item.name)")
    }
}

/// A small preview, decoded off the main thread at thumbnail size.
struct Thumbnail: View {
    let url: URL
    var marksRevision = 0
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 4).fill(.quaternary)
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
            }
        }
        // Saved marks change the picture, so new marks make a new thumbnail.
        .task(id: [url.absoluteString, String(marksRevision)]) {
            image = await Self.load(url)
        }
    }

    /// The thumbnail, made from the screenshot with its marks burned in. None is shown when its marks cannot be
    /// read, since the masks it should carry are unknown.
    nonisolated static func load(_ url: URL, maxPixelSize: Int = 240) async -> NSImage? {
        let marked: Bool
        do {
            marked = try StillAnnotations.read(for: url).map { !$0.marks.isEmpty } ?? false
        } catch {
            return nil
        }
        let data: CFData?
        if marked {
            guard let (redacted, scale) = try? StillMarkRenderer.redacted(at: url) else { return nil }
            data = StillRenderer.pngData(redacted, scale: scale) as CFData?
        } else {
            data = nil
        }
        guard
            let source = data.map({ CGImageSourceCreateWithData($0, nil) })
                ?? CGImageSourceCreateWithURL(url as CFURL, nil)
        else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return NSImage(cgImage: thumbnail, size: .zero)
    }
}
