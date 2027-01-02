import Foundation

/// Where recordings are kept: one folder per recording, on this Mac only.
public struct RecordingLibrary: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// `~/Library/Application Support/Lucid/Library`.
    public static var standard: RecordingLibrary {
        RecordingLibrary(
            root: URL.applicationSupportDirectory.appending(path: "Lucid/Library", directoryHint: .isDirectory))
    }

    /// A new, empty folder for a recording started at a date, named after that date.
    public func newRecordingFolder(at date: Date) throws -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let base = "Recording \(formatter.string(from: date))"
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for attempt in 1...100 {
            let folder = root.appending(path: attempt == 1 ? base : "\(base) \(attempt)", directoryHint: .isDirectory)
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                return folder
            } catch CocoaError.fileWriteFileExists {
                continue
            }
        }
        throw CocoaError(.fileWriteFileExists)
    }

    /// Finished recordings, newest first. A folder without a readable recording.json is not
    /// finished and is left out.
    public func recordings() -> [LibraryRecording] {
        let folders =
            (try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        return folders.compactMap { folder in
            guard let data = try? Data(contentsOf: folder.appending(path: RecordingManifest.fileName)),
                let manifest = try? RecordingManifest.decoder().decode(RecordingManifest.self, from: data)
            else { return nil }
            return LibraryRecording(folder: folder, manifest: manifest)
        }
        .sorted { $0.manifest.createdAt > $1.manifest.createdAt }
    }

    /// Folders of recordings that were started but never saved, as when Lucid quit while
    /// recording: they hold in-progress.json and no recording.json.
    public func interruptedFolders() -> [URL] {
        let folders =
            (try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        let manager = FileManager.default
        return folders.filter {
            manager.fileExists(atPath: $0.appending(path: RecordingSession.fileName).path)
                && !manager.fileExists(atPath: $0.appending(path: RecordingManifest.fileName).path)
        }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
}

public struct LibraryRecording: Identifiable, Sendable, Equatable {
    public var folder: URL
    public var manifest: RecordingManifest

    public var id: URL { folder }
    public var video: URL { folder.appending(path: manifest.video.file) }
}
