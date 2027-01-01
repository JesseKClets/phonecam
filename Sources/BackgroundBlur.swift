import CoreImage
import CoreImage.CIFilterBuiltins
import Vision

/// Blurs everything except people. Call from one queue only.
final class BackgroundBlur {
    private let context: CIContext
    private let handler = VNSequenceRequestHandler()
    private let request: VNGeneratePersonSegmentationRequest = {
        let request = VNGeneratePersonSegmentationRequest()
        request.qualityLevel = .balanced
        request.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return request
    }()
    private var pool: CVPixelBufferPool?
    private var size = CGSize.zero

    init(context: CIContext) { self.context = context }

    /// If people can't be found, the whole picture is blurred, so the room never shows by accident.
    func apply(_ pixels: CVPixelBuffer) -> CVPixelBuffer? {
        let image = CIImage(cvPixelBuffer: pixels)
        let small = image.transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25))
        var result = small.clampedToExtent()
            .applyingGaussianBlur(sigma: max(small.extent.width, small.extent.height) * 0.018)
            .cropped(to: small.extent)
            .transformed(by: CGAffineTransform(scaleX: 4, y: 4))
            .cropped(to: image.extent)

        if (try? handler.perform([request], on: pixels)) != nil, let mask = request.results?.first?.pixelBuffer {
            let maskImage = CIImage(cvPixelBuffer: mask)
            let blend = CIFilter.blendWithMask()
            blend.inputImage = image
            blend.backgroundImage = result
            blend.maskImage = maskImage.transformed(by: CGAffineTransform(
                scaleX: image.extent.width / maskImage.extent.width,
                y: image.extent.height / maskImage.extent.height
            ))
            if let blended = blend.outputImage { result = blended.cropped(to: image.extent) }
        }

        guard let output = makeBuffer(like: pixels) else { return nil }
        CVBufferPropagateAttachments(pixels, output)
        context.render(result, to: output, bounds: image.extent, colorSpace: image.colorSpace ?? CGColorSpace(name: CGColorSpace.itur_709))
        return output
    }

    private func makeBuffer(like pixels: CVPixelBuffer) -> CVPixelBuffer? {
        let wanted = CGSize(width: CVPixelBufferGetWidth(pixels), height: CVPixelBufferGetHeight(pixels))
        if pool == nil || wanted != size {
            size = wanted
            pool = nil
            CVPixelBufferPoolCreate(nil, nil, [
                kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey: Int(wanted.width),
                kCVPixelBufferHeightKey: Int(wanted.height),
                kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
            ] as CFDictionary, &pool)
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        return buffer
    }
}
