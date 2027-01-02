import AVFoundation
import Foundation
import Testing

@testable import LucidKit

/// Marks and cuts map through trims onto the right output times, on the real Export CSV fixture recording.
///
/// The edit keeps 0:02 to 0:50, cuts 0:10 to 0:20 and plays 0:30 to 0:40 twice as fast, so the output is
/// 0:02–0:10 at 0–8 s, 0:20–0:30 at 8–18 s, 0:30–0:40 at 18–23 s and 0:40–0:50 at 23–33 s: 33 seconds.
@MainActor
@Suite(.serialized) struct StudioEditTests {
    static let duration = 61.84
    static let edit = StudioEdit(
        trimStart: 2, trimEnd: 50, cuts: [TimeSpan(start: 10, end: 20)],
        speeds: [SpeedSpan(span: TimeSpan(start: 30, end: 40), rate: 2)])
    /// The spec's worked example: the ink under the grey line at 00:17, which the cut falls across.
    static let ink = TimedMark(mark: RecordingRedactionOCRTests.ink.mark, start: 17, end: 45)
    /// The email hidden from 0:20, the cut's end, to 0:40, the end of the fast section.
    static let mask = TimedMark(
        mark: StillMark(shape: .mask(RecordingRedactionOCRTests.emailRect, .solid), color: RGBA(hex: 0x1C1C1E)),
        start: 20, end: 40)
    /// A box wholly inside the cut, which the output never plays.
    static let box = TimedMark(
        mark: StillMark(
            shape: .box(NormalizedRect(x: 0.6, y: 0.6, width: 0.2, height: 0.1)), color: RGBA(hex: 0x0A84FF)),
        start: 12, end: 15)

    @Test func theTimeMapPlaysTheKeptPartsInOrder() {
        let map = StudioTimeMap(edit: Self.edit, duration: Self.duration)
        #expect(map.outputDuration == 33)
        #expect(map.output(at: 2) == 0)
        #expect(map.output(at: 1.9) == nil)
        #expect(map.output(at: 15) == nil)
        #expect(map.output(at: 20) == 8)
        #expect(map.output(at: 35) == 20.5)
        #expect(map.output(at: 45) == 28)
        #expect(map.output(at: 50) == nil)
        #expect(map.source(at: 8) == 20)
        #expect(map.source(at: 20.5) == 35)
        #expect(map.outputSpans(from: 17, to: 45) == [TimeSpan(start: 8, end: 28)])
        #expect(map.outputSpans(from: 5, to: 25) == [TimeSpan(start: 3, end: 13)])
        #expect(map.outputSpans(from: 12, to: 15).isEmpty)
    }

    @Test func marksMoveOntoTheOutputClock() {
        let map = StudioTimeMap(edit: Self.edit, duration: Self.duration)
        let whole = TimedMark(mark: Self.mask.mark, start: 0)
        let annotations = RecordingAnnotations(
            video: RecordingRedactionOCRTests.video, marks: [Self.ink, Self.mask, Self.box, whole])
        let mapped = map.mapped(annotations).marks.map { [$0.start, $0.end ?? -1] }
        #expect(mapped == [[8, 28], [8, 23], [0, -1]])
    }

    /// A mark across a cut shows on both sides of the join, which meet in the output; one wholly inside the cut
    /// shows nowhere.
    @Test func aMarkAcrossACutShowsOnBothSidesOfTheJoin() {
        let map = StudioTimeMap(edit: StudioEdit(cuts: [TimeSpan(start: 10, end: 20)]), duration: Self.duration)
        let box = { (start: Double, end: Double) in TimedMark(mark: Self.box.mark, start: start, end: end) }
        let annotations = RecordingAnnotations(
            video: RecordingRedactionOCRTests.video, marks: [box(5, 25), box(12, 18), box(20, 21)])
        #expect(map.mapped(annotations).marks.map { [$0.start, $0.end] } == [[5, 15], [10, 11]])
    }

    /// export.mp4 plays the edit: 33 seconds, the email hidden from 8 to 23 s and the ink shown from 8 to 28 s, and
    /// recording.mp4 stays as it was.
    @Test func theExportPlaysTheEditWithEachMarkAtItsOutputTime() async throws {
        let folder = try RecordingRedactionOCRTests.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try await RecordingRedactionOCRTests.package(folder)
        let original = try Data(contentsOf: folder.appending(path: RecordingPackager.videoFile))
        try RecordingAnnotations(video: RecordingRedactionOCRTests.video, marks: [Self.ink, Self.mask, Self.box]).write(
            in: folder)
        var project = StudioProject(video: RecordingPackager.videoFile)
        project.commit(Self.edit, change: "Fixture edit")
        try project.write(in: folder)

        let export = try await RecordingExporter.export(folder: folder)
        let asset = AVURLAsset(url: export)
        #expect(abs(try await asset.load(.duration).seconds - 33) < 1.0 / 60)
        let sound = try #require(try await asset.loadTracks(withMediaType: .audio).first)
        #expect(abs(try await sound.load(.timeRange).end.seconds - 33) < 0.05)

        let frames = try await RecordingRedactionOCRTests.frames(of: export)
        // A frame every 60th of a second, the recording's frame rate; each is checked on both sides of every mark's
        // start and end, and every half second between.
        #expect(frames.count == 33 * 60)
        for (index, frame) in frames.enumerated() {
            #expect(abs(frame.time - Double(index) / 60) < 0.0005, "frame \(index) at \(frame.time) s")
            let nearEdge = [8.0, 23, 28].contains { abs(frame.time - $0) < 2.5 / 60 }
            guard nearEdge || index % 30 == 0 else { continue }
            let until = index + 1 < frames.count ? frames[index + 1].time : 33
            let masked = frame.time < 23 && until > 8
            let inked = frame.time < 28 && until > 8
            #expect(
                (try RecordingRedactionOCRTests.textPixels(Self.mask.mark.box, in: frame.image) == 0) == masked,
                "email at \(frame.time) s")
            #expect((try Self.redPixels(in: frame.image) > 50) == inked, "ink at \(frame.time) s")
            #expect(try Self.bluePixels(in: frame.image) == 0, "the box inside the cut shows at \(frame.time) s")
        }
        #expect(try Data(contentsOf: folder.appending(path: RecordingPackager.videoFile)) == original)
    }

    /// An edit back to none exports the recording as it is, with the sound copied untouched.
    @Test func undoingEveryEditExportsTheWholeRecording() async throws {
        let folder = try RecordingRedactionOCRTests.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try await RecordingRedactionOCRTests.package(folder)
        var project = StudioProject(video: RecordingPackager.videoFile)
        project.commit(Self.edit, change: "Fixture edit")
        project.undo()
        try project.write(in: folder)
        let export = try await RecordingExporter.export(folder: folder)
        #expect(abs(try await AVURLAsset(url: export).load(.duration).seconds - Self.duration) < 0.05)
    }

    /// Whether exporting `folder` is refused because its project.json cannot be used.
    static func exportRefusesProject(in folder: URL) async -> Bool {
        do {
            _ = try await RecordingExporter.export(folder: folder)
            return false
        } catch RecordingExporter.Failure.projectUnreadable {
            return true
        } catch {
            return false
        }
    }

    @Test func anUnreadableProjectIsNeverExported() async throws {
        let folder = try RecordingRedactionOCRTests.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        _ = try await RecordingRedactionOCRTests.package(folder)
        try Data(#"{"schema":"lucid.project","version":1}"#.utf8).write(
            to: folder.appending(path: StudioProject.fileName))
        #expect(await StudioEditTests.exportRefusesProject(in: folder))
        #expect(!FileManager.default.fileExists(atPath: folder.appending(path: RecordingExporter.exportFile).path))
    }

    static func redPixels(in image: CGImage) throws -> Int {
        try count(in: image) { $0.r > 200 && $0.g < 90 && $0.b < 90 }
    }

    static func bluePixels(in image: CGImage) throws -> Int {
        try count(in: image) { $0.b > 200 && $0.r < 60 && $0.g > 100 && $0.g < 160 }
    }

    static func count(in image: CGImage, where matches: (RGBA8) -> Bool) throws -> Int {
        let pixels = try #require(PixelBuffer(image))
        var count = 0
        for y in stride(from: 0, to: pixels.height, by: 2) {
            for x in stride(from: 0, to: pixels.width, by: 2) where matches(pixels.pixel(x: x, y: y)) { count += 1 }
        }
        return count
    }
}

/// project.json keeps every edit as a revision, reads back as written and refuses a file it cannot trust.
struct StudioProjectTests {
    static let date = Date(timeIntervalSince1970: 1_798_845_073)

    @Test func everyEditStaysARevisionThroughUndoAndRedo() throws {
        var project = StudioProject(video: "recording.mp4", made: Self.date)
        let cut = StudioEdit(cuts: [TimeSpan(start: 1, end: 2)])
        let trimmed = StudioEdit(trimStart: 0.5, cuts: cut.cuts)
        let fast = StudioEdit(speeds: [SpeedSpan(span: TimeSpan(start: 3, end: 4), rate: 4)])
        project.commit(cut, change: "Cut", at: Self.date)
        project.commit(trimmed, change: "Trim", at: Self.date)
        project.commit(trimmed, change: "Same again", at: Self.date)
        #expect(project.revisions.count == 3)
        project.undo()
        project.undo()
        #expect(project.current == 0 && !project.canUndo)
        project.undo()
        #expect(project.current == 0)
        project.redo()
        #expect(project.edit == cut)
        project.commit(fast, change: "Speed", at: Self.date)
        #expect(project.revisions.map(\.parent) == [nil, 0, 1, 1])
        #expect(!project.canRedo)
        project.undo()
        project.redo()
        #expect(project.edit == fast, "redo takes the newest revision made on this one")
        let read = try StudioProject.decode(project.encoded())
        #expect(read == project)
        #expect(try read.encoded() == project.encoded())
    }

    @Test(arguments: [
        #"{"schema":"lucid.project","version":2,"video":"recording.mp4","current":0,"revisions":[]}"#,
        #"{"schema":"lucid.annotations","version":1,"video":"recording.mp4","current":0,"revisions":[]}"#,
        #"{"schema":"lucid.project","version":1,"video":"recording.mp4","current":0,"revisions":[]}"#,
        #"{"schema":"lucid.project","version":1,"video":"recording.mp4","current":3,"revisions":[{"number":0,"made":"2027-01-01T10:00:00Z","change":"Recorded","edit":{"trimStart":0,"cuts":[],"speeds":[]}}]}"#,
        #"{"schema":"lucid.project","version":1,"video":"recording.mp4","current":0,"revisions":[{"number":0,"made":"2027-01-01T10:00:00Z","change":"Recorded","edit":{"trimStart":0,"cuts":[],"speeds":[]}},{"number":1,"parent":1,"made":"2027-01-01T10:00:00Z","change":"Loop","edit":{"trimStart":0,"cuts":[],"speeds":[]}}]}"#,
        #"{"schema":"lucid.project","version":1,"video":"recording.mp4","current":0,"revisions":[{"number":0,"made":"2027-01-01T10:00:00Z","change":"Recorded","edit":{"trimStart":0,"cuts":[{"start":3,"end":2}],"speeds":[]}}]}"#,
        #"{"schema":"lucid.project","version":1,"video":"recording.mp4","current":0,"revisions":[{"number":0,"made":"2027-01-01T10:00:00Z","change":"Recorded","edit":{"trimStart":0,"cuts":[{"start":1,"end":3},{"start":2,"end":4}],"speeds":[]}}]}"#,
        #"{"schema":"lucid.project","version":1,"video":"recording.mp4","current":0,"revisions":[{"number":0,"made":"2027-01-01T10:00:00Z","change":"Recorded","edit":{"trimStart":0,"cuts":[],"speeds":[{"start":1,"end":2,"rate":0.5}]}}]}"#,
        #"{"schema":"lucid.project","version":1,"video":"recording.mp4","current":0,"revisions":[{"number":0,"made":"2027-01-01T10:00:00Z","change":"Recorded","edit":{"trimStart":4,"trimEnd":2,"cuts":[],"speeds":[]}}]}"#,
        #"{"schema":"lucid.project","version":1,"video":"recording.mp4","current":0,"revisions":[{"number":0,"made":"2027-01-01T10:00:00Z","change":"Recorded","edit":{"trimStart":0,"cuts":[],"speeds":[],"zooms":[{"id":"3C53750E-7523-4D6B-9B02-FE342ABAD591","start":1,"end":3,"level":2,"focus":{"x":0.5,"y":0.5},"easing":"smooth","followsCursor":false},{"id":"3C53750E-7523-4D6B-9B02-FE342ABAD592","start":2,"end":4,"level":2,"focus":{"x":0.5,"y":0.5},"easing":"smooth","followsCursor":false}]}}]}"#,
        #"{"schema":"lucid.project","version":1,"video":"recording.mp4","current":0,"revisions":[{"number":0,"made":"2027-01-01T10:00:00Z","change":"Recorded","edit":{"trimStart":0,"cuts":[],"speeds":[],"zooms":[{"id":"3C53750E-7523-4D6B-9B02-FE342ABAD591","start":1,"end":3,"level":5,"focus":{"x":0.5,"y":0.5},"easing":"smooth","followsCursor":false}]}}]}"#,
        #"{"schema":"lucid.project","version":1,"video":"recording.mp4","current":0,"revisions":[{"number":0,"made":"2027-01-01T10:00:00Z","change":"Recorded","edit":{"trimStart":0,"cuts":[],"speeds":[],"zooms":[{"id":"3C53750E-7523-4D6B-9B02-FE342ABAD591","start":1,"end":3,"level":2,"focus":{"x":0.5,"y":0.5},"easing":"bounce","followsCursor":false}]}}]}"#,
        #"{"schema":"lucid.project","version":1,"video":"recording.mp4","current":0,"revisions":[{"number":0,"made":"2027-01-01T10:00:00Z","change":"Recorded","edit":{"trimStart":0,"cuts":[],"speeds":[],"crop":{"x":0.1,"y":0.1,"width":0.5,"height":0.3}}}]}"#,
    ])
    func aFileBreakingARuleIsRefused(_ json: String) {
        #expect(throws: DecodingError.self) { try StudioProject.decode(Data(json.utf8)) }
    }

    /// A cut or trim never leaves less than the shortest output.
    @Test func anEditLeavingAlmostNothingIsRefused() {
        #expect(StudioEdit.none.cutting(TimeSpan(start: 0, end: 10), duration: 10) == nil)
        #expect(StudioEdit.none.trimmingStart(to: 9.95, duration: 10) == nil)
        #expect(StudioEdit(trimStart: 2).trimmingEnd(to: 1, duration: 10) == nil)
        #expect(
            StudioEdit.none.cutting(TimeSpan(start: 1, end: 3), duration: 10)?.cutting(
                TimeSpan(start: 2, end: 5), duration: 10)?.cuts
                == [TimeSpan(start: 1, end: 5)])
        #expect(StudioEdit.none.trimmingEnd(to: 12, duration: 10)?.trimEnd == nil)
    }
}

/// The studio edits through the editor leave the recording's own files as they were and survive reopening.
@MainActor
@Suite(.serialized) struct StudioEditorTests {
    @Test func editsAreSavedAsRevisionsAndTheOriginalsNeverChange() async throws {
        let model = try await RecordingEditorTests.editor()
        let folder = model.recording.folder
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = [
            RecordingPackager.videoFile, RecordingPackager.audioFile, RecordingPackager.keyframesFile,
            RecordingManifest.fileName,
        ]
        let before = try files.map { try Data(contentsOf: folder.appending(path: $0)) }
        model.selection = TimeSpan(start: 10, end: 20)
        model.cutSelection()
        #expect(model.selection == nil)
        model.selection = TimeSpan(start: 30, end: 40)
        model.speedSelection(2)
        model.setTrim(start: 2)
        model.setTrim(end: 50)
        #expect(model.map.outputDuration == 33)
        model.undo()
        model.undo()
        #expect(model.edit.trimStart == 0 && model.canRedo)
        model.redo()
        #expect(model.edit.trimStart == 2)
        model.addMask(RecordingEditorTests.rect)
        #expect(model.marks.last?.revision == 3)

        let project = try #require(try StudioProject.read(in: folder))
        #expect(project.revisions.count == 5)
        #expect(project.revisions[0].made == model.recording.manifest.createdAt)
        #expect(project.current == 3)
        let reopened = RecordingEditorModel(recording: model.recording)
        #expect(reopened.edit == model.edit)
        #expect(reopened.map.outputDuration == model.map.outputDuration)
        #expect(try files.map { try Data(contentsOf: folder.appending(path: $0)) }.prefix(2) == before.prefix(2))
        #expect(try Data(contentsOf: folder.appending(path: RecordingManifest.fileName)) == before[3])
    }

    /// An edit makes an earlier export stale, so it is removed.
    @Test func anEditRemovesAnEarlierExport() async throws {
        let model = try await RecordingEditorTests.editor()
        defer { try? FileManager.default.removeItem(at: model.recording.folder) }
        await model.export()
        #expect(model.exported != nil)
        model.setTrim(start: 1)
        #expect(model.exported == nil)
        #expect(
            !FileManager.default.fileExists(
                atPath: model.recording.folder.appending(path: RecordingExporter.exportFile).path))
    }

    /// A project.json Lucid cannot read, or one whose edit leaves almost nothing of this recording, is left as it
    /// is, with editing and export off.
    @Test(arguments: [
        #"{"schema":"lucid.project"}"#,
        #"{"schema":"lucid.project","version":1,"video":"recording.mp4","current":0,"revisions":[{"number":0,"made":"2027-01-01T10:00:00Z","change":"Recorded","edit":{"trimStart":90,"cuts":[],"speeds":[]}}]}"#,
    ])
    func anUnreadableProjectTurnsEditingOff(_ json: String) async throws {
        let folder = try RecordingRedactionOCRTests.folder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let manifest = try await RecordingRedactionOCRTests.package(folder)
        let broken = Data(json.utf8)
        try broken.write(to: folder.appending(path: StudioProject.fileName))
        let model = RecordingEditorModel(recording: LibraryRecording(folder: folder, manifest: manifest))
        #expect(model.projectError != nil)
        #expect(!model.canEditTimeline && !model.canExport)
        model.setTrim(start: 5)
        #expect(try Data(contentsOf: folder.appending(path: StudioProject.fileName)) == broken)
        #expect(await StudioEditTests.exportRefusesProject(in: folder))
    }
}
