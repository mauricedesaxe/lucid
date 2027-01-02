import Foundation

/// Reads the boxes of an MP4 or M4A file.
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
            guard let header = try handle.read(upToCount: 16), header.count >= 8 else {
                throw Failure.truncated(offset: offset)
            }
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

extension MP4Boxes {
    /// How to cut a file back to the samples that reached the disk: write `index` at `offset`, then
    /// end the file after it.
    struct Cut: Equatable {
        var offset: UInt64
        /// The first fragment's movie header rewritten to list only the samples on disk, padded to
        /// the size of the one it replaces when it can be; empty when the file just ends at `offset`.
        var index: [UInt8] = []
    }

    /// How to cut the file back to its samples on disk, or nil when every fragment holds all its
    /// samples. A fragment is whole when its index is in the file and every sample it lists lies
    /// inside a media data box (`mdat`) that reached the disk. A later fragment that is not whole is
    /// cut off at its index (`moof`). The first fragment is indexed by the movie header (`moov`),
    /// which every fragment needs, so that header is rewritten to list only the samples on disk.
    static func incompleteFragmentCut(in url: URL) throws -> Cut? {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        var media: [Range<UInt64>] = []
        var defaultSizes: [UInt32: UInt32] = [:]
        var offset: UInt64 = 0
        while offset + 8 <= length {
            try handle.seek(toOffset: offset)
            guard let header = try handle.read(upToCount: 16), header.count >= 8 else { break }
            let bytes = [UInt8](header)
            let type = String(decoding: bytes[4..<8], as: UTF8.self)
            var size = UInt64(Self.uint32(bytes, 0))
            var headerSize: UInt64 = 8
            if size == 1 {
                guard bytes.count == 16 else { return type == "moof" ? Cut(offset: offset) : nil }
                size = bytes[8..<16].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                headerSize = 16
            } else if size == 0 {
                size = length - offset
            }
            guard size >= headerSize else { return type == "moof" ? Cut(offset: offset) : nil }
            let end = offset + size
            /// The whole box, header included.
            func box() throws -> [UInt8] {
                try handle.seek(toOffset: offset)
                return [UInt8](try handle.read(upToCount: Int(size)) ?? Data())
            }
            switch type {
            case "mdat":
                media.append(offset + headerSize..<min(end, length))
            case "moov" where end <= length && size <= 1 << 26:
                let moov = try box()
                if let trimmed = Self.movie(moov, trimmedTo: media) {
                    let padding = moov.count - trimmed.count
                    return Cut(
                        offset: offset,
                        index: padding >= 8
                            ? trimmed + Self.box("free", Array(repeating: 0, count: padding - 8)) : trimmed)
                }
                defaultSizes = Self.trackDefaultSizes(moov: moov)
            case "moof":
                guard end <= length, size <= 1 << 24,
                    let runs = Self.sampleRuns(moof: try box(), at: offset, defaultSizes: defaultSizes),
                    runs.allSatisfy({ run in
                        media.contains { $0.lowerBound <= run.lowerBound && run.upperBound <= $0.upperBound }
                    })
                else { return Cut(offset: offset) }
            default:
                break
            }
            guard end <= length else { break }
            offset = end
        }
        return nil
    }

    /// Each track's default sample size, from the `trex` boxes in `moov`'s `mvex`.
    private static func trackDefaultSizes(moov: [UInt8]) -> [UInt32: UInt32] {
        var sizes: [UInt32: UInt32] = [:]
        for mvex in children(of: moov, in: 8..<moov.count) where mvex.type == "mvex" {
            for trex in children(of: moov, in: mvex.body) where trex.type == "trex" && trex.body.count >= 20 {
                sizes[uint32(moov, trex.body.lowerBound + 4)] = uint32(moov, trex.body.lowerBound + 16)
            }
        }
        return sizes
    }

    /// The byte ranges in the file of the sample runs a `moof` at `origin` lists, or nil when it
    /// cannot be read.
    private static func sampleRuns(moof: [UInt8], at origin: UInt64, defaultSizes: [UInt32: UInt32]) -> [Range<UInt64>]?
    {
        guard moof.count >= 8 else { return nil }
        var runs: [Range<UInt64>] = []
        var previousTrackEnd = origin
        for traf in children(of: moof, in: 8..<moof.count) where traf.type == "traf" {
            let boxes = children(of: moof, in: traf.body)
            guard let tfhd = boxes.first(where: { $0.type == "tfhd" }), tfhd.body.count >= 8 else { return nil }
            var reader = Reader(bytes: moof, range: tfhd.body)
            guard let flags = reader.flags(), let track = reader.uint32() else { return nil }
            var base = flags & 0x20000 != 0 ? origin : previousTrackEnd
            if flags & 0x1 != 0 {
                guard let value = reader.uint64() else { return nil }
                base = value
            }
            if flags & 0x2 != 0 { guard reader.skip(4) else { return nil } }
            if flags & 0x8 != 0 { guard reader.skip(4) else { return nil } }
            var defaultSize = defaultSizes[track] ?? 0
            if flags & 0x10 != 0 {
                guard let value = reader.uint32() else { return nil }
                defaultSize = value
            }
            var next = base
            for trun in boxes where trun.type == "trun" {
                var reader = Reader(bytes: moof, range: trun.body)
                guard let flags = reader.flags(), let count = reader.uint32() else { return nil }
                if flags & 0x1 != 0 {
                    guard let value = reader.uint32(),
                        let start = Int64(exactly: base).map({ $0 + Int64(Int32(bitPattern: value)) }),
                        start >= 0
                    else { return nil }
                    next = UInt64(start)
                }
                if flags & 0x4 != 0 { guard reader.skip(4) else { return nil } }
                // Each sample lists the fields its flags name, in this order: duration, size,
                // flags and composition offset.
                let fields = [0x100, 0x200, 0x400, 0x800].filter { flags & $0 != 0 }
                guard reader.range.count >= Int(count) * fields.count * 4 else { return nil }
                var bytes = UInt64(count) * UInt64(defaultSize)
                if flags & 0x200 != 0 {
                    let sizeField = fields.firstIndex(of: 0x200)!
                    bytes = (0..<Int(count)).reduce(0) { total, sample in
                        total
                            + UInt64(
                                Self.uint32(moof, reader.range.lowerBound + (sample * fields.count + sizeField) * 4))
                    }
                }
                guard next <= UInt64.max - bytes else { return nil }
                if bytes > 0 { runs.append(next..<next + bytes) }
                next += bytes
            }
            previousTrackEnd = next
        }
        return runs
    }

    /// The boxes directly inside `range` of `bytes`, with their contents' ranges.
    static func children(of bytes: [UInt8], in range: Range<Int>) -> [(type: String, body: Range<Int>)] {
        var boxes: [(String, Range<Int>)] = []
        var offset = range.lowerBound
        while offset + 8 <= range.upperBound {
            let size = Int(uint32(bytes, offset))
            guard size >= 8, offset + size <= range.upperBound else { break }
            boxes.append((String(decoding: bytes[offset + 4..<offset + 8], as: UTF8.self), offset + 8..<offset + size))
            offset += size
        }
        return boxes
    }

    static func uint32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        bytes[offset..<offset + 4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    }

    /// Reads big-endian fields from a box's contents, refusing to read past them.
    struct Reader {
        let bytes: [UInt8]
        var range: Range<Int>

        mutating func skip(_ count: Int) -> Bool {
            guard range.count >= count else { return false }
            range = range.lowerBound + count..<range.upperBound
            return true
        }

        mutating func uint32() -> UInt32? {
            guard range.count >= 4 else { return nil }
            defer { range = range.lowerBound + 4..<range.upperBound }
            return MP4Boxes.uint32(bytes, range.lowerBound)
        }

        mutating func uint64() -> UInt64? {
            guard let high = uint32(), let low = uint32() else { return nil }
            return UInt64(high) << 32 | UInt64(low)
        }

        /// A full box's version and flags, returning the flags.
        mutating func flags() -> UInt32? {
            uint32().map { $0 & 0xFF_FFFF }
        }
    }
}
