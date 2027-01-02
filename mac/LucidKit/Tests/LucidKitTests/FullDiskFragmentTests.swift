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
        // Noise, which does not compress, so each fragment's samples span many disk blocks.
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
        for frame in 0..<150 {
            let host = start + Double(frame) / 60
            writer.appendFrame(noise[frame % noise.count], at: CMTime(hostSeconds: host))
            while nextAudio <= host {
                writer.appendAudio(
                    try RecordingFixtureTests.audioBuffer(at: nextAudio, frames: 1024, channels: 2), to: .systemAudio)
                nextAudio += 1024 / 48_000
            }
            try await Task.sleep(for: .milliseconds(2))
        }
        // What the writer has on disk 2.5 s in: the file a full disk would have stopped.
        try await Task.sleep(for: .milliseconds(500))
        let file = try Data(contentsOf: url)
        _ = try await withCheckedThrowingContinuation { continuation in
            writer.finish(at: CMTime(hostSeconds: start + 2.5)) { continuation.resume(with: $0) }
        }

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

        // The writer patches the cut fragment's mdat to end at the misplaced moof, then opens the
        // next fragment's mdat, which runs until the disk is full: short of where the listed
        // samples end, so export fails, or past it, so export reads the wrong bytes as samples.
        func fullDiskFile(_ cut: Int, tail: Int) -> Data {
            var data = file.prefix(cut)
            withUnsafeBytes(of: UInt32(cut - wholeEnd).bigEndian) {
                data.replaceSubrange(wholeEnd..<wholeEnd + 4, with: $0)
            }
            let next = Data([0, 0, 0, 8] + Array("wide".utf8) + [0, 0, 0, 0] + Array("mdat".utf8))
            return data + moof + next + file[samplesStart..<samplesStart + tail]
        }
        let block = 4_096
        let cuts = Array(stride(from: (samplesStart / block + 1) * block, to: moofStart, by: block))
        let cases = cuts.flatMap { cut in [(cut, 1_000), (cut, moofStart - cut + 1_000)] }
        print(
            "last fragment's samples: bytes \(samplesStart)..<\(moofStart), \(cuts.count) block boundaries, \(cases.count) cases"
        )
        #expect(cuts.count >= 10)

        // Left as the writer leaves it, such a file fails to export.
        let broken = work.appending(path: "broken.mp4")
        try fullDiskFile(cuts[cuts.count / 2], tail: 1_000).write(to: broken)
        let export = try #require(
            AVAssetExportSession(asset: AVURLAsset(url: broken), presetName: AVAssetExportPresetPassthrough))
        await #expect(throws: (any Error).self) {
            try await export.export(to: work.appending(path: "copy.mp4"), as: .mp4)
        }

        let library = RecordingLibrary(root: work.appending(path: "Library"))
        try FileManager.default.createDirectory(at: library.root, withIntermediateDirectories: true)
        for (cut, tail) in cases {
            let folder = library.root.appending(path: "Cut \(cut) then \(tail)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try session.start(in: folder, reserving: 0)
            try fullDiskFile(cut, tail: tail).write(to: folder.appending(path: RecordingPackager.videoFile))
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
                try MP4Boxes.firstIncompleteFragment(in: url) == (whole ? nil : moof), "\(samples) samples of 100 bytes"
            )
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
