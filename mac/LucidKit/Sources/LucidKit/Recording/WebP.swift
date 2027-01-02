import CoreGraphics
import Foundation
import libwebp

/// Encodes images as lossy WebP with libwebp.
public enum WebP {
    public enum Failure: Error, Equatable, LocalizedError {
        case cannotDraw
        case encoderFailed

        public var errorDescription: String? {
            switch self {
            case .cannotDraw: "Lucid could not draw the keyframes."
            case .encoderFailed: "Lucid could not save keyframes.webp."
            }
        }
    }

    public static func encode(_ image: CGImage, quality: Float = 80) throws -> Data {
        let width = image.width
        let height = image.height
        let stride = width * 4
        var pixels = [UInt8](repeating: 0, count: stride * height)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard
                let context = CGContext(
                    data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: stride,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { throw Failure.cannotDraw }
        var output: UnsafeMutablePointer<UInt8>?
        let size = WebPEncodeRGBA(pixels, Int32(width), Int32(height), Int32(stride), quality, &output)
        guard size > 0, let output else { throw Failure.encoderFailed }
        defer { WebPFree(output) }
        return Data(bytes: output, count: size)
    }
}
