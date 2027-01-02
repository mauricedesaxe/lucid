import Foundation

/// `project.json`: a recording's studio edits, each kept as a numbered revision, in the recording's folder. The
/// format is documented in docs/project.md.
///
/// Revisions are never removed. Undo moves to the revision an edit was made on, redo to the newest revision made
/// on the current one, so an edit made after an undo starts a new branch and the undone edits stay in the file.
public struct StudioProject: Codable, Hashable, Sendable {
    public static let fileName = "project.json"
    public static let schema = "lucid.project"
    public static let currentVersion = 1

    public struct Revision: Codable, Hashable, Sendable, Identifiable {
        /// Its place in `revisions`, from 0, the recording as it was recorded.
        public var number: Int
        /// The revision it was made on; nil only for revision 0.
        public var parent: Int?
        public var made: Date
        /// What changed, in a few words.
        public var change: String
        public var edit: StudioEdit

        public var id: Int { number }
    }

    public var version: Int
    /// The recording's video file in the folder.
    public var video: String
    public var revisions: [Revision]
    /// The revision shown and exported.
    public var current: Int

    /// A new project on a recording: revision 0, the recording as it is.
    public init(video: String, made: Date = Date()) {
        version = Self.currentVersion
        self.video = video
        revisions = [Revision(number: 0, parent: nil, made: made, change: "Recorded", edit: .none)]
        current = 0
    }

    public var edit: StudioEdit { revisions[current].edit }
    public var canUndo: Bool { revisions[current].parent != nil }
    public var canRedo: Bool { redoTarget != nil }

    /// The newest revision made on the current one.
    private var redoTarget: Int? { revisions.last { $0.parent == current }?.number }

    /// Makes `edit` the current edit as a new revision; an edit equal to the current one makes none.
    public mutating func commit(_ edit: StudioEdit, change: String, at date: Date = Date()) {
        guard edit != self.edit else { return }
        revisions.append(Revision(number: revisions.count, parent: current, made: date, change: change, edit: edit))
        current = revisions.count - 1
    }

    public mutating func undo() {
        if let parent = revisions[current].parent { current = parent }
    }

    public mutating func redo() {
        if let next = redoTarget { current = next }
    }

    enum CodingKeys: String, CodingKey { case schema, version, video, revisions, current }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let schema = try container.decode(String.self, forKey: .schema)
        guard schema == Self.schema else {
            throw DecodingError.dataCorruptedError(
                forKey: .schema, in: container, debugDescription: "Not a Lucid project file: schema is \(schema)")
        }
        version = try container.decode(Int.self, forKey: .version)
        guard version == Self.currentVersion else {
            throw DecodingError.dataCorruptedError(
                forKey: .version, in: container, debugDescription: "Project version \(version) is not supported")
        }
        video = try container.decode(String.self, forKey: .video)
        revisions = try container.decode([Revision].self, forKey: .revisions)
        current = try container.decode(Int.self, forKey: .current)
        let ordered = revisions.enumerated().allSatisfy { index, revision in
            revision.number == index
                && (index == 0 ? revision.parent == nil : (revision.parent.map { 0..<index ~= $0 } ?? false))
        }
        guard !revisions.isEmpty, ordered else {
            throw DecodingError.dataCorruptedError(
                forKey: .revisions, in: container,
                debugDescription: "Revisions are numbered from 0 and each is made on an earlier one")
        }
        guard revisions.indices.contains(current) else {
            throw DecodingError.dataCorruptedError(
                forKey: .current, in: container, debugDescription: "Revision \(current) does not exist")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.schema, forKey: .schema)
        try container.encode(version, forKey: .version)
        try container.encode(video, forKey: .video)
        try container.encode(revisions, forKey: .revisions)
        try container.encode(current, forKey: .current)
    }

    /// A revision that leaves less than the shortest output of the recording it edits.
    public struct TooShort: Error, LocalizedError {
        public let revision: Int
        public var errorDescription: String? {
            "Revision \(revision) leaves less than \(StudioEdit.shortestOutput) s of the recording."
        }
    }

    /// Throws when any revision leaves less than the shortest output of a recording `duration` seconds long, which
    /// only a file edited by hand can do; the file alone cannot tell, since it does not hold the duration.
    public func checkLengths(duration: Double) throws {
        if let short = revisions.first(where: {
            StudioTimeMap(edit: $0.edit, duration: duration).outputDuration < StudioEdit.shortestOutput
        }) {
            throw TooShort(revision: short.number)
        }
    }

    /// Pretty-printed with sorted keys, so the same project always gives the same bytes.
    public func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(self)
    }

    public static func decode(_ data: Data) throws -> StudioProject {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(StudioProject.self, from: data)
    }

    /// The project saved in a recording's folder; nil when there is none. Throws when a file is there but cannot be
    /// read, so an edit nobody can read is never exported or overwritten.
    public static func read(in folder: URL) throws -> StudioProject? {
        let url = folder.appending(path: fileName)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try decode(Data(contentsOf: url))
    }

    /// Writes the project into a recording's folder, replacing the file in one step.
    public func write(in folder: URL) throws {
        try encoded().write(to: folder.appending(path: Self.fileName), options: .atomic)
    }
}
