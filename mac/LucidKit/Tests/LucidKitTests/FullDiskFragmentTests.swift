import AVFoundation
import CoreMedia
import Foundation
import Testing

@testable import LucidKit

extension RecordingFixtureTests.RecordingRecoveryTests {
    /// Bounded check of the rule: whichever disk block a full disk stops a fragment's samples at,
    /// the recording keeps every whole fragment before it, with its audio, and every export reads
    /// it. A full disk leaves the fragment's index (moof) written where its samples stopped, at
    /// the start of a disk block, so it lists samples the file does not hold. Bound: a noise
    /// recording's file taken while recording, its last fragment's samples stopped at every 4 KB
    /// block boundary inside them, with the disk full before or after where they would end.
    @Test func aFullDiskMidFragmentKeepsItsWholeFragments() async throws {
        let work = FileManager.default.temporaryDirectory.appending(path: "LucidMidFragment-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let (file, session) = try await Self.noiseRecording(frames: 150, in: work)

        // The last fragment: its samples in an mdat, then its moof.
        let boxes = Self.wholeBoxes(in: file)
        let last = try #require(boxes.lastIndex { $0.type == "moof" })
        #expect(boxes[last - 1].type == "mdat")
        let wholeEnd = boxes[last - 2].end
        let samplesStart = wholeEnd + 8
        let moofStart = boxes[last - 1].end
        let moof = file[moofStart..<boxes[last].end]
        let whole = work.appending(path: "whole.mp4")
        try file.prefix(wholeEnd).write(to: whole)
        let expected = try await Self.videoDuration(whole)
        #expect(expected >= CMTimeGetSeconds(RecordingWriter.fragmentInterval))

        // Short of where the listed samples end, export fails; past it, export reads the wrong
        // bytes as samples.
        func fullDiskFile(_ cut: Int, tail: Int) -> Data {
            Self.fullDiskFile(file, mdatStart: wholeEnd, index: moof, cut: cut, tail: tail)
        }
        let block = 4_096
        let cuts = Array(stride(from: (samplesStart / block + 1) * block, to: moofStart, by: block))
        let cases = cuts.flatMap { cut in [(cut, 1_000), (cut, moofStart - cut + 1_000)] }
        print(
            "last fragment's samples: bytes \(samplesStart)..<\(moofStart), \(cuts.count) block boundaries, \(cases.count) cases"
        )
        #expect(cuts.count >= 10)
        try await Self.expectExportFails(fullDiskFile(cuts[cuts.count / 2], tail: 1_000), in: work)

        let library = RecordingLibrary(root: work.appending(path: "Library"))
        for (cut, tail) in cases {
            try Self.interruptedFolder(
                "Cut \(cut) then \(tail)", in: library, session: session, video: fullDiskFile(cut, tail: tail))
        }
        #expect(await RecordingRecovery.recover(library.interruptedFolders()).count == cases.count)
        for recording in library.recordings() {
            let name = recording.folder.lastPathComponent
            let duration = try await Self.videoDuration(recording.video)
            #expect(
                abs(duration - expected) < RecordingFixtureTests.frame, "\(name): kept \(duration) s of \(expected) s")
            #expect(abs(recording.manifest.duration - duration) < 0.001, "\(name)")
            #expect(recording.manifest.audio != nil, "\(name): \(recording.manifest.missing)")
            #expect(recording.manifest.video.fastStart, "\(name) is not fast start: \(recording.manifest.missing)")
            #expect(
                recording.manifest.missing == [
                    "\(RecordingPackager.cursorFile): Lucid quit before the pointer track was saved."
                ])
        }
    }
}

extension RecordingFixtureTests.RecordingRecoveryTests {
    /// Bounded check of the rule: whichever disk block a full disk stops the first fragment's
    /// samples at, the recording keeps every video frame that reached the disk, with its audio, and
    /// every export reads it; with no frame on disk, nothing is left behind. The first fragment's
    /// index is the movie header (moov), which a full disk leaves written where its samples stopped.
    /// Bound: a noise recording's file taken while recording, its first fragment's samples stopped
    /// at every 4 KB block boundary inside them, with the disk full before or after where they
    /// would end.
    @Test func aFullDiskInTheFirstFragmentKeepsItsFramesOnDisk() async throws {
        let work = FileManager.default.temporaryDirectory.appending(path: "LucidFirstFragment-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let (file, session) = try await Self.noiseRecording(frames: 90, in: work)
        // The first fragment: its samples, then its moov.
        let boxes = Self.wholeBoxes(in: file)
        #expect(boxes.prefix(3).map(\.type) == ["ftyp", "mdat", "moov"], "\(boxes)")
        let mdatStart = boxes[0].end
        let samplesStart = mdatStart + 8
        let moovStart = boxes[1].end
        let moov = file[moovStart..<boxes[2].end]

        // As for a later fragment's moof: the mdat is patched to end at the misplaced moov.
        func fullDiskFile(_ cut: Int, tail: Int) -> Data {
            Self.fullDiskFile(file, mdatStart: mdatStart, index: moov, cut: cut, tail: tail)
        }
        let block = 4_096
        let cuts = Array(stride(from: (samplesStart / block + 1) * block, to: moovStart, by: block))
        let cases = cuts.flatMap { cut in [(cut, 1_000), (cut, moovStart - cut + 1_000)] }
        print(
            "first fragment's samples: bytes \(samplesStart)..<\(moovStart), \(cuts.count) block boundaries, \(cases.count) cases"
        )
        #expect(cuts.count >= 10)

        // What each file holds, as AVFoundation reads its moov: the frames and audio samples whose
        // bytes lie before the cut, and the time the first frame that does not starts at.
        let library = RecordingLibrary(root: work.appending(path: "Library"))
        var expected: [String: (frames: Int, audio: Int, video: Double)] = [:]
        for (cut, tail) in cases {
            let name = "Cut \(cut) then \(tail)"
            let folder = try Self.interruptedFolder(
                name, in: library, session: session, video: fullDiskFile(cut, tail: tail))
            let onDisk = try await Self.samplesOnDisk(
                folder.appending(path: RecordingPackager.videoFile), inside: samplesStart..<cut)
            let frames = try #require(onDisk[.video])
            expected[name] = (frames.count, onDisk[.audio]?.count ?? 0, frames.end)
        }
        try await Self.expectExportFails(fullDiskFile(cuts[cuts.count / 2], tail: 1_000), in: work)

        let recovered = await RecordingRecovery.recover(library.interruptedFolders())
        let kept = expected.filter { $0.value.frames > 0 }
        #expect(Set(recovered.map(\.lastPathComponent)) == Set(kept.keys))
        #expect(library.interruptedFolders().isEmpty)
        print("\(kept.count) cases keep frames, \(kept.values.filter { $0.audio > 0 }.count) of them audio")
        #expect(kept.count > cases.count / 2)
        for recording in library.recordings() {
            let name = recording.folder.lastPathComponent
            let want = try #require(expected[name])
            let duration = try await Self.videoDuration(recording.video)
            #expect(abs(duration - want.video) < 0.001, "\(name): kept \(duration) s of video, \(want.video) s on disk")
            #expect(
                abs(recording.manifest.duration - (try await AVURLAsset(url: recording.video).load(.duration).seconds))
                    < 0.001)
            #expect(recording.manifest.video.fastStart, "\(name) is not fast start: \(recording.manifest.missing)")
            #expect(
                (recording.manifest.audio != nil) == (want.audio > 0), "\(name): \(want.audio) audio samples on disk")
            #expect(
                recording.manifest.missing == [
                    "\(RecordingPackager.cursorFile): Lucid quit before the pointer track was saved."
                ])
        }
    }
}

extension RecordingFixtureTests.RecordingRecoveryTests {
    /// A 192x108 noise recording with system audio, `frames` frames at 60 fps, as the writer has
    /// it on disk half a second after its last frame, taken while recording, and the session it
    /// belongs to. Noise does not compress, so each fragment's samples span many disk blocks.
    static func noiseRecording(frames: Int, in work: URL) async throws -> (file: Data, session: RecordingSession) {
        let options = RecordingWriter.Options(
            size: CaptureSize(width: 192, height: 108), frameRate: 60, systemAudio: true, microphone: false)
        let session = RecordingSession(
            createdAt: Date(), target: .init(kind: .display, name: "Full disk"), options: options)
        let url = work.appending(path: RecordingPackager.videoFile)
        let writer = try RecordingWriter(url: url, options: options)
        let noise = try (0..<6).map { _ in try Self.noise(width: 192, height: 108) }
        let start = 1_000.0
        try writer.begin(at: CMTime(hostSeconds: start))
        var nextAudio = start
        for frame in 0..<frames {
            let host = start + Double(frame) / 60
            writer.appendFrame(noise[frame % noise.count], at: CMTime(hostSeconds: host))
            while nextAudio <= host {
                writer.appendAudio(
                    try RecordingFixtureTests.audioBuffer(at: nextAudio, frames: 1024, channels: 2), to: .systemAudio)
                nextAudio += 1024 / 48_000
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        try await Task.sleep(for: .milliseconds(500))
        let file = try Data(contentsOf: url)
        _ = try await withCheckedThrowingContinuation { continuation in
            writer.finish(at: CMTime(hostSeconds: start + Double(frames) / 60)) { continuation.resume(with: $0) }
        }
        return (file, session)
    }

    /// `file` as a full disk leaves it when the fragment whose mdat starts at `mdatStart` stops at
    /// `cut`, a disk block boundary: the writer patches that mdat to end there and writes the
    /// fragment's index, `index`, then opens the next fragment's mdat, which runs `tail` bytes until
    /// the disk is full.
    static func fullDiskFile(_ file: Data, mdatStart: Int, index: Data, cut: Int, tail: Int) -> Data {
        var data = file.prefix(cut)
        withUnsafeBytes(of: UInt32(cut - mdatStart).bigEndian) {
            data.replaceSubrange(mdatStart..<mdatStart + 4, with: $0)
        }
        let next = Data([0, 0, 0, 8] + Array("wide".utf8) + [0, 0, 0, 0] + Array("mdat".utf8))
        return data + index + next + file[mdatStart + 8..<mdatStart + 8 + tail]
    }

    /// Left as the writer leaves it, a full-disk file fails to export.
    static func expectExportFails(_ file: Data, in work: URL) async throws {
        let broken = work.appending(path: "broken.mp4")
        try file.write(to: broken)
        let export = try #require(
            AVAssetExportSession(asset: AVURLAsset(url: broken), presetName: AVAssetExportPresetPassthrough))
        await #expect(throws: (any Error).self) {
            try await export.export(to: work.appending(path: "copy.mp4"), as: .mp4)
        }
    }

    /// A recording folder named `name` in `library` that Lucid quit while recording `video` into.
    @discardableResult static func interruptedFolder(
        _ name: String, in library: RecordingLibrary, session: RecordingSession, video: Data
    ) throws -> URL {
        let folder = library.root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try session.start(in: folder, reserving: 0)
        try video.write(to: folder.appending(path: RecordingPackager.videoFile))
        return folder
    }

    /// For each track of `video`, how many of its samples from the first in decode order lie
    /// inside the bytes `samples`, and the time the first that does not starts at.
    static func samplesOnDisk(_ video: URL, inside samples: Range<Int>) async throws
        -> [AVMediaType: (count: Int, end: Double)]
    {
        var onDisk: [AVMediaType: (count: Int, end: Double)] = [:]
        for track in try await AVURLAsset(url: video).load(.tracks) {
            let cursor = try #require(track.makeSampleCursorAtFirstSampleInDecodeOrder())
            var count = 0
            var end = try await track.load(.timeRange).end.seconds
            repeat {
                let range = cursor.currentSampleStorageRange
                guard range.offset >= samples.lowerBound, range.offset + range.length <= samples.upperBound else {
                    end = cursor.presentationTimeStamp.seconds
                    break
                }
                count += 1
            } while cursor.stepInDecodeOrder(byCount: 1) == 1
            onDisk[track.mediaType] = (count, end)
        }
        return onDisk
    }
}

extension RecordingFixtureTests.RecordingRecoveryTests {
    /// Lucid can quit, or fail to write recording.json on a full disk, after a recording's videos
    /// were made fast start: their movie header then comes before their samples. Recovery keeps both
    /// files as they are and lists the recording.
    @Test func recoveryKeepsVideosAlreadyFastStart() async throws {
        let work = FileManager.default.temporaryDirectory.appending(path: "LucidFastStart-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: work) }
        let library = RecordingLibrary(root: work.appending(path: "Library"))
        let folder = library.root.appending(path: "Already fast start", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fixture = try #require(
            Bundle.module.url(
                forResource: "window-export-csv-recording", withExtension: "mp4", subdirectory: "Fixtures"))
        let original = try Data(contentsOf: fixture)
        #expect(try MP4Boxes.topLevel(of: fixture).prefix(2) == ["ftyp", "moov"])
        let options = RecordingWriter.Options(
            size: CaptureSize(width: 192, height: 108), frameRate: 60, systemAudio: true, microphone: false)
        var session = RecordingSession(
            createdAt: Date(), target: .init(kind: .display, name: "Fast start"), options: options)
        session.camera = .init(device: "Fixture Camera", options: options)
        try session.start(in: folder, reserving: 0)
        for file in [RecordingPackager.videoFile, RecordingPackager.cameraFile] {
            try original.write(to: folder.appending(path: file))
        }

        #expect(
            await RecordingRecovery.recover(library.interruptedFolders()).map(\.lastPathComponent) == [
                folder.lastPathComponent
            ])
        for file in [RecordingPackager.videoFile, RecordingPackager.cameraFile] {
            #expect(try Data(contentsOf: folder.appending(path: file)) == original, "\(file) changed")
        }
        let recording = try #require(library.recordings().first)
        #expect(recording.manifest.video.fastStart && recording.manifest.camera?.fastStart == true)
    }
}

/// How a fragment's samples are measured when its runs list no sizes of their own.
@Suite struct IncompleteFragmentTests {
    /// A fragment whose runs take the track's default sample size from `trex` is cut when its
    /// samples run past its media data, and kept when they fit.
    @Test func trackDefaultSizesMeasureTheFragment() throws {
        let work = FileManager.default.temporaryDirectory.appending(path: "LucidTrex-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        for (samples, whole) in [(10, true), (11, false)] {
            let url = work.appending(path: "\(samples).mp4")
            let (file, moof) = Self.file(samples: samples, defaultSize: 100, media: 1_000)
            try file.write(to: url)
            #expect(
                try MP4Boxes.incompleteFragmentCut(in: url) == (whole ? nil : .init(offset: moof)),
                "\(samples) samples of 100 bytes")
        }
    }

    /// ftyp, an mdat of `media` bytes, a moov whose trex gives track 1 `defaultSize`, then a moof
    /// listing `samples` samples of track 1 from the mdat's first byte, with no sizes of their own.
    static func file(samples: Int, defaultSize: UInt32, media: Int) -> (Data, UInt64) {
        func box(_ type: String, _ body: [UInt8]) -> [UInt8] {
            uint32(UInt32(8 + body.count)) + Array(type.utf8) + body
        }
        func uint32(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.bigEndian, Array.init) }
        let ftyp = box("ftyp", Array("isom".utf8) + uint32(0))
        let mdat = box("mdat", [UInt8](repeating: 0, count: media))
        let trex = box("trex", uint32(0) + uint32(1) + uint32(1) + uint32(0) + uint32(defaultSize) + uint32(0))
        let moov = box("moov", box("mvhd", [UInt8](repeating: 0, count: 100)) + box("mvex", trex))
        let base = UInt64(ftyp.count + 8)
        let tfhd = box(
            "tfhd", uint32(0x1) + uint32(1) + uint32(UInt32(base >> 32)) + uint32(UInt32(base & 0xFFFF_FFFF)))
        let trun = box("trun", uint32(0) + uint32(UInt32(samples)))
        let moof = box("moof", box("mfhd", uint32(0) + uint32(1)) + box("traf", tfhd + trun))
        return (Data(ftyp + mdat + moov + moof), UInt64(ftyp.count + mdat.count + moov.count))
    }
}
