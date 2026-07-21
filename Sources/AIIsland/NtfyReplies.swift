import Foundation

/// Two-way ntfy: the phone alert carries Allow/Deny action buttons that POST
/// to a private reply topic; this watcher polls that topic (outbound only —
/// no tunnel, no exposed port) and resolves the matching held request.
///
/// Safety model: replies are accepted only while a request with that exact
/// id is live, the reply topic is random and separate from the alert topic,
/// and messages older than the request are ignored. Off unless a reply topic
/// is set AND phone replies are enabled.
final class NtfyReplyWatcher {
    private let store: EventStore
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "island.ntfy-replies", qos: .utility)
    /// Unix seconds of the newest reply consumed — replies at or before this
    /// are ignored so a restart can't replay old taps.
    private var since: Int = Int(Date().timeIntervalSince1970)
    private var inFlight = false
    /// ntfy's `since=` is inclusive, so the same message comes back on every
    /// poll — dedup by message id (bounded) instead of re-handling it.
    private var seenIDs: [String] = []

    init(store: EventStore) {
        self.store = store
    }

    static var enabled: Bool {
        UserDefaults.standard.bool(forKey: "ntfyReplies")
            && !replyTopic.isEmpty
    }

    static var replyTopic: String {
        (UserDefaults.standard.string(forKey: "ntfyReplyTopic") ?? "")
            .trimmingCharacters(in: .whitespaces)
    }

    static var server: String {
        (UserDefaults.standard.string(forKey: "ntfyServer") ?? "https://ntfy.sh")
            .trimmingCharacters(in: .whitespaces)
    }

    /// Generates an unguessable reply topic so a leaked alert topic can't be
    /// used to approve commands.
    static func generateReplyTopic() -> String {
        let hex = (0..<12).map { _ in String(format: "%x", Int.random(in: 0..<16)) }.joined()
        return "ai-island-rp-\(hex)"
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 2, repeating: 3.0)
        t.setEventHandler { [weak self] in self?.poll() }
        t.resume()
        timer = t
    }

    private func poll() {
        guard Self.enabled, !inFlight else { return }
        // Only poll while something is actually awaiting a decision.
        let hasPending = DispatchQueue.main.sync { store.sessions.contains { $0.pending != nil } }
        guard hasPending else { return }

        guard let url = URL(string: "\(Self.server)/\(Self.replyTopic)/json?poll=1&since=\(since)") else { return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 10
        inFlight = true
        URLSession.shared.dataTask(with: req) { [weak self] data, _, err in
            guard let self else { return }
            defer { self.inFlight = false }
            if let err {
                Log.error("ntfy reply poll failed: \(err.localizedDescription)")
                return
            }
            guard let data, let text = String(data: data, encoding: .utf8) else { return }
            for line in text.split(separator: "\n") {
                guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                      obj["event"] as? String == "message" else { continue }
                if let t = obj["time"] as? Int { self.since = max(self.since, t) }
                if let id = obj["id"] as? String {
                    if self.seenIDs.contains(id) { continue }
                    self.seenIDs.append(id)
                    if self.seenIDs.count > 200 { self.seenIDs.removeFirst(100) }
                }
                guard let body = obj["message"] as? String else { continue }
                self.apply(reply: body.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }.resume()
    }

    /// Body format: "allow:<request-uuid>" / "deny:<request-uuid>".
    private func apply(reply: String) {
        let parts = reply.split(separator: ":", maxSplits: 1)
        guard parts.count == 2 else { return }
        let verb = parts[0].lowercased()
        guard verb == "allow" || verb == "deny",
              let requestID = UUID(uuidString: String(parts[1])) else { return }

        DispatchQueue.main.async {
            // Accept only if that exact request is still live.
            guard self.store.sessions.contains(where: { $0.pending?.id == requestID }) else {
                Log.info("ntfy reply for unknown/expired request \(requestID) — ignored")
                return
            }
            Log.info("ntfy reply: \(verb) \(requestID)")
            self.store.resolve(requestID: requestID,
                               decision: verb == "allow" ? .allow : .deny,
                               reason: verb == "deny" ? "Denied from phone" : nil)
        }
    }
}
