import AVFoundation
import SwiftUI
import UIKit

@main
struct PhoneCamApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

final class Model: ObservableObject {
    @Published var front = true
    @Published var fullHD = false
    @Published var clients = 0
    @Published var address = "no Wi-Fi"
    @Published var cameraError: String?
    @Published var serverError: String?

    let code: String
    let camera = Camera()
    private let server: StreamServer

    init() {
        let saved = UserDefaults.standard.string(forKey: "code")
        let code = saved ?? String(format: "%06d", Int.random(in: 0...999_999))
        if saved == nil { UserDefaults.standard.set(code, forKey: "code") }
        self.code = code
        let server = StreamServer(code: code)
        self.server = server
        camera.onJPEG = { server.send(jpeg: $0) }
        server.onClientCount = { [weak self] in self?.clients = $0 }
        server.onError = { [weak self] in self?.serverError = $0 }
    }

    func start() {
        UIApplication.shared.isIdleTimerDisabled = true
        address = Self.wifiAddress() ?? "no Wi-Fi"
        server.start()
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            DispatchQueue.main.async {
                if granted {
                    self?.applyCamera()
                } else {
                    self?.cameraError = "Allow camera access in Settings > PhoneCam"
                }
            }
        }
    }

    func stop() {
        UIApplication.shared.isIdleTimerDisabled = false
        server.stop()
        camera.stop()
    }

    func applyCamera() {
        camera.start(front: front, fullHD: fullHD) { [weak self] in self?.cameraError = $0 }
    }

    static func wifiAddress() -> String? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var item = list
        while let current = item {
            let interface = current.pointee
            if let addr = interface.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET),
               String(cString: interface.ifa_name) == "en0" {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host,
                               socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    return String(cString: host)
                }
            }
            item = interface.ifa_next
        }
        return nil
    }
}

struct ContentView: View {
    @StateObject private var model = Model()
    @Environment(\.scenePhase) private var phase

    var body: some View {
        ZStack(alignment: .bottom) {
            Preview(session: model.camera.session).ignoresSafeArea()
            VStack(spacing: 10) {
                Text("\(model.address)  ·  code \(model.code)")
                    .font(.headline.monospacedDigit())
                    .textSelection(.enabled)
                Text(model.clients > 0 ? "Computer connected" : "Waiting for computer")
                    .foregroundStyle(model.clients > 0 ? .green : .secondary)
                if let error = model.cameraError ?? model.serverError {
                    Text(error).foregroundStyle(.red)
                }
                HStack {
                    Picker("Camera", selection: $model.front) {
                        Text("Front").tag(true)
                        Text("Back").tag(false)
                    }
                    Picker("Quality", selection: $model.fullHD) {
                        Text("720p").tag(false)
                        Text("1080p").tag(true)
                    }
                }
                .pickerStyle(.segmented)
            }
            .padding()
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16))
            .padding()
        }
        .background(.black)
        .onChange(of: phase, initial: true) { _, phase in
            switch phase {
            case .active: model.start()
            case .background: model.stop()
            default: break
            }
        }
        .onChange(of: model.front) { model.applyCamera() }
        .onChange(of: model.fullHD) { model.applyCamera() }
    }
}

struct Preview: UIViewRepresentable {
    let session: AVCaptureSession

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

        override func layoutSubviews() {
            super.layoutSubviews()
            let angle: CGFloat
            switch window?.windowScene?.interfaceOrientation {
            case .landscapeRight: angle = 0
            case .landscapeLeft: angle = 180
            default: angle = 90
            }
            if let connection = previewLayer.connection, connection.isVideoRotationAngleSupported(angle) {
                connection.videoRotationAngle = angle
            }
        }
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) { view.setNeedsLayout() }
}
