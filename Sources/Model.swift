import AVFoundation
import Combine
import UIKit

/// The app's state. Main queue only.
final class Model: ObservableObject {
    struct PairRequest: Identifiable {
        let id = UUID()
        let computer: String
        let reply: (Bool) -> Void
    }

    @Published private(set) var settings = Settings.load()
    @Published private(set) var capabilities = Capabilities()
    @Published private(set) var demand = Demand()
    @Published private(set) var address: String?
    @Published private(set) var code = ""
    @Published private(set) var cameraError: String?
    @Published private(set) var serverError: String?
    @Published private(set) var micError: String?
    @Published private(set) var hot = false
    @Published var pairRequest: PairRequest?

    let camera = Camera()
    let server = StreamServer()
    private let microphone = Microphone()
    private let pipeline: Pipeline
    private var active = false
    private var savedBrightness: CGFloat?
    private var observers: [NSObjectProtocol] = []

    var connected: Bool { demand.total > 0 }
    var error: String? { cameraError ?? serverError ?? micError }

    init() {
        pipeline = Pipeline(server: server)
        camera.onFrame = { [pipeline] in pipeline.handle($0, at: $1) }
        camera.onError = { [weak self] in self?.cameraError = $0 }
        camera.onCapabilities = { [weak self] in
            guard let self else { return }
            self.capabilities = $0
            if !$0.fps60, self.settings.quality == .fhd60 { self.change { $0.quality = .fhd30 } }
        }
        microphone.onPCM = { [server] in server.send(pcm: $0) }
        microphone.onError = { [weak self] in self?.micError = $0 }
        server.onDemand = { [weak self] in
            self?.demand = $0
            self?.updateMicrophone()
        }
        code = server.code
        server.onCode = { [weak self] in self?.code = $0 }
        server.onError = { [weak self] in self?.serverError = $0 }
        server.onControl = { [weak self] patch in
            // Switching cameras resets the zoom, so switch first and apply the rest after.
            if let lens = patch["lens"] { self?.change { $0.merge(["lens": lens]) } }
            self?.change { $0.merge(patch) }
        }
        server.status = { [weak self] in self?.status() ?? [:] }
        server.onPairCancelled = { [weak self] in self?.pairRequest = nil }
        server.onPair = { [weak self] computer, reply in
            #if targetEnvironment(simulator)
            if UserDefaults.standard.bool(forKey: "allowPairing") { reply(true); return }
            #endif
            // The dialog must be visible.
            self?.change { $0.dim = false }
            self?.pairRequest = PairRequest(computer: computer, reply: reply)
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.checkHeat() })
        pushOptions()
    }

    func start() {
        guard !active else { return }
        active = true
        UIApplication.shared.isIdleTimerDisabled = true
        UIDevice.current.isBatteryMonitoringEnabled = true
        refreshAddress()
        checkHeat()
        server.start()
        #if targetEnvironment(simulator)
        camera.start(settings)
        #else
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            DispatchQueue.main.async {
                guard let self, self.active else { return }
                if granted {
                    self.cameraError = nil
                    self.camera.start(self.settings)
                } else {
                    self.cameraError = "Allow the camera in Settings > Apps > PhoneCam"
                }
            }
        }
        #endif
        if settings.mic { askForMicrophone() }
        updateMicrophone()
    }

    func stop() {
        guard active else { return }
        active = false
        UIApplication.shared.isIdleTimerDisabled = false
        change { $0.dim = false; $0.torch = false }
        pairRequest = nil
        server.stop()
        camera.stop()
        microphone.setRunning(false)
    }

    /// Every change, from the screen or a computer, goes through here.
    func change(_ edit: (inout Settings) -> Void) {
        let old = settings
        var new = settings
        edit(&new)
        if !capabilities.lenses.contains(new.lens) { new.lens = old.lens }
        if new.lens != old.lens {
            new.zoom = 1
            new.locked = false
            new.torch = false
        }
        if new.lens == .front { new.torch = false }
        new.zoom = min(max(new.zoom, 1), capabilities.maxZoom)
        new.exposure = min(max(new.exposure, -2), 2)
        guard new != old else { return }
        settings = new
        new.save()
        pushOptions()
        if active { camera.apply(new) }
        if new.mic != old.mic {
            if new.mic { askForMicrophone() } else { micError = nil }
            updateMicrophone()
        }
        if new.dim != old.dim { updateBrightness() }
    }

    func refreshAddress() { address = Self.wifiAddress() }

    func answerPairing(_ allowed: Bool) {
        pairRequest?.reply(allowed)
        pairRequest = nil
    }

    private func pushOptions() {
        let options = Pipeline.Options(blur: settings.blur, quality: settings.quality)
        pipeline.options.mutate { $0 = options }
    }

    private func askForMicrophone() {
        #if !targetEnvironment(simulator)
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self else { return }
                if granted {
                    self.updateMicrophone()
                } else {
                    self.change { $0.mic = false }
                    self.micError = "Allow the microphone in Settings > Apps > PhoneCam"
                }
            }
        }
        #endif
    }

    private func updateMicrophone() {
        #if targetEnvironment(simulator)
        let allowed = true
        #else
        let allowed = AVAudioApplication.shared.recordPermission == .granted
        #endif
        microphone.setRunning(active && settings.mic && allowed && demand.audio > 0)
    }

    private func updateBrightness() {
        if settings.dim {
            savedBrightness = UIScreen.main.brightness
            UIScreen.main.brightness = 0
        } else if let saved = savedBrightness {
            UIScreen.main.brightness = saved
            savedBrightness = nil
        }
    }

    private func checkHeat() {
        let state = ProcessInfo.processInfo.thermalState
        hot = state == .serious || state == .critical
    }

    private func status() -> [String: Any] {
        let device = UIDevice.current
        return [
            "lens": settings.lens.rawValue, "quality": settings.quality.rawValue,
            "zoom": settings.zoom, "exposure": settings.exposure, "locked": settings.locked,
            "torch": settings.torch, "mirror": settings.mirror, "blur": settings.blur,
            "mic": settings.mic, "dim": settings.dim,
            "lenses": capabilities.lenses.map(\.rawValue), "maxZoom": capabilities.maxZoom,
            "hasTorch": capabilities.torch, "fps60": capabilities.fps60,
            "battery": device.batteryLevel < 0 ? -1 : Int((device.batteryLevel * 100).rounded()),
            "charging": device.batteryState == .charging || device.batteryState == .full,
            "hot": hot, "error": error ?? "",
        ]
    }

    private static func wifiAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var item = list
        while let current = item {
            let interface = current.pointee
            if let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
               String(cString: interface.ifa_name) == "en0" {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    return String(cString: host)
                }
            }
            item = interface.ifa_next
        }
        return nil
    }
}
