import Foundation

/// Rewrites the movie header (`moov`) of a recording's first fragment to list only the samples
/// that reached the disk.
///
/// A fragmented recording's first fragment is indexed by the movie header itself, which follows
/// its samples. When the disk fills partway through them, AVFoundation still writes the header,
/// where the samples stopped, and it lists samples the file does not hold. Every export of such a
/// file fails with -11880 (Invalid sample cursor), even for a time range the disk does hold.
extension MP4Boxes {
    /// `moov` listing each track's samples only up to the first one that does not lie inside
    /// `media`, with each track's durations following the samples kept; nil when it lists no such
    /// sample, its tables cannot be read, or it does not index fragments (`mvex`), as a finished or
    /// fast-start movie, whose samples may follow it, does not.
    static func movie(_ moov: [UInt8], trimmedTo media: [Range<UInt64>]) -> [UInt8]? {
        let top = children(of: moov, in: 8..<moov.count)
        guard top.contains(where: { $0.type == "mvex" }), let mvhd = top.first(where: { $0.type == "mvhd" }),
            let movieScale = header(moov, mvhd.body)?.timescale
        else { return nil }
        var trimmed = false
        var body: [UInt8] = []
        for child in top {
            guard child.type == "trak" else {
                body += whole(moov, child.body)
                continue
            }
            guard let track = track(moov, child.body, movieScale: movieScale, media: media) else { return nil }
            trimmed = trimmed || track.trimmed
            body += track.bytes
        }
        return trimmed ? box("moov", body) : nil
    }

    /// The box with type `type` around `body`.
    static func box(_ type: String, _ body: [UInt8]) -> [UInt8] {
        bigEndian(UInt32(8 + body.count)) + Array(type.utf8) + body
    }

    private struct TrackTrim {
        var bytes: [UInt8]
        var trimmed: Bool
    }

    /// The `trak` whose contents are `range` of `moov`, trimmed to its samples inside `media`.
    private static func track(_ moov: [UInt8], _ range: Range<Int>, movieScale: UInt64, media: [Range<UInt64>])
        -> TrackTrim?
    {
        let parts = children(of: moov, in: range)
        guard let tkhd = parts.first(where: { $0.type == "tkhd" }), versioned(moov, tkhd.body, 20, 28) != nil,
            let mdia = parts.first(where: { $0.type == "mdia" })
        else { return nil }
        let mdiaParts = children(of: moov, in: mdia.body)
        guard let mdhd = mdiaParts.first(where: { $0.type == "mdhd" }),
            let mediaScale = header(moov, mdhd.body)?.timescale,
            mediaScale > 0, let minf = mdiaParts.first(where: { $0.type == "minf" }),
            let stbl = children(of: moov, in: minf.body).first(where: { $0.type == "stbl" })
        else { return nil }
        let tables = children(of: moov, in: stbl.body)
        guard let layout = SampleLayout(moov, tables, media: media) else { return nil }
        if layout.kept == layout.total {
            return TrackTrim(bytes: whole(moov, range), trimmed: false)
        }

        var stblBody: [UInt8] = []
        for table in tables {
            guard let trimmed = sampleTable(moov, table, layout) else { return nil }
            stblBody += trimmed
        }
        guard let mediaDuration = keptDuration(moov, tables, kept: layout.kept) else { return nil }
        var duration = mediaDuration * movieScale / mediaScale
        var edits: [UInt8] = []
        if let edts = parts.first(where: { $0.type == "edts" }) {
            guard
                let trimmed = editList(
                    moov, edts.body, mediaDuration: mediaDuration, mediaScale: mediaScale, movieScale: movieScale)
            else { return nil }
            duration = trimmed.duration
            edits = trimmed.bytes
        }
        let trakBody = parts.flatMap { part -> [UInt8] in
            switch part.type {
            case "tkhd": return withDuration(moov, part.body, duration, at: versioned(moov, part.body, 20, 28))
            case "edts": return edits
            case "mdia": return mediaBox(moov, mdiaParts, stbl: stblBody, duration: mediaDuration)
            default: return whole(moov, part.body)
            }
        }
        return TrackTrim(bytes: box("trak", trakBody), trimmed: true)
    }

    /// The `mdia` whose children are `parts`, with its duration `duration` and its sample table's
    /// contents `stbl`.
    private static func mediaBox(
        _ moov: [UInt8], _ parts: [(type: String, body: Range<Int>)], stbl: [UInt8], duration: UInt64
    ) -> [UInt8] {
        box(
            "mdia",
            parts.flatMap { inner -> [UInt8] in
                switch inner.type {
                case "mdhd":
                    return withDuration(moov, inner.body, duration, at: header(moov, inner.body)?.durationField)
                case "minf":
                    return box(
                        "minf",
                        children(of: moov, in: inner.body).flatMap { part in
                            part.type == "stbl" ? box("stbl", stbl) : whole(moov, part.body)
                        })
                default: return whole(moov, inner.body)
                }
            })
    }

    /// The media time the first `kept` samples span, from the time-to-sample table; 0 without one.
    private static func keptDuration(_ moov: [UInt8], _ tables: [(type: String, body: Range<Int>)], kept: Int)
        -> UInt64?
    {
        guard let stts = tables.last(where: { $0.type == "stts" }) else { return 0 }
        var reader = Reader(bytes: moov, range: stts.body)
        guard reader.skip(4), let entries = reader.entries(width: 2) else { return nil }
        return runs(entries, keeping: kept).reduce(0) { $0 + UInt64($1[0]) * UInt64($1[1]) }
    }

    /// The sample table box `table`, cut to the samples `layout` keeps; nil when it cannot be read.
    private static func sampleTable(_ moov: [UInt8], _ table: (type: String, body: Range<Int>), _ layout: SampleLayout)
        -> [UInt8]?
    {
        var reader = Reader(bytes: moov, range: table.body)
        guard let version = reader.uint32() else { return nil }
        switch table.type {
        case "stsd", "sgpd", "cslg": return whole(moov, table.body)
        case "stts", "ctts", "sbgp": return runTable(table.type, version, &reader, keeping: layout.kept)
        case "stss", "sdtp", "stsz": return sampleList(moov, table.type, version, &reader, keeping: layout.kept)
        case "stco", "co64", "stsc": return chunkTable(moov, table.type, version, &reader, layout)
        default:
            // A per-sample table this trim does not know would still list the samples cut.
            return nil
        }
    }

    /// A table of runs of samples (`stts`, `ctts` or `sbgp`) cut to the first `kept` samples.
    private static func runTable(_ type: String, _ version: UInt32, _ reader: inout Reader, keeping kept: Int)
        -> [UInt8]?
    {
        var head = bigEndian(version)
        if type == "sbgp" {
            // Its grouping type, then in version 1 that type's parameter.
            for _ in 0..<(version >> 24 == 0 ? 1 : 2) {
                guard let field = reader.uint32() else { return nil }
                head += bigEndian(field)
            }
        }
        guard let entries = reader.entries(width: 2) else { return nil }
        return box(type, head + list(runs(entries, keeping: kept)))
    }

    /// A table with an entry per sample or sync sample (`stss`, `sdtp` or `stsz`) cut to the
    /// first `kept` samples.
    private static func sampleList(
        _ moov: [UInt8], _ type: String, _ version: UInt32, _ reader: inout Reader, keeping kept: Int
    ) -> [UInt8]? {
        let full = bigEndian(version)
        switch type {
        case "stss":
            guard let entries = reader.entries(width: 1) else { return nil }
            return box("stss", full + list(entries.filter { Int($0[0]) <= kept }))
        case "sdtp":
            return box("sdtp", full + Array(reader.bytes[reader.range].prefix(kept)))
        default:
            guard let size = reader.uint32(), reader.skip(4) else { return nil }
            let sizes = size == 0 ? Array(reader.bytes[reader.range].prefix(kept * 4)) : []
            return box("stsz", full + bigEndian(size) + bigEndian(UInt32(kept)) + sizes)
        }
    }

    /// A chunk table (`stco`, `co64` or `stsc`) cut to the chunks holding the samples `layout`
    /// keeps, the last of them holding only those.
    private static func chunkTable(
        _ moov: [UInt8], _ type: String, _ version: UInt32, _ reader: inout Reader, _ layout: SampleLayout
    ) -> [UInt8]? {
        let full = bigEndian(version)
        guard type == "stsc" else {
            guard reader.skip(4) else { return nil }
            let width = type == "stco" ? 4 : 8
            let offsets = Array(moov[reader.range].prefix(layout.chunks * width))
            return box(type, full + bigEndian(UInt32(layout.chunks)) + offsets)
        }
        guard let entries = reader.entries(width: 3) else { return nil }
        var kept = entries.filter { Int($0[0]) <= layout.chunks }
        if let last = kept.last, layout.chunks > 0, Int(last[1]) != layout.lastChunkSamples {
            let entry = [UInt32(layout.chunks), UInt32(layout.lastChunkSamples), last[2]]
            if Int(last[0]) == layout.chunks { kept[kept.count - 1] = entry } else { kept.append(entry) }
        }
        return box("stsc", full + list(kept))
    }

    /// The `edts` whose contents are `range`, its edits ending where the media kept does, and
    /// their total duration in the movie's timescale; an empty result when no media is left.
    private static func editList(
        _ moov: [UInt8], _ range: Range<Int>, mediaDuration: UInt64, mediaScale: UInt64, movieScale: UInt64
    )
        -> (bytes: [UInt8], duration: UInt64)?
    {
        var body: [UInt8] = []
        var total: UInt64 = 0
        var mediaLeft = false
        for part in children(of: moov, in: range) {
            guard part.type == "elst" else {
                body += whole(moov, part.body)
                continue
            }
            var reader = Reader(bytes: moov, range: part.body)
            guard let version = reader.uint32(), let count = reader.uint32() else { return nil }
            let long = version >> 24 == 1
            var entries: [(segment: UInt64, time: Int64, rate: UInt32)] = []
            for _ in 0..<count {
                guard let segment = long ? reader.uint64() : reader.uint32().map(UInt64.init),
                    let time = long
                        ? reader.uint64().map({ Int64(bitPattern: $0) })
                        : reader.uint32().map({ Int64(Int32(bitPattern: $0)) }),
                    let rate = reader.uint32()
                else { return nil }
                if time < 0 {
                    entries.append((segment, time, rate))
                    continue
                }
                let available =
                    mediaDuration > UInt64(time) ? (mediaDuration - UInt64(time)) * movieScale / mediaScale : 0
                guard min(segment, available) > 0 else { continue }
                entries.append((min(segment, available), time, rate))
                mediaLeft = true
            }
            if !mediaLeft { entries = [] }
            total = entries.reduce(0) { $0 + $1.segment }
            var list = bigEndian(version) + bigEndian(UInt32(entries.count))
            for entry in entries {
                if long {
                    list += bigEndian64(entry.segment) + bigEndian64(UInt64(bitPattern: entry.time))
                } else {
                    list += bigEndian(UInt32(entry.segment)) + bigEndian(UInt32(bitPattern: Int32(entry.time)))
                }
                list += bigEndian(entry.rate)
            }
            body += box("elst", list)
        }
        return (mediaLeft ? box("edts", body) : [], total)
    }

    /// Where a track's samples lie and how many of them, from the first, lie inside `media`.
    private struct SampleLayout {
        var total: Int
        var kept = 0
        /// Chunks holding the samples kept, and how many of those samples the last one holds.
        var chunks = 0
        var lastChunkSamples = 0

        init?(_ moov: [UInt8], _ tables: [(type: String, body: Range<Int>)], media: [Range<UInt64>]) {
            guard let stsz = tables.first(where: { $0.type == "stsz" }),
                let stsc = tables.first(where: { $0.type == "stsc" }),
                let stco = tables.first(where: { $0.type == "stco" || $0.type == "co64" })
            else { return nil }
            var sizes = Reader(bytes: moov, range: stsz.body)
            guard sizes.skip(4), let fixed = sizes.uint32(), let count = sizes.uint32(),
                fixed != 0 || sizes.range.count >= Int(count) * 4
            else { return nil }
            var offsets = Reader(bytes: moov, range: stco.body)
            var chunkReader = Reader(bytes: moov, range: stsc.body)
            guard offsets.skip(4), let chunkCount = offsets.uint32(), chunkReader.skip(4),
                let runs = chunkReader.entries(width: 3)
            else { return nil }
            total = Int(count)
            var sample = 0
            var perChunk: [Int] = []
            chunks: for chunk in 1...max(1, Int(chunkCount)) where chunkCount > 0 {
                guard var position = stco.type == "stco" ? offsets.uint32().map(UInt64.init) : offsets.uint64() else {
                    return nil
                }
                let samples = Int(runs.last { Int($0[0]) <= chunk }?[1] ?? 0)
                perChunk.append(0)
                for _ in 0..<samples where sample < total {
                    let size = UInt64(fixed != 0 ? fixed : MP4Boxes.uint32(moov, sizes.range.lowerBound + sample * 4))
                    guard media.contains(where: { $0.lowerBound <= position && position + size <= $0.upperBound })
                    else { break chunks }
                    position += size
                    sample += 1
                    perChunk[perChunk.count - 1] += 1
                }
            }
            kept = sample
            if let last = perChunk.lastIndex(where: { $0 > 0 }) {
                chunks = last + 1
                lastChunkSamples = perChunk[last]
            }
        }
    }

    /// Run-length entries of sample counts and values, cut to cover the first `count` samples.
    private static func runs(_ entries: [[UInt32]], keeping count: Int) -> [[UInt32]] {
        var left = UInt32(count)
        return entries.compactMap { entry in
            let take = min(entry[0], left)
            left -= take
            return take > 0 ? [take] + entry.dropFirst() : nil
        }
    }

    /// An entry count and its entries.
    private static func list(_ entries: [[UInt32]]) -> [UInt8] {
        bigEndian(UInt32(entries.count)) + entries.flatMap { $0.flatMap(bigEndian) }
    }

    /// A movie or media header's timescale, and where its duration is and how wide.
    private static func header(_ bytes: [UInt8], _ body: Range<Int>) -> (timescale: UInt64, durationField: (Int, Int))?
    {
        guard let scale = versioned(bytes, body, 12, 20), let timescale = field(bytes, body, (scale.0, 4)),
            let duration = versioned(bytes, body, 16, 24)
        else { return nil }
        return (timescale, duration)
    }

    /// Where a field is in a full box, at `short` and 4 bytes wide in version 0, at `long` and 8
    /// bytes wide in version 1.
    private static func versioned(_ bytes: [UInt8], _ body: Range<Int>, _ short: Int, _ long: Int) -> (Int, Int)? {
        guard let version = body.isEmpty ? nil : bytes[body.lowerBound], version <= 1 else { return nil }
        let place = version == 0 ? (short, 4) : (long, 8)
        return body.count >= place.0 + place.1 ? place : nil
    }

    private static func field(_ bytes: [UInt8], _ body: Range<Int>, _ place: (Int, Int)) -> UInt64? {
        guard body.count >= place.0 + place.1 else { return nil }
        return bytes[body.lowerBound + place.0..<body.lowerBound + place.0 + place.1].reduce(0) { $0 << 8 | UInt64($1) }
    }

    /// The box whose contents are `body`, with `value` written at `place`.
    private static func withDuration(_ bytes: [UInt8], _ body: Range<Int>, _ value: UInt64, at place: (Int, Int)?)
        -> [UInt8]
    {
        var copy = whole(bytes, body)
        guard let place else { return copy }
        let value = place.1 == 4 ? UInt64(UInt32(clamping: value)) : value
        for index in 0..<place.1 {
            copy[8 + place.0 + index] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(place.1 - 1 - index)))
        }
        return copy
    }

    /// The box whose contents are `body`, header included.
    private static func whole(_ bytes: [UInt8], _ body: Range<Int>) -> [UInt8] {
        Array(bytes[body.lowerBound - 8..<body.upperBound])
    }

    private static func bigEndian(_ value: UInt32) -> [UInt8] {
        withUnsafeBytes(of: value.bigEndian, Array.init)
    }

    private static func bigEndian64(_ value: UInt64) -> [UInt8] {
        withUnsafeBytes(of: value.bigEndian, Array.init)
    }
}

extension MP4Boxes.Reader {
    /// An entry count, then that many entries of `width` 32-bit fields each.
    mutating func entries(width: Int) -> [[UInt32]]? {
        guard let count = uint32(), range.count >= Int(count) * width * 4 else { return nil }
        let fields = (0..<Int(count) * width).compactMap { _ in uint32() }
        return stride(from: 0, to: fields.count, by: width).map { Array(fields[$0..<$0 + width]) }
    }
}
