import Foundation

/// Reads the top-level box types of an MP4 or M4A file, in file order.
public enum MP4Boxes {
    public enum Failure: Error, Equatable, LocalizedError {
        case truncated(offset: UInt64)

        public var errorDescription: String? {
            switch self {
            case .truncated(let offset): "The saved video is cut short at byte \(offset)."
            }
        }
    }

    /// The top-level box types in file order; throws when the last box runs past the end of the file.
    public static func topLevel(of url: URL) throws -> [String] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        var offset: UInt64 = 0
        var types: [String] = []
        while offset < length {
            try handle.seek(toOffset: offset)
            guard let header = try handle.read(upToCount: 16), header.count >= 8 else { throw Failure.truncated(offset: offset) }
            let bytes = [UInt8](header)
            var size = bytes[0..<4].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            types.append(String(decoding: bytes[4..<8], as: UTF8.self))
            if size == 1 {
                guard bytes.count == 16 else { throw Failure.truncated(offset: offset) }
                size = bytes[8..<16].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            } else if size == 0 {
                size = length - offset
            }
            guard size >= 8, offset + size <= length else { throw Failure.truncated(offset: offset) }
            offset += size
        }
        return types
    }

    /// True when the movie header comes before the media data, so playback can start while the
    /// rest of the file is still downloading.
    public static func isFastStart(_ url: URL) throws -> Bool {
        let types = try topLevel(of: url)
        guard let moov = types.firstIndex(of: "moov") else { return false }
        return types.firstIndex(of: "mdat").map { moov < $0 } ?? true
    }

    /// True while the file is still a fragmented movie, as a recording cut short leaves it.
    public static func isFragmented(_ url: URL) throws -> Bool {
        try topLevel(of: url).contains("moof")
    }
}
