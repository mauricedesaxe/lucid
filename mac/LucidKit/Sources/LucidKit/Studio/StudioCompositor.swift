import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation

/// Everything one edit's output frames are drawn from, besides the recorded frames themselves: where the recording
/// plays, the marks on the output's clock, the framing and pointer, the canvas and the camera's layout. The studio's
/// player and the export draw through the same scene, so they show the same picture.
public struct StudioScene: @unchecked Sendable {
    public let map: StudioTimeMap
    /// The marks on the output's clock.
    public let marks: RecordingAnnotations?
    public let frames: StudioFrames
    public let canvas: StudioCanvas
    /// When the camera shows; nil without a camera beside the screen.
    public let camera: CameraLayout?
    /// The blurred wallpaper at the canvas's size, for the wallpaper background.
    let wallpaper: CGImage?
    /// Seconds after a frame's time its marks are taken from: the export's frame length, so each frame carries every
    /// mark shown at any moment it is on screen, or 0 for the player.
    public let window: Double
    /// The background and the picture's shadow, the same on every frame, drawn once.
    private let backdrop: CGImage?

    /// The scene of an export at `frameRate` frames a second, or of the player when `frameRate` is nil.
    public init(
        map: StudioTimeMap, marks: RecordingAnnotations?, frames: StudioFrames, canvas: StudioCanvas,
        camera: CameraLayout?, wallpaper: CGImage?, frameRate: Int?
    ) {
        self.map = map
        self.marks = marks
        self.frames = frames
        self.canvas = canvas
        self.camera = camera
        window = frameRate.map { 1 / Double(max(1, $0)) } ?? 0
        let blurred =
            if canvas.background == .wallpaper, let wallpaper {
                StillRenderer.blurredFill(
                    wallpaper, size: CGSize(width: canvas.size.width, height: canvas.size.height))
            } else {
                CGImage?.none
            }
        self.wallpaper = blurred
        backdrop = Self.backdrop(canvas: canvas, wallpaper: blurred)
    }

    /// The marks an output frame at output time `time` carries.
    public func marks(at time: Double) -> [StillMark] {
        marks?.marks(from: time, to: time + window) ?? []
    }

    /// Whether the camera shows on the output frame at output time `time`.
    public func showsCamera(at time: Double) -> Bool {
        guard let camera, canvas.camera != nil else { return false }
        return camera.shows(at: map.source(at: time))
    }

    /// One output frame at output time `time`: `screen`, the recorded frame shown then, with the masks burned into
    /// its own pixels first, framed on the canvas with the other marks and the pointer over it, and `camera`, the
    /// camera's frame then, in its place when it shows.
    public func render(screen: CGImage, camera: CGImage?, at time: Double) -> RedactedImage? {
        let marks = marks(at: time)
        guard let masked = StillMarkRenderer.burn(marks.filter { $0.kind == .mask }, into: screen) else { return nil }
        let others = marks.filter { $0.kind != .mask }
        let source = map.source(at: time)
        let camera = showsCamera(at: time) ? camera : nil
        return masked.derived { image in
            let size = canvas.size
            guard
                let context = CGContext(
                    data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
                    space: StillRenderer.colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return nil }
            draw(image, camera: camera, at: source, marks: others, in: context)
            return context.makeImage()
        }
    }

    /// The background, or black without one, with the shadow the picture casts on it, at the canvas's size.
    private static func backdrop(canvas: StudioCanvas, wallpaper: CGImage?) -> CGImage? {
        let size = canvas.size
        guard
            let context = CGContext(
                data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
                space: StillRenderer.colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: size.width, height: size.height)
        if let background = canvas.background {
            if background == .wallpaper, let wallpaper {
                context.draw(wallpaper, in: bounds)
            } else {
                StillRenderer.drawBackground(background, wallpaper: nil, in: context, bounds: bounds)
            }
        } else {
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fill(bounds)
        }
        if canvas.shadowBlur > 0 {
            // The shadow is cast by a shape under the picture, so the picture itself stays sharp.
            context.setShadow(
                offset: CGSize(width: 0, height: -canvas.shadowOffset), blur: canvas.shadowBlur,
                color: CGColor(gray: 0, alpha: canvas.shadowAlpha))
            context.addPath(canvas.pictureClip)
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fillPath()
        }
        return context.makeImage()
    }

    /// Draws the canvas into `context`, which is the canvas's size with y up.
    private func draw(
        _ picture: CGImage, camera: CGImage?, at source: Double, marks: [StillMark], in context: CGContext
    ) {
        let size = canvas.size
        if let backdrop {
            context.draw(backdrop, in: CGRect(x: 0, y: 0, width: size.width, height: size.height))
        }
        let rect = canvas.picture
        let clip = canvas.pictureClip
        context.saveGState()
        context.addPath(clip)
        context.clip()
        StudioFrameRenderer.drawPicture(picture, at: source, marks: marks, frames: frames, in: context, rect: rect)
        context.restoreGState()
        if let camera, let slot = canvas.camera {
            drawCamera(camera, in: slot, context: context)
        }
    }

    /// The camera's frame filling `slot` without stretching, in its shape, with a thin light edge and a shadow.
    private func drawCamera(_ camera: CGImage, in slot: CGRect, context: CGContext) {
        let height = Double(context.height)
        let rect = CGRect(x: slot.minX, y: height - slot.maxY, width: slot.width, height: slot.height)
        let short = min(rect.width, rect.height)
        let radius =
            self.camera?.placement == .side ? short * 0.08 : canvas.cameraShape == .circle ? short / 2 : short * 0.18
        let shape = CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
        let reach = min(rect.width, rect.height)
        context.saveGState()
        context.setShadow(
            offset: CGSize(width: 0, height: -reach * 0.02), blur: reach * 0.08, color: CGColor(gray: 0, alpha: 0.35))
        context.addPath(shape)
        context.setFillColor(CGColor(gray: 0.1, alpha: 1))
        context.fillPath()
        context.restoreGState()
        context.saveGState()
        context.addPath(shape)
        context.clip()
        context.interpolationQuality = .high
        let fill = max(rect.width / Double(camera.width), rect.height / Double(camera.height))
        let drawn = CGSize(width: Double(camera.width) * fill, height: Double(camera.height) * fill)
        context.draw(
            camera,
            in: CGRect(
                x: rect.midX - drawn.width / 2, y: rect.midY - drawn.height / 2, width: drawn.width,
                height: drawn.height))
        context.restoreGState()
        context.addPath(shape)
        context.setStrokeColor(CGColor(gray: 1, alpha: 0.6))
        context.setLineWidth(max(1, reach * 0.012))
        context.strokePath()
    }
}

/// The one instruction of a studio composition: draw every output frame through its scene.
final class StudioInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing = false
    let containsTweening = true
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID = kCMPersistentTrackID_Invalid
    let scene: StudioScene
    let screenTrack: CMPersistentTrackID
    let cameraTrack: CMPersistentTrackID?

    init(duration: CMTime, scene: StudioScene, screenTrack: CMPersistentTrackID, cameraTrack: CMPersistentTrackID?) {
        timeRange = CMTimeRange(start: .zero, duration: duration)
        self.scene = scene
        self.screenTrack = screenTrack
        self.cameraTrack = cameraTrack
        requiredSourceTrackIDs = ([screenTrack] + (cameraTrack.map { [$0] } ?? [])).map { NSNumber(value: $0) }
    }
}

/// Draws each frame of a studio composition from its recorded screen and camera frames, as its scene says.
final class StudioCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    private static let format: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
    ]
    let sourcePixelBufferAttributes: [String: any Sendable]? = StudioCompositor.format
    let requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = StudioCompositor.format
    // Frames are drawn at once; the reader still takes them in order.
    private let queue = DispatchQueue(label: "io.github.mauricedesaxe.Lucid.compositor", attributes: .concurrent)

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {}

    func startRequest(_ request: AVAsynchronousVideoCompositionRequest) {
        queue.async {
            guard let instruction = request.videoCompositionInstruction as? StudioInstruction,
                let screen = request.sourceFrame(byTrackID: instruction.screenTrack),
                let image = RecordingExporter.cgImage(screen)
            else {
                return request.finish(with: RecordingExporter.Failure.cannotDraw)
            }
            let camera = instruction.cameraTrack.flatMap { request.sourceFrame(byTrackID: $0) }.flatMap {
                RecordingExporter.cgImage($0)
            }
            guard
                let drawn = instruction.scene.render(
                    screen: image, camera: camera, at: request.compositionTime.seconds),
                let out = request.renderContext.newPixelBuffer(),
                Self.copy(drawn.image, into: out)
            else {
                return request.finish(with: RecordingExporter.Failure.cannotDraw)
            }
            request.finish(withComposedVideoFrame: out)
        }
    }

    /// Draws `image` over the whole of a 32BGRA buffer.
    static func copy(_ image: CGImage, into buffer: CVPixelBuffer) -> Bool {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard
            let context = CGContext(
                data: CVPixelBufferGetBaseAddress(buffer), width: CVPixelBufferGetWidth(buffer),
                height: CVPixelBufferGetHeight(buffer), bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: StillRenderer.colorSpace,
                bitmapInfo: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        else { return false }
        context.draw(
            image, in: CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)))
        return true
    }
}

/// A studio composition ready to play or read: the recording's tracks, and the camera's beside them, laid out as the
/// edit says, and the video composition that draws each frame through its scene.
struct StudioRendition: @unchecked Sendable {
    let composition: AVMutableComposition
    let video: AVMutableVideoComposition

    /// The edit of `screen`, with `camera` beside it when the scene shows one, drawn at `frameRate` frames a second.
    static func make(screen: AVAsset, camera: AVAsset?, scene: StudioScene, frameRate: Int) async throws
        -> StudioRendition
    {
        let composition = try await StudioComposition.make(from: screen, map: scene.map)
        guard let screenTrack = try await composition.loadTracks(withMediaType: .video).first else {
            throw RecordingExporter.Failure.noVideo
        }
        var cameraTrack: CMPersistentTrackID?
        if let camera, scene.camera != nil, scene.canvas.camera != nil,
            let source = try await camera.loadTracks(withMediaType: .video).first
        {
            cameraTrack = try await StudioComposition.add(source, to: composition, map: scene.map)
        }
        let video = AVMutableVideoComposition()
        video.customVideoCompositorClass = StudioCompositor.self
        video.renderSize = CGSize(width: scene.canvas.size.width, height: scene.canvas.size.height)
        video.frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, frameRate)))
        video.instructions = [
            StudioInstruction(
                duration: StudioComposition.time(scene.map.outputDuration), scene: scene,
                screenTrack: screenTrack.trackID, cameraTrack: cameraTrack)
        ]
        return StudioRendition(composition: composition, video: video)
    }
}
