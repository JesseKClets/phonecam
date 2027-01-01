import Foundation

enum Lens: String, Codable, CaseIterable {
    case front, back, ultrawide

    var title: String {
        switch self {
        case .front: "Front"
        case .back: "Back"
        case .ultrawide: "Ultra wide"
        }
    }
}

enum Quality: String, Codable, CaseIterable {
    case hd30 = "720p30", fhd30 = "1080p30", fhd60 = "1080p60"

    var width: Int { self == .hd30 ? 1280 : 1920 }
    var height: Int { self == .hd30 ? 720 : 1080 }
    var fps: Int { self == .fhd60 ? 60 : 30 }
    var bitrate: Int {
        switch self {
        case .hd30: 5_000_000
        case .fhd30: 10_000_000
        case .fhd60: 16_000_000
        }
    }
    var title: String {
        switch self {
        case .hd30: "720p"
        case .fhd30: "1080p"
        case .fhd60: "1080p 60"
        }
    }
}

struct Settings: Codable, Equatable {
    var lens = Lens.front
    var quality = Quality.fhd30
    var zoom = 1.0
    var exposure = 0.0
    var locked = false
    var torch = false
    var mirror = false
    var blur = false
    var mic = false
    var dim = false

    private static let key = "settings"

    static func load() -> Settings {
        guard let data = UserDefaults.standard.data(forKey: key),
              var saved = try? JSONDecoder().decode(Settings.self, from: data) else { return Settings() }
        // These only make sense for the moment they were switched on.
        saved.locked = false
        saved.torch = false
        saved.dim = false
        saved.zoom = 1
        saved.exposure = 0
        return saved
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) { UserDefaults.standard.set(data, forKey: Self.key) }
    }

    /// Applies the fields a computer sent. Unknown or malformed fields are ignored.
    mutating func merge(_ patch: [String: Any]) {
        if let v = (patch["lens"] as? String).flatMap(Lens.init) { lens = v }
        if let v = (patch["quality"] as? String).flatMap(Quality.init) { quality = v }
        if let v = patch["zoom"] as? Double, v.isFinite { zoom = v }
        if let v = patch["exposure"] as? Double, v.isFinite { exposure = v }
        if let v = patch["locked"] as? Bool { locked = v }
        if let v = patch["torch"] as? Bool { torch = v }
        if let v = patch["mirror"] as? Bool { mirror = v }
        if let v = patch["blur"] as? Bool { blur = v }
        if let v = patch["mic"] as? Bool { mic = v }
        if let v = patch["dim"] as? Bool { dim = v }
    }
}

/// What the selected camera can do.
struct Capabilities: Equatable {
    var lenses: [Lens] = [.front, .back]
    var maxZoom = 6.0
    var torch = false
    var fps60 = true
}

/// A value shared between queues.
final class Locked<Value> {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }

    func get() -> Value {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    @discardableResult
    func mutate<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}
