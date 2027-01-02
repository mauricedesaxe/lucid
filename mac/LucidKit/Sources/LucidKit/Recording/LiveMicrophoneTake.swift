#if DEBUG
    import AVFoundation
    import CoreGraphics
    import Foundation

    /// Makes one short take of the main display with the microphone and system audio on, playing a
    /// 1 kHz test tone out of the speakers unless told not to. Debug builds of Lucid run it at launch
    /// when LUCID_LIVE_MIC_TAKE names a folder, so the take runs in Lucid and Lucid's own Microphone
    /// and Screen Recording grants are what is exercised; the live microphone test then measures
    /// it. LUCID_LIVE_MIC_TONE=0 leaves the tone out, for the take a silent microphone must fail.
    /// It writes take.json into the folder, naming the recording's folder or what went wrong.
    /// The take is audible and records the main display, so it refuses to run when LUCID_QUIET=1,
    /// which ci/quiet_mac.py sets; start Lucid's executable directly from the shell, never with `open`,
    /// which drops the variable and escapes the wrapper.
    public enum LiveMicrophoneTake {
        public static let environmentKey = "LUCID_LIVE_MIC_TAKE"
        public static let toneKey = "LUCID_LIVE_MIC_TONE"
        public static let resultFile = "take.json"
        public static let toneHz = 1_000.0

        public struct Result: Codable, Sendable {
            public var folder: String?
            public var error: String?
        }

        @MainActor public static func run(into root: URL, playTone: Bool) async {
            var result = Result()
            do {
                // A muted run (ci/quiet_mac.py) must stay silent and off the owner's screen: refuse before recording anything.
                if ProcessInfo.processInfo.environment["LUCID_QUIET"] == "1" { throw Failure.refusedInQuietRun }
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                let tone = root.appending(path: "tone.wav")
                try writeTone(to: tone)
                let controller = RecordingController(library: RecordingLibrary(root: root.appending(path: "library")))
                // start returns once the countdown is over and the recording has begun, or has failed.
                await controller.start(.display(CGMainDisplayID()), settings: RecordingSettings())
                guard controller.phase == .recording else { throw Failure.notRecording("\(controller.phase)") }
                try await Task.sleep(for: .seconds(1))
                if playTone { try await play(tone) }
                try await Task.sleep(for: .seconds(1))
                await controller.stop()
                guard case .finished(let folder) = controller.phase else {
                    throw Failure.notRecording("\(controller.phase)")
                }
                result.folder = folder.path
            } catch {
                result.error = "\(error)"
            }
            try? JSONEncoder().encode(result).write(to: root.appending(path: resultFile))
        }

        enum Failure: Error { case notRecording(String), refusedInQuietRun }

        private static func play(_ tone: URL) async throws {
            let player = Process()
            player.executableURL = URL(filePath: "/usr/bin/afplay")
            player.arguments = [tone.path]
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
                player.terminationHandler = { _ in done.resume() }
                do { try player.run() } catch { done.resume(throwing: error) }
            }
        }

        static func writeTone(to url: URL) throws {
            let rate = 48_000.0
            guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
                let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate * 0.4))
            else { throw Failure.notRecording("no tone buffer") }
            buffer.frameLength = buffer.frameCapacity
            for index in 0..<Int(buffer.frameLength) {
                buffer.floatChannelData![0][index] = Float(0.8 * sin(2 * .pi * toneHz * Double(index) / rate))
            }
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        }
    }
#endif
