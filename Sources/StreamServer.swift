import Foundation
import Network

/// Serves the newest camera frame as MJPEG over HTTP at /<code>.
/// All mutable state is only touched on `queue`.
final class StreamServer {
    static let port: UInt16 = 8080

    private final class Client {
        let connection: NWConnection
        var streaming = false
        var busy = false
        init(_ connection: NWConnection) { self.connection = connection }
    }

    private let queue = DispatchQueue(label: "phonecam.server")
    private let code: String
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: Client] = [:]

    /// Called on the main queue.
    var onClientCount: ((Int) -> Void)?
    var onError: ((String?) -> Void)?

    init(code: String) { self.code = code }

    func start() {
        queue.async { [weak self] in
            guard let self, self.listener == nil else { return }
            do {
                let tcp = NWProtocolTCP.Options()
                tcp.noDelay = true
                let parameters = NWParameters(tls: nil, tcp: tcp)
                parameters.allowLocalEndpointReuse = true
                let listener = try NWListener(
                    using: parameters,
                    on: NWEndpoint.Port(rawValue: Self.port)!
                )
                listener.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready: self?.report(nil)
                    case .failed(let error): self?.report("Server failed: \(error)")
                    default: break
                    }
                }
                listener.newConnectionHandler = { [weak self] in self?.accept($0) }
                listener.start(queue: self.queue)
                self.listener = listener
            } catch {
                self.report("Server failed: \(error)")
            }
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.listener?.cancel()
            self.listener = nil
            self.clients.values.forEach { $0.connection.cancel() }
            self.clients.removeAll()
            self.notifyCount()
        }
    }

    func send(jpeg: Data) {
        queue.async { [weak self] in
            guard let self else { return }
            let ready = self.clients.values.filter { $0.streaming && !$0.busy }
            guard !ready.isEmpty else { return }
            var part = Data("--frame\r\nContent-Type: image/jpeg\r\nContent-Length: \(jpeg.count)\r\n\r\n".utf8)
            part.append(jpeg)
            part.append(Data("\r\n".utf8))
            for client in ready {
                // Slow connections skip frames instead of building up delay.
                client.busy = true
                client.connection.send(content: part, completion: .contentProcessed { [weak self, weak client] error in
                    guard let client else { return }
                    client.busy = false
                    if error != nil { self?.drop(client) }
                })
            }
        }
    }

    private func accept(_ connection: NWConnection) {
        guard clients.count < 4 else { connection.cancel(); return }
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
        readRequest(client, buffer: Data())
        queue.asyncAfter(deadline: .now() + 5) { [weak self, weak client] in
            if let client, !client.streaming { self?.drop(client) }
        }
    }

    private func readRequest(_ client: Client, buffer: Data) {
        client.connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) {
            [weak self, weak client] data, _, done, error in
            guard let self, let client else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if buffer.range(of: Data("\r\n\r\n".utf8)) != nil {
                self.respond(client, request: buffer)
            } else if done || error != nil || buffer.count > 8192 {
                self.drop(client)
            } else {
                self.readRequest(client, buffer: buffer)
            }
        }
    }

    private func respond(_ client: Client, request: Data) {
        let text = String(decoding: request, as: UTF8.self)
        let line = text.components(separatedBy: "\r\n").first ?? ""
        let fields = line.split(separator: " ")
        guard fields.count >= 2, fields[0] == "GET", fields[1] == "/\(code)" else {
            let reply = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            client.connection.send(content: Data(reply.utf8), completion: .contentProcessed { [weak self] _ in
                self?.drop(client)
            })
            return
        }
        let header = "HTTP/1.1 200 OK\r\nCache-Control: no-store\r\nConnection: close\r\n"
            + "Content-Type: multipart/x-mixed-replace; boundary=frame\r\n\r\n"
        client.connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if error != nil { self.drop(client); return }
            client.streaming = true
            self.notifyCount()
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
        client.streaming = false
        client.connection.cancel()
        notifyCount()
    }

    private func notifyCount() {
        let count = clients.values.filter { $0.streaming }.count
        DispatchQueue.main.async { [weak self] in self?.onClientCount?(count) }
    }

    private func report(_ message: String?) {
        DispatchQueue.main.async { [weak self] in self?.onError?(message) }
    }
}
