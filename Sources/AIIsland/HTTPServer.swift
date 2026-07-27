import Foundation
import Network

/// Minimal HTTP/1.1 server on 127.0.0.1. Handles exactly the routes the
/// adapters and debug tooling need; connections for permission requests are
/// held open until the user decides.
final class HTTPServer {
    static let port: UInt16 = ProcessInfo.processInfo.environment["ISLAND_PORT"]
        .flatMap(UInt16.init) ?? 43117
    /// Distinguishes this process in /health so the single-instance guard
    /// can never mistake its own server for a rival's.
    static let instanceID = UUID().uuidString

    private let store: EventStore
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "island.http")

    init(store: EventStore) {
        self.store = store
    }

    func start() throws {
        try bind()
    }

    /// Binding failures surface asynchronously (e.g. "Address already in use"
    /// while an old instance is still dying) — retry until the port is ours,
    /// so the app can never run deaf with a healthy-looking UI.
    private func bind() throws {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(
            host: .ipv4(.loopback),
            port: NWEndpoint.Port(rawValue: Self.port)!
        )
        params.allowLocalEndpointReuse = true
        let listener = try NWListener(using: params)
        listener.newConnectionHandler = { [weak self] conn in
            self?.accept(conn)
        }
        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                Log.info("listening on 127.0.0.1:\(Self.port)")
            case .failed(let err):
                Log.error("listener failed: \(err) — retrying in 3s")
                self?.listener?.cancel()
                self?.queue.asyncAfter(deadline: .now() + 3) {
                    try? self?.bind()
                }
            default:
                break
            }
        }
        listener.start(queue: queue)
        self.listener = listener
    }

    // MARK: - Connection handling

    private func accept(_ conn: NWConnection) {
        conn.start(queue: queue)
        readRequest(conn, buffer: Data())
    }

    private func readRequest(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 128 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if error != nil || (isComplete && buffer.isEmpty) {
                conn.cancel()
                return
            }
            if let request = HTTPRequest(parsing: buffer) {
                self.route(request, conn)
            } else if buffer.count > 1024 * 1024 {
                self.respond(conn, status: 413, body: ["error": "payload too large"])
            } else if isComplete {
                conn.cancel()
            } else {
                self.readRequest(conn, buffer: buffer)
            }
        }
    }

    private func route(_ req: HTTPRequest, _ conn: NWConnection) {
        switch (req.method, req.path) {
        case ("GET", "/health"):
            respond(conn, status: 200, body: ["ok": true, "app": "AIIsland",
                                             "instance": Self.instanceID])

        case ("GET", "/sessions"):
            DispatchQueue.main.async {
                let json = self.store.snapshotJSON()
                self.respondRaw(conn, status: 200, body: json)
            }

        case ("POST", "/event"):
            handleEvent(req, conn)

        case ("POST", "/decide"):
            handleDecide(req, conn)

        default:
            respond(conn, status: 404, body: ["error": "not found"])
        }
    }

    private func handleEvent(_ req: HTTPRequest, _ conn: NWConnection) {
        let decoder = JSONDecoder()
        guard let event = try? decoder.decode(AgentEvent.self, from: req.body) else {
            let raw = String(data: req.body.prefix(512), encoding: .utf8) ?? "<binary>"
            Log.error("unparseable /event payload: \(raw)")
            respond(conn, status: 400, body: ["error": "bad event payload"])
            return
        }

        // One-shot responder that serializes the decision back to the adapter.
        let responded = Atomic(false)
        let respondOnce: (Decision, String?) -> Void = { [weak self] decision, reason in
            guard let self, !responded.getAndSet(true) else { return }
            var body: [String: Any] = ["decision": decision.rawValue]
            if let reason { body["reason"] = reason }
            self.respond(conn, status: 200, body: body)
        }

        DispatchQueue.main.async {
            self.store.handle(event: event, respond: respondOnce)
            // If the event was held (permission request), watch for the
            // adapter hanging up (hook timeout / agent death).
            if !responded.get() {
                self.watchForDisconnect(conn, event: event)
            }
        }
    }

    /// While a permission request is held, keep a receive pending; EOF or
    /// error means the adapter gave up — clear the stale pending entry.
    private func watchForDisconnect(_ conn: NWConnection, event: AgentEvent) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] _, _, isComplete, error in
            guard let self else { return }
            if isComplete || error != nil {
                DispatchQueue.main.async {
                    let key = "\(event.agent.rawValue):\(event.sessionId)"
                    if let session = self.store.sessions.first(where: { $0.id == key }),
                       let pending = session.pending {
                        Log.info("adapter disconnected for \(key); clearing pending request")
                        self.store.connectionDropped(requestID: pending.id)
                    }
                    conn.cancel()
                }
            } else {
                self.watchForDisconnect(conn, event: event)
            }
        }
    }

    /// Debug endpoint: resolve a pending request without the UI.
    private func handleDecide(_ req: HTTPRequest, _ conn: NWConnection) {
        guard let obj = try? JSONSerialization.jsonObject(with: req.body) as? [String: Any],
              let idStr = obj["request_id"] as? String,
              let requestID = UUID(uuidString: idStr),
              let decisionStr = obj["decision"] as? String,
              let decision = Decision(rawValue: decisionStr) else {
            respond(conn, status: 400, body: ["error": "expected {request_id, decision: allow|allow_always|deny}"])
            return
        }
        DispatchQueue.main.async {
            self.store.resolve(requestID: requestID, decision: decision, reason: obj["reason"] as? String)
            self.respond(conn, status: 200, body: ["ok": true])
        }
    }

    // MARK: - Response writing

    private func respond(_ conn: NWConnection, status: Int, body: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: body)) ?? Data("{}".utf8)
        respondRaw(conn, status: status, body: data)
    }

    private func respondRaw(_ conn: NWConnection, status: Int, body: Data) {
        let reason = status == 200 ? "OK" : "Error"
        var head = "HTTP/1.1 \(status) \(reason)\r\n"
        head += "Content-Type: application/json\r\n"
        head += "Content-Length: \(body.count)\r\n"
        head += "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        payload.append(body)
        conn.send(content: payload, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }
}

// MARK: - Request parsing

struct HTTPRequest {
    let method: String
    let path: String
    let body: Data

    /// Returns nil if the buffer doesn't yet contain a complete request.
    init?(parsing buffer: Data) {
        guard let headerEnd = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let head = String(data: buffer[..<headerEnd.lowerBound], encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else { return nil }

        var contentLength = 0
        for line in lines.dropFirst() {
            let kv = line.split(separator: ":", maxSplits: 1)
            if kv.count == 2, kv[0].lowercased() == "content-length" {
                contentLength = Int(kv[1].trimmingCharacters(in: .whitespaces)) ?? 0
            }
        }
        let bodyStart = headerEnd.upperBound
        guard buffer.count - bodyStart >= contentLength else { return nil }

        self.method = String(parts[0])
        self.path = String(parts[1].split(separator: "?").first ?? parts[1])
        self.body = buffer.subdata(in: bodyStart..<(bodyStart + contentLength))
    }
}

// MARK: - Small helpers

final class Atomic {
    private var value: Bool
    private let lock = NSLock()
    init(_ v: Bool) { value = v }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
    func getAndSet(_ v: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let old = value; value = v; return old
    }
}

enum Log {
    static let path = ("~/Library/Logs/AIIsland/app.log" as NSString).expandingTildeInPath

    static func info(_ msg: String) { write("INFO", msg) }
    static func error(_ msg: String) { write("ERROR", msg) }

    private static func write(_ level: String, _ msg: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) [\(level)] \(msg)\n"
        FileHandle.standardError.write(Data(line.utf8))
        let dir = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? line.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }
}
