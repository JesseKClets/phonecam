import AVFoundation
import SwiftUI

struct MainView: View {
    @StateObject private var model = Model()
    @Environment(\.scenePhase) private var phase
    @State private var showSettings = false
    @State private var zoomStart: Double?
    @State private var focusPoint: CGPoint?
    @State private var focusTask: Task<Void, Never>?

    var body: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width > geometry.size.height
            ZStack {
                preview
                layout(wide: wide)
            }
        }
        .background(.black)
        .overlay { if model.settings.dim { DimView { model.change { $0.dim = false } } } }
        .statusBarHidden(model.settings.dim)
        .persistentSystemOverlays(model.settings.dim ? .hidden : .automatic)
        .sheet(isPresented: $showSettings) { SettingsView(model: model) }
        .onChange(of: phase, initial: true) { _, phase in
            switch phase {
            case .active: model.start()
            case .background: model.stop()
            default: break
            }
        }
        .onChange(of: model.pairRequest?.id) { if model.pairRequest != nil { showSettings = false } }
        .alert(
            "Allow “\(model.pairRequest?.computer ?? "")”?",
            isPresented: Binding(get: { model.pairRequest != nil }, set: { _ in })
        ) {
            Button("Don't allow", role: .cancel) { model.answerPairing(false) }
            Button("Allow") { model.answerPairing(true) }
        } message: {
            Text("This computer will be able to use your camera and microphone whenever PhoneCam is open.")
        }
        #if targetEnvironment(simulator)
        .task {
            if UserDefaults.standard.bool(forKey: "openSettings") { showSettings = true }
            if UserDefaults.standard.bool(forKey: "forgetComputers") { model.server.forgetComputers() }
        }
        #endif
    }

    // MARK: Preview

    private var preview: some View {
        ZStack {
            #if targetEnvironment(simulator)
            LinearGradient(colors: [.indigo, .teal], startPoint: .top, endPoint: .bottom)
            #else
            CameraPreview(layer: model.camera.previewLayer)
            #endif
            if let focusPoint {
                RoundedRectangle(cornerRadius: 14)
                    .stroke(Color.brand, lineWidth: 2)
                    .frame(width: 78, height: 78)
                    .position(focusPoint)
                    .transition(.scale(scale: 1.4).combined(with: .opacity))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(coordinateSpace: .local) { focus(at: $0) }
        .gesture(
            MagnifyGesture()
                .onChanged { value in
                    let start = zoomStart ?? model.settings.zoom
                    zoomStart = start
                    model.change { $0.zoom = start * value.magnification }
                }
                .onEnded { _ in zoomStart = nil }
        )
        .ignoresSafeArea()
        .accessibilityElement()
        .accessibilityLabel("Camera preview")
    }

    private func focus(at point: CGPoint) {
        model.change { $0.locked = false }
        model.camera.focus(at: point)
        focusTask?.cancel()
        withAnimation(.snappy(duration: 0.2)) { focusPoint = point }
        focusTask = Task {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            withAnimation { focusPoint = nil }
        }
    }

    // MARK: Controls

    @ViewBuilder
    private func layout(wide: Bool) -> some View {
        if wide {
            HStack(spacing: 16) {
                VStack {
                    status
                    Spacer()
                    zoomButtons
                }
                .frame(maxWidth: .infinity)
                VStack(spacing: 10) { buttons(size: 52) }
            }
            .padding(.vertical, 12)
            .padding(.horizontal, 8)
        } else {
            VStack(spacing: 18) {
                status
                Spacer()
                zoomButtons
                HStack(spacing: 12) { buttons(size: 58) }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }

    private var status: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(model.connected ? Color.green : Color.brand)
                    .frame(width: 9, height: 9)
                Text(model.connected ? "Live on your computer" : "Open PhoneCam on your computer")
                    .font(.subheadline.weight(.semibold))
                if model.connected {
                    Text(model.settings.quality.title)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .glass(Capsule())
            .accessibilityElement(children: .combine)
            if model.settings.blur { note("Background is blurred on your computer", "person.and.background.dotted") }
            if model.hot { note("iPhone is warm. Try 720p or dim the screen.", "thermometer.high") }
            if let error = model.error { note(error, "exclamationmark.triangle.fill") }
        }
        .animation(.snappy, value: model.connected)
    }

    private func note(_ text: String, _ icon: String) -> some View {
        Label(text, systemImage: icon)
            .font(.footnote.weight(.medium))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.black.opacity(0.55), in: Capsule())
    }

    private var zoomButtons: some View {
        HStack(spacing: 6) {
            if model.settings.lens != .front, model.capabilities.lenses.contains(.ultrawide) {
                zoomButton("0.5", selected: model.settings.lens == .ultrawide) {
                    model.change { $0.lens = .ultrawide }
                }
            }
            ForEach([1.0, 2.0, 3.0], id: \.self) { level in
                let isUltra = model.settings.lens == .ultrawide
                zoomButton("\(Int(level))", selected: !isUltra && abs(model.settings.zoom - level) < 0.05) {
                    if isUltra { model.change { $0.lens = .back } }
                    model.change { $0.zoom = level }
                }
            }
        }
        .padding(5)
        .background(.black.opacity(0.4), in: Capsule())
    }

    private func zoomButton(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(selected ? title + "×" : title)
                .font(.footnote.weight(.bold).monospacedDigit())
                .foregroundStyle(selected ? Color.brand : .white)
                .frame(width: 44, height: 44)
                .background(.black.opacity(selected ? 0.6 : 0.25), in: Circle())
        }
        .accessibilityLabel("Zoom \(title) times")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private func buttons(size: CGFloat) -> some View {
        let settings = model.settings
        RoundButton("Switch camera", "arrow.triangle.2.circlepath.camera", size: size) {
            model.change { $0.lens = $0.lens == .front ? .back : .front }
        }
        RoundButton("Microphone", settings.mic ? "mic.fill" : "mic.slash", on: settings.mic, size: size) {
            model.change { $0.mic.toggle() }
        }
        RoundButton("Blur background", "person.and.background.dotted", on: settings.blur, size: size) {
            model.change { $0.blur.toggle() }
        }
        RoundButton("Dim screen", "moon.fill", size: size) {
            model.change { $0.dim = true }
        }
        RoundButton("Settings", "slider.horizontal.3", size: size) { showSettings = true }
    }
}

struct RoundButton: View {
    let title: String
    let icon: String
    let on: Bool
    let size: CGFloat
    let action: () -> Void

    init(_ title: String, _ icon: String, on: Bool = false, size: CGFloat, action: @escaping () -> Void) {
        (self.title, self.icon, self.on, self.size, self.action) = (title, icon, on, size, action)
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: size * 0.36, weight: .semibold))
                .foregroundStyle(on ? .black : .white)
                .frame(width: size, height: size)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .glass(Circle(), tint: on ? .brand : nil)
        .sensoryFeedback(.selection, trigger: on)
        .accessibilityLabel(title)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// A black screen that keeps streaming. Tap to come back.
struct DimView: View {
    let wake: () -> Void
    @State private var hint = true

    var body: some View {
        ZStack {
            Color.black
            Text("Still streaming. Tap to wake.")
                .font(.headline)
                .foregroundStyle(.white.opacity(0.7))
                .opacity(hint ? 1 : 0)
        }
        .ignoresSafeArea()
        .contentShape(Rectangle())
        .onTapGesture(perform: wake)
        .accessibilityElement()
        .accessibilityLabel("Screen dimmed, still streaming")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, wake)
        .task {
            try? await Task.sleep(for: .seconds(3))
            withAnimation(.easeOut(duration: 1)) { hint = false }
        }
    }
}

struct CameraPreview: UIViewRepresentable {
    let layer: AVCaptureVideoPreviewLayer

    final class HostView: UIView {
        var hosted: CALayer?
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            hosted?.frame = bounds
            CATransaction.commit()
        }
    }

    func makeUIView(context: Context) -> HostView {
        let view = HostView()
        view.backgroundColor = .black
        view.layer.addSublayer(layer)
        view.hosted = layer
        return view
    }

    func updateUIView(_ view: HostView, context: Context) {}
}
