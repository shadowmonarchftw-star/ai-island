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
        guard !topic.isEmpty else {
            Log.info("ntfy: no topic configured — push skipped")
            return
        }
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
        // Header values are latin-1; strip anything non-ASCII (emoji in a
        // session label would otherwise 400 the whole push).
        req.setValue(Self.asciiSafe(title), forHTTPHeaderField: "Title")
        req.setValue("orange_circle", forHTTPHeaderField: "Tags")
        req.setValue("default", forHTTPHeaderField: "Priority")
        req.timeoutInterval = 10

        // Two-way: Allow/Deny buttons that POST the decision to the private
        // reply topic, which NtfyReplyWatcher polls. Only for real approval
        // requests (a bare "waiting" nudge has nothing to decide).
        if let pending = session.pending, NtfyReplyWatcher.enabled {
            let replyURL = "\(NtfyReplyWatcher.server)/\(NtfyReplyWatcher.replyTopic)"
            let id = pending.id.uuidString
            // Labels must be plain ASCII — HTTP headers are latin-1, and an
            // emoji here makes ntfy reject the whole message (400, "label is
            // required").
            let actions = [
                "http, Allow, \(replyURL), method=POST, body=allow:\(id), clear=true",
                "http, Deny, \(replyURL), method=POST, body=deny:\(id), clear=true",
            ].joined(separator: "; ")
            req.setValue(actions, forHTTPHeaderField: "Actions")
        }
        URLSession.shared.dataTask(with: req) { data, resp, err in
            if let err {
                Log.error("ntfy push failed: \(err.localizedDescription)")
                return
            }
            // ntfy rejects malformed headers with 4xx — never fail silently.
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if code >= 300 {
                let detail = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                Log.error("ntfy push HTTP \(code): \(detail.prefix(200))")
            } else {
                Log.info("ntfy push HTTP \(code) → \(topic)")
            }
        }.resume()
    }

    /// HTTP header values must be ASCII — anything else breaks ntfy parsing.
    static func asciiSafe(_ s: String) -> String {
        let cleaned = s.unicodeScalars.map { $0.isASCII ? Character($0) : " " }
        return String(cleaned).trimmingCharacters(in: .whitespaces)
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
