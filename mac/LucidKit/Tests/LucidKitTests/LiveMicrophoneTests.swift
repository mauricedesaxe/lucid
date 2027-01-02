#if DEBUG
    import AVFoundation
    import Foundation
    import Testing

    @testable import LucidKit

    /// Measures a real take made by a Debug build of Lucid with the microphone on while a 1 kHz test
    /// tone played out of the speakers: each audio track must hold the tone, and the microphone's
    /// tone must start in step with the system audio track, which holds the same tone digitally.
    ///
    /// The take is made inside Lucid, so Lucid's own Microphone and Screen Recording grants are what
    /// is exercised. Build the Debug app, start its executable directly from a shell with
    /// `LUCID_LIVE_MIC_TAKE=<folder> Lucid.app/Contents/MacOS/Lucid` (the take plays a tone out loud and
    /// records the main display, so run it only while nobody is working at the Mac; `open` would escape
    /// ci/quiet_mac.py), allow Microphone and Screen Recording when asked, then run `LUCID_LIVE_MIC=<folder> swift test --package-path mac/LucidKit --filter LiveMicrophoneTests`.
    /// A second take made with `LUCID_LIVE_MIC_TONE=0` before the executable, measured with LUCID_LIVE_MIC_QUIET=<folder>,
    /// must be refused: the tracks hear no tone.
    @Suite struct LiveMicrophoneTests {
        /// Speaker to air to microphone adds well under this.
        static let acousticLatency = 0.25

        @Test(.enabled(if: ProcessInfo.processInfo.environment["LUCID_LIVE_MIC"] != nil))
        func microphoneTrackHoldsTheTestSoundInStepWithSystemAudio() async throws {
            let folder = try Self.recordingFolder(ProcessInfo.processInfo.environment["LUCID_LIVE_MIC"])
            let manifest = try RecordingManifest.decoder().decode(
                RecordingManifest.self, from: Data(contentsOf: folder.appending(path: RecordingManifest.fileName)))
            #expect(manifest.audio?.tracks == [.systemAudio, .microphone])
            #expect(manifest.missing.isEmpty && manifest.stoppedEarly == nil)

            let asset = AVURLAsset(url: folder.appending(path: RecordingPackager.videoFile))
            let videoDuration = try await asset.load(.duration).seconds
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            try #require(tracks.count == 2)
            var onsets: [Double] = []
            for track in tracks {
                let length = try await track.load(.timeRange).duration.seconds
                #expect(
                    abs(length - videoDuration) < 0.1,
                    "audio track \(track.trackID) is \(length) s, video \(videoDuration) s")
                let heard = try Self.toneOnset(in: asset, track: track)
                print("track \(track.trackID): 1 kHz tone at \(String(describing: heard)) s, video \(videoDuration) s")
                onsets.append(try #require(heard, "audio track \(track.trackID) never heard the 1 kHz tone"))
            }
            let drift = onsets[1] - onsets[0]
            print("microphone minus system audio onset: \(drift) s")
            #expect(drift > -0.05 && drift < Self.acousticLatency)
        }

        /// The adverse take: no tone was played, so no track may be read as holding one.
        @Test(.enabled(if: ProcessInfo.processInfo.environment["LUCID_LIVE_MIC_QUIET"] != nil))
        func aTakeWithoutTheToneIsRefused() async throws {
            let folder = try Self.recordingFolder(ProcessInfo.processInfo.environment["LUCID_LIVE_MIC_QUIET"])
            let asset = AVURLAsset(url: folder.appending(path: RecordingPackager.videoFile))
            for track in try await asset.loadTracks(withMediaType: .audio) {
                #expect(
                    try Self.toneOnset(in: asset, track: track) == nil,
                    "track \(track.trackID) heard a tone nobody played")
            }
        }

        @Test func theFilterTellsTheToneFromSilenceAndOtherSounds() {
            func window(_ value: (Int) -> Double) -> ArraySlice<Float> {
                ArraySlice((0..<480).map { Float(value($0)) })
            }
            let tone = window { 0.5 * sin(2 * .pi * 1_000 * Double($0) / 48_000) }
            let other = window { 0.5 * sin(2 * .pi * 440 * Double($0) / 48_000) }
            let noise = window { _ in Double.random(in: -0.5...0.5) }
            #expect(Self.isTone(tone, rate: 48_000))
            #expect(!Self.isTone(other, rate: 48_000))
            #expect(!Self.isTone(noise, rate: 48_000))
            #expect(!Self.isTone(window { _ in 0 }, rate: 48_000))
        }

        static func recordingFolder(_ root: String?) throws -> URL {
            let root = URL(filePath: try #require(root))
            let taken = try JSONDecoder().decode(
                LiveMicrophoneTake.Result.self,
                from: Data(contentsOf: root.appending(path: LiveMicrophoneTake.resultFile)))
            return URL(filePath: try #require(taken.folder, "the take failed: \(taken.error ?? "no result")"))
        }

        /// First 10 ms window of the track whose energy at 1 kHz is that of a tone, or nil.
        static func toneOnset(in asset: AVURLAsset, track: AVAssetTrack) throws -> Double? {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(
                track: track,
                outputSettings: [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                    AVLinearPCMIsNonInterleaved: false, AVLinearPCMIsBigEndianKey: false,
                ])
            reader.add(output)
            reader.startReading()
            while let sample = output.copyNextSampleBuffer() {
                guard let description = sample.formatDescription?.audioStreamBasicDescription,
                    let block = sample.dataBuffer
                else { continue }
                let channels = Int(description.mChannelsPerFrame)
                let rate = description.mSampleRate
                let window = Int(rate / 100)
                let values = try block.dataBytes().withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
                let mono = stride(from: 0, to: values.count - channels + 1, by: channels).map { values[$0] }
                var frame = 0
                while frame + window <= mono.count {
                    if isTone(mono[frame..<(frame + window)], rate: rate) {
                        return sample.presentationTimeStamp.seconds + Double(frame) / rate
                    }
                    frame += window
                }
            }
            return nil
        }

        /// A Goertzel filter at 1 kHz: a tone puts most of its energy there and at a useful level;
        /// speech, a key press or a notification does not.
        static func isTone(_ window: ArraySlice<Float>, rate: Double) -> Bool {
            let coefficient = 2 * cos(2 * Double.pi * LiveMicrophoneTake.toneHz / rate)
            var previous = 0.0, older = 0.0, total = 0.0
            for value in window {
                let next = Double(value) + coefficient * previous - older
                older = previous
                previous = next
                total += Double(value) * Double(value)
            }
            let atTone = previous * previous + older * older - coefficient * previous * older
            // A pure tone of amplitude a gives atTone = (a * n / 2)^2 and total = a^2 * n / 2.
            let n = Double(window.count)
            let share = 2 * atTone / (n * max(total, 1e-12))
            return total / n > 1e-4 && share > 0.5
        }
    }
#endif
