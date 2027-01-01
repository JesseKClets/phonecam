import CoreImage
import CoreMedia
import ImageIO

/// Turns camera frames into what connected computers asked for. Does nothing while nobody watches.
final class Pipeline {
    struct Options {
        var blur = false
        var quality = Quality.fhd30
    }

    let options = Locked(Options())
    private let server: StreamServer
    private let encoder = VideoEncoder()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private lazy var blur = BackgroundBlur(context: context)
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    init(server: StreamServer) {
        self.server = server
        encoder.onUnit = { [weak server] in server?.send(h264: $0, keyframe: $1) }
    }

    /// Always called on the camera's frame queue.
    func handle(_ pixels: CVPixelBuffer, at time: CMTime) {
        let demand = server.demand.get()
        guard demand.total > 0 else {
            encoder.stop()
            return
        }
        let options = options.get()
        var frame = pixels
        if options.blur {
            // Skip the frame rather than send an unblurred one.
            guard let blurred = blur.apply(pixels) else { return }
            frame = blurred
        }
        if demand.h264 > 0 {
            let keyframe = server.demand.mutate { demand -> Bool in
                defer { demand.needsKeyframe = false }
                return demand.needsKeyframe
            }
            encoder.encode(frame, at: time, fps: options.quality.fps, bitrate: options.quality.bitrate, keyframe: keyframe)
        }
        if demand.mjpeg > 0 {
            let quality = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
            if let jpeg = context.jpegRepresentation(
                of: CIImage(cvPixelBuffer: frame), colorSpace: colorSpace, options: [quality: 0.75]
            ) { server.send(jpeg: jpeg) }
        }
    }
}
