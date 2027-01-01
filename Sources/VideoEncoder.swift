import CoreMedia
import Foundation
import VideoToolbox

/// Hardware H.264, tuned for live video. Call `encode` from one queue only.
final class VideoEncoder {
    /// A complete frame in Annex B form. May be called on any queue, in order.
    var onUnit: ((Data, Bool) -> Void)?

    private var session: VTCompressionSession?
    private var width = 0
    private var height = 0
    private var fps = 0
    private var bitrate = 0

    private static let startCode = Data([0, 0, 0, 1])
    /// Ends every frame, so the decoder shows it now instead of waiting for the next one.
    private static let delimiter = Data([0, 0, 0, 1, 0x09, 0xF0])

    func encode(_ pixels: CVPixelBuffer, at time: CMTime, fps: Int, bitrate: Int, keyframe: Bool) {
        let width = CVPixelBufferGetWidth(pixels), height = CVPixelBufferGetHeight(pixels)
        if session == nil || width != self.width || height != self.height || fps != self.fps || bitrate != self.bitrate {
            stop()
            (self.width, self.height, self.fps, self.bitrate) = (width, height, fps, bitrate)
            session = makeSession()
        }
        guard let session else { return }
        let options = keyframe ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!] as CFDictionary : nil
        let result = VTCompressionSessionEncodeFrame(
            session, imageBuffer: pixels, presentationTimeStamp: time, duration: .invalid,
            frameProperties: options, infoFlagsOut: nil
        ) { [weak self] status, _, sample in
            guard status == noErr, let sample else { return }
            self?.emit(sample)
        }
        // The system can take the encoder away, for example during a call.
        if result != noErr { stop() }
    }

    func stop() {
        if let session { VTCompressionSessionInvalidate(session) }
        session = nil
    }

    private func makeSession() -> VTCompressionSession? {
        var made: VTCompressionSession?
        guard VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &made
        ) == noErr, let made else { return nil }
        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_AverageBitRate: bitrate,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps,
            kVTCompressionPropertyKey_MaxKeyFrameInterval: fps * 2,
        ]
        for (key, value) in properties { VTSessionSetProperty(made, key: key, value: value as CFTypeRef) }
        VTCompressionSessionPrepareToEncodeFrames(made)
        return made
    }

    private func emit(_ sample: CMSampleBuffer) {
        guard let block = CMSampleBufferGetDataBuffer(sample),
              let format = CMSampleBufferGetFormatDescription(sample) else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let keyframe = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)

        var bytes = Data(count: CMBlockBufferGetDataLength(block))
        let size = bytes.count
        let copied = bytes.withUnsafeMutableBytes {
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: $0.baseAddress!)
        }
        guard copied == noErr else { return }

        var unit = Data(capacity: size + 128)
        if keyframe {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil
            )
            for index in 0..<count {
                var pointer: UnsafePointer<UInt8>?
                var length = 0
                guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &length,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
                ) == noErr, let pointer else { return }
                unit.append(Self.startCode)
                unit.append(pointer, count: length)
            }
        }
        // Replace each 4-byte length with a start code.
        var offset = 0
        while offset + 4 <= size {
            let length = bytes[offset..<offset + 4].reduce(0) { $0 << 8 | Int($1) }
            guard length > 0, offset + 4 + length <= size else { break }
            unit.append(Self.startCode)
            unit.append(bytes[offset + 4..<offset + 4 + length])
            offset += 4 + length
        }
        unit.append(Self.delimiter)
        onUnit?(unit, keyframe)
    }
}
