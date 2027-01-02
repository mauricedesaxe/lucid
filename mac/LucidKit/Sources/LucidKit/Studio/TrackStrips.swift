import AVFoundation
import CoreGraphics

/// What the timeline draws for each track, read once from the recording's files.
enum TrackStrips {
    /// `count` pictures of the video at `url`, evenly spread over `duration` seconds; empty when it cannot be read.
    static func thumbnails(of url: URL, duration: Double, count: Int, height: Double = 90) async -> [CGImage] {
        guard duration > 0, count > 0 else { return [] }
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: height * 4, height: height)
        generator.requestedTimeToleranceBefore = .positiveInfinity
        generator.requestedTimeToleranceAfter = .positiveInfinity
        let times = (0..<count).map {
            CMTime(seconds: (Double($0) + 0.5) * duration / Double(count), preferredTimescale: 600)
        }
        var images: [CGImage] = []
        for await result in generator.images(for: times) {
            if let image = try? result.image { images.append(image) }
        }
        return images
    }

    /// The loudest sample in each of `buckets` equal stretches of the sound at `url`, from 0 to 1; empty when the
    /// file has no sound or cannot be read.
    static func waveform(of url: URL, duration: Double, buckets: Int) async -> [Float] {
        let asset = AVURLAsset(url: url)
        guard duration > 0, buckets > 0, let track = try? await asset.loadTracks(withMediaType: .audio).first,
            let reader = try? AVAssetReader(asset: asset)
        else { return [] }
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsNonInterleaved: false, AVNumberOfChannelsKey: 1,
            ])
        reader.add(output)
        guard reader.startReading() else { return [] }
        var peaks = [Float](repeating: 0, count: buckets)
        while let sample = output.copyNextSampleBuffer() {
            guard let block = sample.dataBuffer else { continue }
            let start = sample.presentationTimeStamp.seconds
            let rate = sample.formatDescription?.audioStreamBasicDescription?.mSampleRate ?? 48_000
            var length = 0
            var pointer: UnsafeMutablePointer<CChar>?
            guard
                CMBlockBufferGetDataPointer(
                    block, atOffset: 0, lengthAtOffsetOut: &length, totalLengthOut: nil, dataPointerOut: &pointer)
                    == noErr,
                let pointer
            else { continue }
            pointer.withMemoryRebound(to: Float.self, capacity: length / 4) { floats in
                for index in 0..<length / 4 {
                    let bucket = Int((start + Double(index) / rate) / duration * Double(buckets))
                    guard peaks.indices.contains(bucket) else { continue }
                    peaks[bucket] = max(peaks[bucket], abs(floats[index]))
                }
            }
        }
        let loudest = peaks.max() ?? 0
        return loudest > 0 ? peaks.map { $0 / loudest } : peaks
    }
}
