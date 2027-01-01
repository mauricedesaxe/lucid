import AVFoundation
import CoreMedia
import Foundation
import Testing

@testable import LucidKit

/// Part of the fixture's suite, so these recordings never compete with it for the encoder and disk.
extension RecordingFixtureTests {
    /// A recording that ends badly because Lucid quit keeps what reached the disk and is listed in
    /// the library.
    @Suite struct RecordingRecoveryTests {
        /// Bounded check of the rule: a recording cut short at any point, as a killed process leaves
        /// it, keeps every whole fragment that reached the disk before the cut and is listed in the
        /// library; a cut with no whole fragment leaves nothing behind. Bound: the fixture's file
        /// taken while recording, cut at every top-level box boundary and in the middle of every box.
        @Test func aRecordingCutAnywhereKeepsItsWholeFragments() async throws {
            let work = FileManager.default.temporaryDirectory.appending(path: "LucidCuts-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: work) }
            let recording = work.appending(path: "recording")
            try FileManager.default.createDirectory(at: recording, withIntermediateDirectories: true)

            // What a kill just before Stop leaves on disk: the file as it is at that moment.
            var snapshot: Data?
            _ = try await RecordingFixtureTests.record(
                into: recording,
                whileRecording: { host in
                    guard snapshot == nil, host >= RecordingFixtureTests.stopAt else { return }
                    try await Task.sleep(for: .milliseconds(500))
                    snapshot = try Data(contentsOf: recording.appending(path: RecordingPackager.videoFile))
                })
            let file = try #require(snapshot)
            let boxes = Self.wholeBoxes(in: file)
            print("snapshot: \(file.count) bytes, boxes \(boxes.map { "\($0.type)@\($0.end)" })")
            #expect(boxes.filter { $0.type == "moof" }.count >= 1)

            // The expected answer for a cut: what the file holds up to the last whole box before it.
            let boundaries = [0] + boxes.map(\.end)
            var cuts = Set(boundaries.filter { $0 > 0 })
            for (start, end) in zip(boundaries, boundaries.dropFirst()) { cuts.insert((start + end) / 2) }
            if file.count > boundaries.last! { cuts.insert(file.count) }
            let clean = work.appending(path: "clean", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: clean, withIntermediateDirectories: true)
            var wholeDuration: [Int: Double] = [:]
            for boundary in boundaries {
                let url = clean.appending(path: "\(boundary).mp4")
                try file.prefix(boundary).write(to: url)
                wholeDuration[boundary] = try await Self.videoDuration(url)
            }

            let library = RecordingLibrary(root: work.appending(path: "Library"))
            try FileManager.default.createDirectory(at: library.root, withIntermediateDirectories: true)
            for cut in cuts {
                let folder = library.root.appending(path: String(format: "Cut %08d", cut), directoryHint: .isDirectory)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                try RecordingFixtureTests.session.start(in: folder, reserving: 0)
                try file.prefix(cut).write(to: folder.appending(path: RecordingPackager.videoFile))
            }
            #expect(library.interruptedFolders().count == cuts.count)
            await RecordingRecovery.recover(library.interruptedFolders())

            #expect(library.interruptedFolders().isEmpty)
            let listed = Dictionary(
                uniqueKeysWithValues: library.recordings().map { ($0.folder.lastPathComponent, $0) })
            var kept = 0
            for cut in cuts.sorted() {
                let name = String(format: "Cut %08d", cut)
                let expected = wholeDuration[boundaries.last { $0 <= cut }!]!
                guard expected > 0 else {
                    #expect(
                        listed[name] == nil
                            && !FileManager.default.fileExists(atPath: library.root.appending(path: name).path),
                        "cut at \(cut) holds no whole fragment but was kept")
                    continue
                }
                guard let recording = listed[name] else {
                    Issue.record("cut at \(cut) holds \(expected) s but is not listed")
                    continue
                }
                kept += 1
                let duration = try await Self.videoDuration(recording.video)
                #expect(
                    duration >= expected - RecordingFixtureTests.frame,
                    "cut at \(cut): kept \(duration) s of \(expected) s")
                #expect(recording.manifest.stoppedEarly == RecordingRecovery.quitMessage)
                #expect(recording.manifest.video.fastStart, "cut at \(cut) is not fast start")
                #expect(
                    !FileManager.default.fileExists(
                        atPath: recording.folder.appending(path: RecordingSession.fileName).path))
            }
            print("\(cuts.count) cuts: \(kept) listed, \(cuts.count - kept) held no whole fragment")
            #expect(wholeDuration[boundaries.last!]! >= CMTimeGetSeconds(RecordingWriter.fragmentInterval))
        }

        /// Lucid quits while recording the camera, beside the screen or alone. camera.mp4 is kept
        /// too, made fast start and named in recording.json, and a camera-only recording, which has
        /// no pointer track, lists nothing as missing.
        @Test func aQuitKeepsTheCameraFile() async throws {
            let work = FileManager.default.temporaryDirectory.appending(path: "LucidCameraQuit-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: work) }
            let recording = work.appending(path: "recording")
            try FileManager.default.createDirectory(at: recording, withIntermediateDirectories: true)

            // What a kill just before Stop leaves on disk: both files as they are at that moment.
            var snapshot: (screen: Data, camera: Data)?
            _ = try await RecordingFixtureTests.record(
                into: recording, camera: true,
                whileRecording: { host in
                    guard snapshot == nil, host >= RecordingFixtureTests.stopAt else { return }
                    try await Task.sleep(for: .milliseconds(500))
                    snapshot = (
                        try Data(contentsOf: recording.appending(path: RecordingPackager.videoFile)),
                        try Data(contentsOf: recording.appending(path: RecordingPackager.cameraFile))
                    )
                })
            let files = try #require(snapshot)
            #expect(Self.wholeBoxes(in: files.camera).contains { $0.type == "moof" })

            let library = RecordingLibrary(root: work.appending(path: "Library"))
            let cameraOptions = RecordingWriter.Options(
                size: RecordingFixtureTests.cameraSize, frameRate: 30, systemAudio: false, microphone: false)
            let beside = try library.newRecordingFolder(at: Date(timeIntervalSince1970: 1_798_761_600))
            var session = RecordingFixtureTests.session
            session.camera = .init(device: "Fixture Camera", options: cameraOptions)
            try session.start(in: beside, reserving: 0)
            try files.screen.write(to: beside.appending(path: RecordingPackager.videoFile))
            try files.camera.write(to: beside.appending(path: RecordingPackager.cameraFile))
            let alone = try library.newRecordingFolder(at: Date(timeIntervalSince1970: 1_798_761_700))
            try RecordingSession(
                createdAt: Date(timeIntervalSince1970: 1_798_761_700),
                target: .init(kind: .camera, name: "Fixture Camera"),
                options: cameraOptions
            ).start(in: alone, reserving: 0)
            try files.camera.write(to: alone.appending(path: RecordingPackager.videoFile))

            #expect(await RecordingRecovery.recover(library.interruptedFolders()).count == 2)
            let listed = Dictionary(
                uniqueKeysWithValues: library.recordings().map { ($0.folder.lastPathComponent, $0.manifest) })
            let withCamera = try #require(listed[beside.lastPathComponent])
            let camera = try #require(withCamera.camera)
            #expect(camera.file == RecordingPackager.cameraFile && camera.device == "Fixture Camera")
            #expect(camera.fastStart && camera.frames == nil)
            let cameraKept = try await Self.videoDuration(beside.appending(path: RecordingPackager.cameraFile))
            print("camera.mp4 kept \(cameraKept) s")
            #expect(cameraKept >= CMTimeGetSeconds(RecordingWriter.fragmentInterval))
            #expect(
                withCamera.missing == [
                    "\(RecordingPackager.cursorFile): Lucid quit before the pointer track was saved."
                ])
            let cameraOnly = try #require(listed[alone.lastPathComponent])
            #expect(cameraOnly.target.kind == .camera && cameraOnly.video.fastStart && cameraOnly.missing.isEmpty)

            // camera.mp4 kept fragmented, as on a full disk, is made fast start at the next open once
            // there is room; the camera-only recording, already fast start, is left as it is.
            let cameraURL = beside.appending(path: RecordingPackager.cameraFile)
            let manifestURL = beside.appending(path: RecordingManifest.fileName)
            try files.camera.write(to: cameraURL)
            var fragmentedCamera = withCamera
            fragmentedCamera.camera?.fastStart = false
            try RecordingManifest.encoder().encode(fragmentedCamera).write(to: manifestURL)
            let untouched = [RecordingPackager.videoFile, RecordingManifest.fileName].map { alone.appending(path: $0) }
            let untouchedBefore = try untouched.map { try Self.contentAndDate($0) }
            await Task { @MainActor in await RecordingController(library: library).finishFastStart() }.value
            #expect(
                try untouched.map { try Self.contentAndDate($0) } == untouchedBefore,
                "a fast-start recording was rewritten")
            #expect(
                try RecordingManifest.decoder().decode(RecordingManifest.self, from: Data(contentsOf: manifestURL))
                    == withCamera)
            #expect(try MP4Boxes.isFastStart(cameraURL) && !MP4Boxes.isFragmented(cameraURL))
            for folder in [beside, alone] {
                for file in [
                    RecordingSession.fileName, RecordingSession.reserveFile, RecordingPackager.fastStartFile,
                    RecordingPackager.cameraFastStartFile,
                ] {
                    #expect(
                        !FileManager.default.fileExists(atPath: folder.appending(path: file).path),
                        "\(file) left behind")
                }
            }
        }

        // MARK: - Helpers

        /// Top-level boxes wholly inside `data`, stopping at the first one cut short.
        static func wholeBoxes(in data: Data) -> [(type: String, end: Int)] {
            let bytes = [UInt8](data)
            var offset = 0
            var boxes: [(String, Int)] = []
            while offset + 8 <= bytes.count {
                var size = bytes[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
                if size == 1, offset + 16 <= bytes.count {
                    size = bytes[offset + 8..<offset + 16].reduce(0) { $0 << 8 | Int($1) }
                }
                guard size >= 8, offset + size <= bytes.count else { break }
                boxes.append((String(decoding: bytes[offset + 4..<offset + 8], as: UTF8.self), offset + size))
                offset += size
            }
            return boxes
        }

        /// A file's bytes and when it was last written.
        struct Written: Equatable {
            var bytes: Data
            var date: Date?
        }

        static func contentAndDate(_ url: URL) throws -> Written {
            let date = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
            return Written(bytes: try Data(contentsOf: url), date: date)
        }

        /// Seconds of video the file plays; 0 when it does not open.
        static func videoDuration(_ url: URL) async throws -> Double {
            guard let track = try? await AVURLAsset(url: url).loadTracks(withMediaType: .video).first,
                let range = try? await track.load(.timeRange)
            else { return 0 }
            return range.duration.seconds
        }

        static func noise(width: Int, height: Int) throws -> CVPixelBuffer {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(
                nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &buffer)
            let pixels = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            defer { CVPixelBufferUnlockBaseAddress(pixels, []) }
            for plane in 0..<2 {
                arc4random_buf(
                    CVPixelBufferGetBaseAddressOfPlane(pixels, plane),
                    CVPixelBufferGetBytesPerRowOfPlane(pixels, plane) * CVPixelBufferGetHeightOfPlane(pixels, plane))
            }
            return pixels
        }
    }
}
