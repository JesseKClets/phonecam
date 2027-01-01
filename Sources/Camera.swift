import AVFoundation
import CoreImage

/// Owns the camera. All device and session work happens on `sessionQueue`.
final class Camera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let previewLayer = AVCaptureVideoPreviewLayer()
    /// Called on the frame queue.
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    // Called on the main queue.
    var onCapabilities: ((Capabilities) -> Void)?
    var onError: ((String?) -> Void)?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "phonecam.session")
    private let frameQueue = DispatchQueue(label: "phonecam.frames", qos: .userInteractive)
    private let output = AVCaptureVideoDataOutput()
    private var device: AVCaptureDevice?
    private var applied: Settings?
    private var wantsToRun = false
    private var observers: [NSObjectProtocol] = []
    // Main queue only.
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationObservers: [NSKeyValueObservation] = []
    #if targetEnvironment(simulator)
    private var pattern: TestPattern?
    #endif

    override init() {
        super.init()
        previewLayer.session = session
        previewLayer.videoGravity = .resizeAspectFill
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] _ in
            self?.sessionQueue.asyncAfter(deadline: .now() + 0.5) {
                guard let self, self.wantsToRun, !self.session.isRunning else { return }
                self.session.startRunning()
            }
        })
        observers.append(center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: .main) { [weak self] _ in
            self?.onError?("Another app is using the camera")
        })
        observers.append(center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: .main) { [weak self] _ in
            self?.onError?(nil)
        })
    }

    deinit { observers.forEach(NotificationCenter.default.removeObserver) }

    func start(_ settings: Settings) {
        #if targetEnvironment(simulator)
        let pattern = pattern ?? TestPattern(queue: frameQueue) { [weak self] in self?.onFrame?($0, $1) }
        pattern.start(settings.quality)
        self.pattern = pattern
        #else
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.wantsToRun = true
            self.update(settings)
            if !self.session.isRunning { self.session.startRunning() }
            // Starting the session can reset the light.
            self.applied?.torch = false
            self.update(settings)
        }
        #endif
    }

    func apply(_ settings: Settings) {
        #if targetEnvironment(simulator)
        pattern?.start(settings.quality)
        #else
        sessionQueue.async { [weak self] in
            guard let self, self.wantsToRun else { return }
            self.update(settings)
        }
        #endif
    }

    func stop() {
        #if targetEnvironment(simulator)
        pattern?.stop()
        #else
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.wantsToRun = false
            if self.session.isRunning { self.session.stopRunning() }
        }
        #endif
    }

    /// `point` is in the preview layer's coordinates. Call on the main queue.
    func focus(at point: CGPoint) {
        let target = previewLayer.captureDevicePointConverted(fromLayerPoint: point)
        sessionQueue.async { [weak self] in
            self?.withDevice { device in
                if device.isFocusPointOfInterestSupported, device.isFocusModeSupported(.autoFocus) {
                    device.focusPointOfInterest = target
                    device.focusMode = .autoFocus
                }
                if device.isExposurePointOfInterestSupported, device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposurePointOfInterest = target
                    device.exposureMode = .continuousAutoExposure
                }
            }
        }
    }

    // MARK: Session queue

    private static func device(for lens: Lens) -> AVCaptureDevice? {
        switch lens {
        case .front: AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        case .back: AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        case .ultrawide: AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
        }
    }

    private func withDevice(_ body: (AVCaptureDevice) -> Void) {
        guard let device, (try? device.lockForConfiguration()) != nil else { return }
        body(device)
        device.unlockForConfiguration()
    }

    private func update(_ new: Settings) {
        let old = applied
        if old == nil || old?.lens != new.lens || old?.quality != new.quality {
            let message = configure(new)
            DispatchQueue.main.async { [weak self] in self?.onError?(message) }
            guard message == nil else { applied = nil; return }
            applied = nil
        }
        let previous = applied
        withDevice { device in
            let zoom = min(max(new.zoom, device.minAvailableVideoZoomFactor), min(device.maxAvailableVideoZoomFactor, 10))
            if previous == nil {
                device.videoZoomFactor = zoom
            } else if previous?.zoom != new.zoom {
                device.ramp(toVideoZoomFactor: zoom, withRate: 12)
            }
            if previous?.exposure != new.exposure {
                let bias = min(max(Float(new.exposure), device.minExposureTargetBias), device.maxExposureTargetBias)
                device.setExposureTargetBias(bias, completionHandler: nil)
            }
            if previous?.locked != new.locked {
                let center = CGPoint(x: 0.5, y: 0.5)
                let focus: AVCaptureDevice.FocusMode = new.locked ? .locked : .continuousAutoFocus
                if !new.locked, device.isFocusPointOfInterestSupported { device.focusPointOfInterest = center }
                if device.isFocusModeSupported(focus) { device.focusMode = focus }
                let exposure: AVCaptureDevice.ExposureMode = new.locked ? .locked : .continuousAutoExposure
                if !new.locked, device.isExposurePointOfInterestSupported { device.exposurePointOfInterest = center }
                if device.isExposureModeSupported(exposure) { device.exposureMode = exposure }
                let balance: AVCaptureDevice.WhiteBalanceMode = new.locked ? .locked : .continuousAutoWhiteBalance
                if device.isWhiteBalanceModeSupported(balance) { device.whiteBalanceMode = balance }
            }
            if previous?.torch != new.torch, device.hasTorch {
                let mode: AVCaptureDevice.TorchMode = new.torch ? .on : .off
                if device.isTorchModeSupported(mode) { device.torchMode = mode }
            }
        }
        if previous?.mirror != new.mirror, let connection = output.connection(with: .video), connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = new.mirror
        }
        applied = new
    }

    private func configure(_ settings: Settings) -> String? {
        guard let device = Self.device(for: settings.lens) else { return "This iPhone doesn't have that camera" }
        session.beginConfiguration()
        session.inputs.forEach(session.removeInput)
        do {
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else { session.commitConfiguration(); return "Camera unavailable" }
            session.addInput(input)
        } catch {
            session.commitConfiguration()
            return error.localizedDescription
        }
        if !session.outputs.contains(output) {
            guard session.canAddOutput(output) else { session.commitConfiguration(); return "Camera unavailable" }
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: frameQueue)
            session.addOutput(output)
            output.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ]
        }
        self.device = device
        let quality = settings.quality
        let fps60 = Self.format(device, width: 1920, height: 1080, fps: 60) != nil
        let rate = quality.fps == 60 && !fps60 ? 30 : quality.fps
        if let format = Self.format(device, width: quality.width, height: quality.height, fps: rate) {
            withDevice { device in
                device.activeFormat = format
                let duration = CMTime(value: 1, timescale: CMTimeScale(rate))
                device.activeVideoMinFrameDuration = duration
                device.activeVideoMaxFrameDuration = duration
            }
        } else {
            let preset: AVCaptureSession.Preset = quality == .hd30 ? .hd1280x720 : .hd1920x1080
            if session.canSetSessionPreset(preset) { session.sessionPreset = preset }
        }
        session.commitConfiguration()

        let capabilities = Capabilities(
            lenses: Lens.allCases.filter { Self.device(for: $0) != nil },
            maxZoom: min(Double(device.maxAvailableVideoZoomFactor), 6), torch: device.hasTorch, fps60: fps60
        )
        DispatchQueue.main.async { [weak self] in
            self?.onCapabilities?(capabilities)
            self?.followRotation(of: device)
        }
        return nil
    }

    /// The slowest suitable format: fast ones trade picture quality for speed.
    private static func format(_ device: AVCaptureDevice, width: Int, height: Int, fps: Int) -> AVCaptureDevice.Format? {
        device.formats.filter { format in
            let size = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            return Int(size.width) == width && Int(size.height) == height
                && CMFormatDescriptionGetMediaSubType(format.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                && format.videoSupportedFrameRateRanges.contains { $0.minFrameRate <= Double(fps) && $0.maxFrameRate >= Double(fps) }
        }
        .min { a, b in
            let rateA = a.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            let rateB = b.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            return rateA != rateB ? rateA < rateB : a.videoFieldOfView > b.videoFieldOfView
        }
    }

    // MARK: Main queue

    private func followRotation(of device: AVCaptureDevice) {
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: previewLayer)
        rotation = coordinator
        rotationObservers = [
            coordinator.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.initial, .new]) { [weak self] coordinator, _ in
                let angle = coordinator.videoRotationAngleForHorizonLevelCapture
                self?.sessionQueue.async {
                    guard let connection = self?.output.connection(with: .video),
                          connection.isVideoRotationAngleSupported(angle) else { return }
                    connection.videoRotationAngle = angle
                }
            },
            coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak self] coordinator, _ in
                let angle = coordinator.videoRotationAngleForHorizonLevelPreview
                DispatchQueue.main.async {
                    guard let connection = self?.previewLayer.connection,
                          connection.isVideoRotationAngleSupported(angle) else { return }
                    connection.videoRotationAngle = angle
                }
            },
        ]
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixels = CMSampleBufferGetImageBuffer(sample) else { return }
        onFrame?(pixels, CMSampleBufferGetPresentationTimeStamp(sample))
    }
}

#if targetEnvironment(simulator)
/// Moving colours, because the simulator has no camera.
final class TestPattern {
    private let queue: DispatchQueue
    private let handler: (CVPixelBuffer, CMTime) -> Void
    private let context = CIContext()
    private var timer: DispatchSourceTimer?
    private var quality: Quality?
    private var count = 0

    init(queue: DispatchQueue, handler: @escaping (CVPixelBuffer, CMTime) -> Void) {
        self.queue = queue
        self.handler = handler
    }

    func start(_ quality: Quality) {
        guard quality != self.quality else { return }
        stop()
        self.quality = quality
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: 1 / Double(quality.fps))
        timer.setEventHandler { [weak self] in self?.tick(quality) }
        timer.resume()
        self.timer = timer
    }

    func stop() {
        timer?.cancel()
        timer = nil
        quality = nil
    }

    private func tick(_ quality: Quality) {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, quality.width, quality.height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary, &buffer)
        guard let buffer else { return }
        count += 1
        let frame = CGRect(x: 0, y: 0, width: quality.width, height: quality.height)
        let x = CGFloat(count * 8 % quality.width)
        let bar = CIImage(color: CIColor(red: 1, green: 0.7, blue: 0.1))
            .cropped(to: CGRect(x: x, y: 0, width: 160, height: frame.height))
        let image = bar.composited(over: CIImage(color: CIColor(red: 0.1, green: 0.3, blue: 0.8))).cropped(to: frame)
        context.render(image, to: buffer)
        handler(buffer, CMClockGetTime(CMClockGetHostTimeClock()))
    }
}
#endif
