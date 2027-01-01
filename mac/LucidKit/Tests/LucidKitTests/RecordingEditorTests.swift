import Foundation
import Testing

@testable import LucidKit

/// The recording editor never lets export.mp4 miss a mask the person can see.
@MainActor
@Suite(.serialized) struct RecordingEditorTests {
    static func editor() async throws -> RecordingEditorModel {
        let folder = try RecordingRedactionOCRTests.folder()
        let manifest = try await RecordingRedactionOCRTests.package(folder)
        return RecordingEditorModel(recording: LibraryRecording(folder: folder, manifest: manifest))
    }

    static let rect = NormalizedRect(x: 0.1, y: 0.1, width: 0.2, height: 0.2)

    /// The export reads the marks once when it starts, so none can be added, moved or deleted until it ends.
    @Test func marksStayAsTheyAreWhileAnExportRuns() async throws {
        let model = try await Self.editor()
        defer { try? FileManager.default.removeItem(at: model.recording.folder) }
        model.addMask(Self.rect)
        let first = try #require(model.marks.first)
        let export = Task { await model.export() }
        await Task.yield()
        #expect(model.exportProgress != nil)
        #expect(!model.canEditMarks)
        model.addMask(Self.rect)
        model.setRange(of: first.id, start: 5, end: 6)
        model.delete(first.id)
        #expect(model.marks == [first])
        await export.value
        #expect(model.exported != nil)
        #expect(try RecordingAnnotations.read(in: model.recording.folder)?.marks == [first])
        model.addMask(Self.rect)
        #expect(model.marks.count == 2)
    }

    /// A mask that could not be saved is missing from annotations.json, which the export reads, so export waits.
    @Test func exportWaitsUntilTheMarksAreSaved() async throws {
        let model = try await Self.editor()
        let folder = model.recording.folder
        defer { try? FileManager.default.removeItem(at: folder) }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        model.addMask(Self.rect)
        #expect(model.unsaved)
        #expect(!model.canExport)
        await model.export()
        #expect(model.exported == nil)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        model.addMask(Self.rect)
        #expect(model.canExport)
    }
}
