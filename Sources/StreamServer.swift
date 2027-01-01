import Foundation
import Network

/// Who is watching, readable from the camera and audio queues without blocking.
struct Demand {
    var h264 = 0
    var mjpeg = 0
    var audio = 0
    var needsKeyframe = false
    var total: Int { h264 + mjpeg }
}

/// A small HTTP server for the local network and the USB cable.
///
///     GET  /hello      who this is (no sign-in)
///     POST /pair       asks the person holding the phone for access
///     GET  /status     settings and state as JSON
///     POST /control    changes settings
///     GET  /video      H.264 Annex B
///     GET  /audio      16-bit mono PCM at 48 kHz
///     GET  /<code>     MJPEG, for browsers and simple scripts
///
/// All mutable state is only touched on `queue`.
final class StreamServer {
    static let port: UInt16 = 8080

    private enum Kind { case request, pairing, h264, mjpeg, audio }

    private final class Client {
        let connection: NWConnection
        var kind = Kind.request
        var inFlight = 0
        var waitingForKeyframe = true
        init(_ connection: NWConnection) { self.connection = connection }
    }

    private struct Request {
        var method: String
        var path: String
        var headers: [String: String]
        var body: Data
        var json: [String: Any] {
            (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        }
    }

    let demand = Locked(Demand())
    /// Opens the browser stream and nothing else. Changes when computers are forgotten.
    private(set) var code: String
    let deviceID: String

    // All called on the main queue.
    var onDemand: ((Demand) -> Void)?
    var onError: ((String?) -> Void)?
    var onCode: ((String) -> Void)?
    var onPair: ((_ computer: String, _ reply: @escaping (Bool) -> Void) -> Void)?
    var onPairCancelled: (() -> Void)?
    var onControl: (([String: Any]) -> Void)?
    var status: (() -> [String: Any])?

    private let queue = DispatchQueue(label: "phonecam.server", qos: .userInteractive)
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: Client] = [:]
    private var tokens: [String]
    private var failures: [Date] = []

    init() {
        let defaults = UserDefaults.standard
        let savedCode = defaults.string(forKey: "code")
        code = savedCode ?? Self.newCode()
        if savedCode == nil { defaults.set(code, forKey: "code") }
        let savedID = defaults.string(forKey: "deviceID")
        deviceID = savedID ?? UUID().uuidString
        if savedID == nil { defaults.set(deviceID, forKey: "deviceID") }
        tokens = defaults.stringArray(forKey: "tokens") ?? []
    }

    private static func newCode() -> String { String(format: "%06d", Int.random(in: 0...999_999)) }

    // MARK: Lifecycle

    func start() {
        queue.async { [weak self] in self?.listen() }
    }

    private func listen() {
        guard listener == nil else { return }
        do {
            let tcp = NWProtocolTCP.Options()
            tcp.noDelay = true
            tcp.enableKeepalive = true
            tcp.keepaliveIdle = 10
            let parameters = NWParameters(tls: nil, tcp: tcp)
            parameters.allowLocalEndpointReuse = true
            // Never reachable over mobile data.
            parameters.prohibitedInterfaceTypes = [.cellular]
            let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: Self.port)!)
            listener.service = NWListener.Service(type: "_phonecam._tcp")
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                guard let self else { return }
                switch state {
                case .ready:
                    self.report(nil)
                case .failed(let error):
                    self.report("Connection problem: \(error.localizedDescription)")
                    listener?.cancel()
                    if self.listener === listener {
                        self.listener = nil
                        self.queue.asyncAfter(deadline: .now() + 2) { [weak self] in
                            guard let self, self.wantsToRun else { return }
                            self.listen()
                        }
                    }
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] in self?.accept($0) }
            listener.start(queue: queue)
            self.listener = listener
            wantsToRun = true
        } catch {
            report("Connection problem: \(error.localizedDescription)")
        }
    }
    private var wantsToRun = false

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.wantsToRun = false
            self.listener?.cancel()
            self.listener = nil
            let all = Array(self.clients.values)
            all.forEach { self.drop($0) }
        }
    }

    func forgetComputers() {
        queue.async { [weak self] in
            guard let self else { return }
            self.tokens = []
            UserDefaults.standard.removeObject(forKey: "tokens")
            let old = self.code
            while self.code == old { self.code = Self.newCode() }
            let code = self.code
            UserDefaults.standard.set(code, forKey: "code")
            DispatchQueue.main.async { [weak self] in self?.onCode?(code) }
            let all = Array(self.clients.values)
            all.forEach { self.drop($0) }
        }
    }

    // MARK: Sending

    func send(h264 unit: Data, keyframe: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            for client in self.clients.values where client.kind == .h264 {
                if client.inFlight >= 5 { client.waitingForKeyframe = true }
                if client.waitingForKeyframe {
                    guard keyframe, client.inFlight < 5 else {
                        if client.inFlight < 3 { self.askForKeyframe() }
                        continue
                    }
                    client.waitingForKeyframe = false
                }
                self.push(unit, to: client)
            }
        }
    }

    /// Keyframes are large, so a slow connection must not trigger a burst of them.
    private func askForKeyframe() {
        let now = DispatchTime.now()
        guard now >= nextKeyframe else { return }
        nextKeyframe = now + 0.3
        demand.mutate { $0.needsKeyframe = true }
    }
    private var nextKeyframe = DispatchTime.now()

    func send(jpeg: Data) {
        queue.async { [weak self] in
            guard let self else { return }
            let ready = self.clients.values.filter { $0.kind == .mjpeg && $0.inFlight == 0 }
            guard !ready.isEmpty else { return }
            var part = Data("--frame\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpeg.count)\r\n\r\n".utf8)
            part.append(jpeg)
            part.append(Data("\r\n".utf8))
            ready.forEach { self.push(part, to: $0) }
        }
    }

    func send(pcm: Data) {
        queue.async { [weak self] in
            guard let self else { return }
            for client in self.clients.values where client.kind == .audio && client.inFlight < 20 {
                self.push(pcm, to: client)
            }
        }
    }

    private func push(_ data: Data, to client: Client) {
        client.inFlight += 1
        client.connection.send(content: data, completion: .contentProcessed { [weak self, weak client] error in
            guard let client else { return }
            client.inFlight -= 1
            if error != nil { self?.drop(client) }
        })
    }

    // MARK: Requests

    private func accept(_ connection: NWConnection) {
        guard clients.count < 16 else { connection.cancel(); return }
        let client = Client(connection)
        clients[ObjectIdentifier(client)] = client
        connection.stateUpdateHandler = { [weak self, weak client] state in
            guard let client else { return }
            switch state {
            case .failed, .cancelled: self?.drop(client)
            default: break
            }
        }
        connection.start(queue: queue)
        read(client, buffer: Data())
        queue.asyncAfter(deadline: .now() + 6) { [weak self, weak client] in
            if let client, client.kind == .request { self?.drop(client) }
        }
    }

    private func read(_ client: Client, buffer: Data) {
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) {
            [weak self, weak client] data, _, done, error in
            guard let self, let client else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = Self.parse(buffer) {
                self.handle(request, client)
            } else if done || error != nil || buffer.count > 16384 {
                self.drop(client)
            } else {
                self.read(client, buffer: buffer)
            }
        }
    }

    private static func parse(_ buffer: Data) -> Request? {
        guard let end = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let head = String(decoding: buffer[buffer.startIndex..<end.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ").map(String.init)
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] =
                line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let body = buffer[end.upperBound...]
        let length = Int(headers["content-length"] ?? "") ?? 0
        guard body.count >= length else { return nil }
        return Request(
            method: first.first ?? "", path: first.count > 1 ? first[1] : "",
            headers: headers, body: Data(body.prefix(max(0, length)))
        )
    }

    private func handle(_ request: Request, _ client: Client) {
        switch (request.method, request.path) {
        case ("GET", "/hello"):
            reply(client, 200, ["app": "phonecam", "version": 2, "id": deviceID])
        case ("POST", "/pair"):
            pair(client, request)
        case ("GET", "/status"):
            guard authorized(request, client) else { return }
            replyWithStatus(client)
        case ("POST", "/control"):
            guard authorized(request, client) else { return }
            let patch = request.json
            DispatchQueue.main.async { [weak self, weak client] in
                self?.onControl?(patch)
                self?.queue.async { if let client { self?.replyWithStatus(client) } }
            }
        case ("GET", "/video"):
            guard authorized(request, client) else { return }
            stream(client, as: .h264, type: "video/h264")
        case ("GET", "/audio"):
            guard authorized(request, client) else { return }
            stream(client, as: .audio, type: "audio/L16;rate=48000;channels=1")
        case ("GET", "/" + code) where !lockedOut:
            stream(client, as: .mjpeg, type: "multipart/x-mixed-replace; boundary=frame")
        default:
            if request.path.count > 1 { failures.append(Date()) }
            reply(client, 404, ["error": "not found"])
        }
    }

    /// Guessing the six digits is cut off after 20 wrong tries a minute.
    private var lockedOut: Bool {
        failures.removeAll { $0.timeIntervalSinceNow < -60 }
        return failures.count >= 20
    }

    private func authorized(_ request: Request, _ client: Client) -> Bool {
        let key = (request.headers["authorization"] ?? "").replacingOccurrences(of: "Bearer ", with: "")
        if tokens.contains(key) { return true }
        reply(client, 401, ["error": "not paired"])
        return false
    }

    private func pair(_ client: Client, _ request: Request) {
        guard !clients.values.contains(where: { $0.kind == .pairing }) else {
            reply(client, 409, ["error": "another computer is asking"])
            return
        }
        let raw = request.json["name"] as? String ?? "A computer"
        let name = String(raw.filter { !$0.isNewline }.prefix(40))
        client.kind = .pairing
        watchForClose(client)
        queue.asyncAfter(deadline: .now() + 60) { [weak self, weak client] in
            if let client, client.kind == .pairing { self?.drop(client) }
        }
        DispatchQueue.main.async { [weak self, weak client] in
            self?.onPair?(name) { allowed in
                self?.queue.async {
                    guard let self, let client, client.kind == .pairing else { return }
                    client.kind = .request
                    guard allowed else {
                        self.reply(client, 403, ["error": "declined"])
                        return
                    }
                    let token = (0..<32).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
                    self.tokens = Array((self.tokens + [token]).suffix(10))
                    UserDefaults.standard.set(self.tokens, forKey: "tokens")
                    self.reply(client, 200, ["token": token])
                }
            }
        }
    }

    private func replyWithStatus(_ client: Client) {
        DispatchQueue.main.async { [weak self, weak client] in
            let status = self?.status?() ?? [:]
            self?.queue.async { if let client { self?.reply(client, 200, status) } }
        }
    }

    private func reply(_ client: Client, _ code: Int, _ json: [String: Any]) {
        let body = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
        let reason = [200: "OK", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 409: "Conflict"][code] ?? "Error"
        var message = Data(("HTTP/1.1 \(code) \(reason)\r\nContent-Type: application/json\r\n"
            + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n").utf8)
        message.append(body)
        client.connection.send(content: message, contentContext: .finalMessage, isComplete: true,
                               completion: .contentProcessed { [weak self, weak client] _ in
            // Leave time for the last bytes to arrive before closing.
            self?.queue.asyncAfter(deadline: .now() + 0.5) { if let client { self?.drop(client) } }
        })
    }

    private func stream(_ client: Client, as kind: Kind, type: String) {
        let header = "HTTP/1.1 200 OK\r\nCache-Control: no-store\r\nConnection: close\r\nContent-Type: \(type)\r\n\r\n"
        client.connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self, weak client] error in
            guard let self, let client else { return }
            if error != nil { self.drop(client); return }
            client.kind = kind
            self.updateDemand()
            if kind == .h264 { self.demand.mutate { $0.needsKeyframe = true } }
            self.watchForClose(client)
        })
    }

    private func watchForClose(_ client: Client) {
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 1024) {
            [weak self, weak client] _, _, done, error in
            guard let self, let client else { return }
            if done || error != nil { self.drop(client) } else { self.watchForClose(client) }
        }
    }

    private func drop(_ client: Client) {
        guard clients.removeValue(forKey: ObjectIdentifier(client)) != nil else { return }
        let wasPairing = client.kind == .pairing
        client.connection.cancel()
        updateDemand()
        if wasPairing { DispatchQueue.main.async { [weak self] in self?.onPairCancelled?() } }
    }

    private func updateDemand() {
        let kinds = clients.values.map(\.kind)
        let now = demand.mutate { demand -> Demand in
            demand.h264 = kinds.filter { $0 == .h264 }.count
            demand.mjpeg = kinds.filter { $0 == .mjpeg }.count
            demand.audio = kinds.filter { $0 == .audio }.count
            return demand
        }
        DispatchQueue.main.async { [weak self] in self?.onDemand?(now) }
    }

    private func report(_ message: String?) {
        DispatchQueue.main.async { [weak self] in self?.onError?(message) }
    }
}
