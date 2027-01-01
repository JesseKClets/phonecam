import SwiftUI

@main
struct PhoneCamApp: App {
    var body: some Scene {
        WindowGroup { MainView().tint(.brand) }
    }
}

extension Color {
    static let brand = Color(red: 1, green: 0.71, blue: 0.18)
}

extension View {
    /// Liquid glass where the system has it, a soft material everywhere else.
    @ViewBuilder
    func glass<S: Shape>(_ shape: S, tint: Color? = nil) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            glassEffect(tint.map { Glass.regular.tint($0).interactive() } ?? Glass.regular.interactive(), in: shape)
        } else {
            oldGlass(shape, tint: tint)
        }
        #else
        oldGlass(shape, tint: tint)
        #endif
    }

    private func oldGlass<S: Shape>(_ shape: S, tint: Color?) -> some View {
        background {
            if let tint { shape.fill(tint) } else { shape.fill(.ultraThinMaterial) }
        }
        .overlay { shape.stroke(.white.opacity(0.18), lineWidth: 1) }
    }
}
