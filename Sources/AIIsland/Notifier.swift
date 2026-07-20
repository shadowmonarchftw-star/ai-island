import AppKit

/// Sound alert + optional ntfy push (phone/watch). System banners were
/// dropped — the island auto-expands on waiting, so a banner is redundant.
final class Notifier {
    func sessionNeedsInput(_ session: Session) {
        if !UserDefaults.standard.bool(forKey: "muted") {
            NSSound(named: "Glass")?.play()
        }
        pushNtfy(session)
    }

    /// POSTs to ntfy.sh (or a self-hosted server) if a topic is configured.
    /// One-way: the phone alert also mirrors to a paired Apple Watch / Wear OS.
    private func pushNtfy(_ session: Session) {
        let defaults = UserDefaults.standard
        let topic = (defaults.string(forKey: "ntfyTopic") ?? "").trimmingCharacters(in: .whitespaces)
        guard !topic.isEmpty else { return }
        let server = (defaults.string(forKey: "ntfyServer") ?? "https://ntfy.sh")
            .trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: "\(server)/\(topic)") else { return }

        let title = "\(session.label) needs your input"
        let body = session.pending.map { p in
            p.summary.isEmpty ? p.toolName : "\(p.toolName): \(p.summary.prefix(140))"
        } ?? (session.currentActivity ?? "\(session.agent.displayName) is waiting")

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = String(body).data(using: .utf8)
        req.setValue(title, forHTTPHeaderField: "Title")
        req.setValue("orange_circle", forHTTPHeaderField: "Tags")
        req.setValue("default", forHTTPHeaderField: "Priority")
        req.timeoutInterval = 10
        URLSession.shared.dataTask(with: req) { _, _, err in
            if let err { Log.error("ntfy push failed: \(err.localizedDescription)") }
        }.resume()
    }

    /// Fire a test push so the user can confirm topic/server before relying on it.
    static func testPush() -> String {
        let defaults = UserDefaults.standard
        let topic = (defaults.string(forKey: "ntfyTopic") ?? "").trimmingCharacters(in: .whitespaces)
        guard !topic.isEmpty else { return "Set a topic first." }
        let server = (defaults.string(forKey: "ntfyServer") ?? "https://ntfy.sh")
            .trimmingCharacters(in: .whitespaces)
        guard let url = URL(string: "\(server)/\(topic)") else { return "Invalid server URL." }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.httpBody = "If you see this on your phone, AI Island push is working.".data(using: .utf8)
        req.setValue("AI Island test", forHTTPHeaderField: "Title")
        req.setValue("white_check_mark", forHTTPHeaderField: "Tags")
        req.timeoutInterval = 10
        // A completion handler is required — a no-handler task on the shared
        // session (no delegate) silently never fires the request.
        URLSession.shared.dataTask(with: req) { _, resp, err in
            if let err { Log.error("ntfy test push failed: \(err.localizedDescription)") }
            else if let code = (resp as? HTTPURLResponse)?.statusCode { Log.info("ntfy test push HTTP \(code)") }
        }.resume()
        return "Test sent to \(server)/\(topic)"
    }
}
