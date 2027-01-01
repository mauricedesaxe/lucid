import Foundation

/// `recording.json`: what a recording folder holds and how its files line up.
public struct RecordingManifest: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    public static let fileName = "recording.json"

    public var version = RecordingManifest.currentVersion
    public var createdAt: Date
    public var target: Target
    /// Seconds of recording time, shared by every file below.
    public var duration: Double
    public var video: Video
    public var audio: Audio?
    public var keyframes: Keyframes?
    /// The pointer track; nil for a camera-only recording, which has no screen.
    public var cursor: String?
    /// The camera recorded beside the screen, on the same recording time. A camera-only
    /// recording has none: its camera is `video`, and `target.kind` is camera.
    public var camera: Camera?
    /// Frames captured, written and dropped; absent when Lucid quit before counting them.
    public var frames: FrameCounts?
    /// The pointer is left out of the picture; the studio draws it from `cursor.json`.
    public var pointerInVideo: Bool
    /// Why capture ended before the person stopped it, when it did; what was recorded is kept.
    public var stoppedEarly: String?
    /// Files that could not be made, each with the reason; they are left out above.
    public var missing: [String]

    public struct Target: Codable, Sendable, Equatable {
        public var kind: RecordingTarget.Kind
        public var name: String
    }

    public struct Video: Codable, Sendable, Equatable {
        public var file: String
        public var width: Int
        public var height: Int
        public var frameRate: Int
        public var codec: String
        public var fastStart: Bool
    }

    /// The camera's own file, silent: the microphone stays with the screen's sound.
    public struct Camera: Codable, Sendable, Equatable {
        public var file: String
        /// The camera's name, as macOS gives it.
        public var device: String
        public var width: Int
        public var height: Int
        public var frameRate: Int
        public var codec: String
        public var fastStart: Bool
        /// Absent when Lucid quit before counting them.
        public var frames: FrameCounts?
    }

    public struct Audio: Codable, Sendable, Equatable {
        /// The recording's audio tracks mixed into one file.
        public var file: String
        public var tracks: [MediaTrack]
    }

    /// A grid of still frames in one image: tile `i` sits at row `i / columns`, column
    /// `i % columns` and shows the picture at `times[i]`.
    public struct Keyframes: Codable, Sendable, Equatable {
        public var file: String
        public var columns: Int
        public var tileWidth: Int
        public var tileHeight: Int
        public var times: [Double]
    }

    public static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

extension RecordingManifest {
    /// True when recording.mp4, and camera.mp4 beside it, are saved fast start.
    public var isFastStart: Bool { video.fastStart && camera?.fastStart != false }
}
