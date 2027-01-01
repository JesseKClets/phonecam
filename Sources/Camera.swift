import AVFoundation
import CoreImage
import ImageIO

final class Camera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let session = AVCaptureSession()
    /// Called on the frame queue.
    var onJPEG: ((Data) -> Void)?

    private let sessionQueue = DispatchQueue(label: "phonecam.session")
    private let frameQueue = DispatchQueue(label: "phonecam.frames")
    private let output = AVCaptureVideoDataOutput()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationObserver: NSKeyValueObservation?

    /// `completion` gets an error message, or nil on success, on the main queue.
    func start(front: Bool, fullHD: Bool, completion: @escaping (String?) -> Void) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            let message = self.configure(front: front, fullHD: fullHD)
            if message == nil, !self.session.isRunning { self.session.startRunning() }
            DispatchQueue.main.async { completion(message) }
        }
    }

    func stop() {
        sessionQueue.async { [weak self] in
            guard let self, self.session.isRunning else { return }
            self.session.stopRunning()
        }
    }

    private func configure(front: Bool, fullHD: Bool) -> String? {
        guard let device = AVCaptureDevice.default(
            .builtInWideAngleCamera, for: .video, position: front ? .front : .back
        ) else { return "Camera not found" }

        session.beginConfiguration()
        defer { session.commitConfiguration() }

        session.inputs.forEach { session.removeInput($0) }
        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else { return "Camera unavailable" }
            session.addInput(input)
        } catch {
            return error.localizedDescription
        }

        let preset: AVCaptureSession.Preset = fullHD ? .hd1920x1080 : .hd1280x720
        if session.canSetSessionPreset(preset) { session.sessionPreset = preset }

        if !session.outputs.contains(output) {
            guard session.canAddOutput(output) else { return "Camera output unavailable" }
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: frameQueue)
            session.addOutput(output)
        }

        if let connection = output.connection(with: .video), connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }

        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        rotation = coordinator
        rotationObserver = coordinator.observe(
            \.videoRotationAngleForHorizonLevelCapture, options: [.initial, .new]
        ) { [weak self] coordinator, _ in
            let angle = coordinator.videoRotationAngleForHorizonLevelCapture
            self?.sessionQueue.async {
                guard let connection = self?.output.connection(with: .video),
                      connection.isVideoRotationAngleSupported(angle) else { return }
                connection.videoRotationAngle = angle
            }
        }
        return nil
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let quality = CIImageRepresentationOption(
            rawValue: kCGImageDestinationLossyCompressionQuality as String
        )
        if let jpeg = context.jpegRepresentation(
            of: CIImage(cvPixelBuffer: pixels), colorSpace: colorSpace, options: [quality: 0.75]
        ) {
            onJPEG?(jpeg)
        }
    }
}
