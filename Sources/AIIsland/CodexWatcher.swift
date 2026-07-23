import Foundation

/// Monitor-only integration for Codex sessions that don't run hooks
/// (Codex Desktop / IDE extension). Tails `~/.codex/sessions/**/*.jsonl`
/// rollout files and feeds normalized events into the shared EventStore.
/// Sessions appear on the board with status/prompt/reply, but Allow/Deny is
/// impossible here — approvals live inside the Codex app's own UI. If the
/// same session also fires CLI hooks, both sources merge on the session id.
final class CodexWatcher {
    private let store: EventStore
    private let root: String
    private let queue = DispatchQueue(label: "island.codex-watcher", qos: .utility)
    private var timer: DispatchSourceTimer?
    /// Byte offset already consumed, per file path.
    private var offsets: [String: UInt64] = [:]
    /// Files that existed before launch and were fully skipped once.
    private var seeded = false
    /// Codex writes no approval events to rollouts; a tool call with no
    /// output for this long usually means its approval dialog is up.
    static let stallSecs = TimeInterval(
        ProcessInfo.processInfo.environment["ISLAND_CODEX_STALL_SECS"].flatMap(Double.init) ?? 45)
    private var pendingCallAt: [String: Date] = [:]
    private var pendingCallName: [String: String] = [:]
    private var stallFlagged: Set<String> = []

    init(store: EventStore, root: String? = nil) {
        self.store = store
        self.root = root
            ?? ProcessInfo.processInfo.environment["ISLAND_CODEX_DIR"]
            ?? ("~/.codex/sessions" as NSString).expandingTildeInPath
    }

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 2.0)
        t.setEventHandler { [weak self] in self?.scan() }
        t.resume()
        timer = t
        Log.info("codex watcher on \(root)")
    }

    // MARK: - Scanning

    private func scan() {
        let fm = FileManager.default
        guard let files = try? recentRolloutFiles(fm) else { return }
        for path in files {
            let attrs = try? fm.attributesOfItem(atPath: path)
            let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
            if offsets[path] == nil && !seeded {
                // Pre-existing file at launch: skip history, follow appends.
                offsets[path] = size
                continue
            }
            let offset = offsets[path] ?? 0
            if size > offset { consume(path: path, from: offset, to: size) }
        }
        if seeded { checkStalls() }
        seeded = true
    }

    /// Rollout files modified in the last 48h, walking the y/m/d layout.
    private func recentRolloutFiles(_ fm: FileManager) throws -> [String] {
        guard let en = fm.enumerator(atPath: root) else { return [] }
        let cutoff = Date().addingTimeInterval(-48 * 3600)
        var out: [String] = []
        for case let rel as String in en {
            guard rel.hasSuffix(".jsonl"), rel.contains("rollout-") else { continue }
            let full = (root as NSString).appendingPathComponent(rel)
            if let mtime = (try? fm.attributesOfItem(atPath: full)[.modificationDate]) as? Date,
               mtime > cutoff {
                out.append(full)
            }
        }
        return out
    }

    private func consume(path: String, from: UInt64, to: UInt64) {
        guard let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }
        handle.seek(toFileOffset: from)
        guard let data = try? handle.read(upToCount: Int(to - from)) else { return }
        // Only consume complete lines; carry partial tail to the next scan.
        var consumed = from
        var lines: [Data] = []
        var start = data.startIndex
        while let nl = data[start...].firstIndex(of: 0x0A) {
            lines.append(data.subdata(in: start..<nl))
            consumed += UInt64(nl - start + 1)
            start = data.index(after: nl)
        }
        offsets[path] = consumed
        let sessionID = Self.sessionID(fromFilename: path)
        for line in lines {
            if let event = Self.parse(line: line, sessionID: sessionID) {
                trackStallState(event)
                DispatchQueue.main.async {
                    self.store.handle(event: event) { _, _ in }   // monitor-only: decisions discarded
                }
            }
        }
    }

    // MARK: - Approval stall nudge

    private func trackStallState(_ event: AgentEvent) {
        let sid = event.sessionId
        switch event.eventType {
        case .toolStart:
            pendingCallAt[sid] = Date()
            // Remember which call is outstanding: naming it in the nudge is the
            // only detail we can offer, since Codex Desktop records nothing
            // about the approval itself.
            pendingCallName[sid] = event.toolName
            clearStall(sid)
        case .toolEnd:
            pendingCallAt.removeValue(forKey: sid)
            pendingCallName.removeValue(forKey: sid)
            clearStall(sid)
        case .notification where event.status == "done" || event.userPrompt != nil:
            pendingCallAt.removeValue(forKey: sid)
            pendingCallName.removeValue(forKey: sid)
            clearStall(sid)
        default:
            break
        }
    }

    private func clearStall(_ sid: String) {
        guard stallFlagged.remove(sid) != nil else { return }
        let e = AgentEvent(agent: .codex, sessionId: sid, eventType: .notification,
                           toolName: nil, toolInputSummary: nil, cwd: nil,
                           terminalPid: nil, timestamp: nil, status: "working",
                           sessionTitle: nil, userPrompt: nil, assistantReply: nil,
                           tasks: nil, origin: nil, agentPid: nil, questionOptions: nil)
        DispatchQueue.main.async { self.store.handle(event: e) { _, _ in } }
    }

    private func checkStalls() {
        let now = Date()
        for (sid, at) in pendingCallAt where !stallFlagged.contains(sid) {
            guard now.timeIntervalSince(at) > Self.stallSecs else { continue }
            stallFlagged.insert(sid)
            // "May", not "needs": a slow tool call looks identical to one
            // sitting behind an approval prompt, and Codex Desktop writes no
            // approval event to tell them apart.
            let named = pendingCallName[sid].map { "May need your approval in Codex: \($0)" }
            let e = AgentEvent(agent: .codex, sessionId: sid, eventType: .notification,
                               toolName: nil,
                               toolInputSummary: named
                                   ?? "May need your approval in Codex (command pending)",
                               cwd: nil, terminalPid: nil, timestamp: nil, status: "waiting",
                               sessionTitle: nil, userPrompt: nil, assistantReply: nil,
                               tasks: nil, origin: nil, agentPid: nil, questionOptions: nil)
            DispatchQueue.main.async { self.store.handle(event: e) { _, _ in } }
        }
    }

    /// rollout-2026-07-18T20-03-56-<uuid>.jsonl → uuid
    static func sessionID(fromFilename path: String) -> String {
        let base = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        if base.count > 36 {
            let uuid = String(base.suffix(36))
            if UUID(uuidString: uuid) != nil { return uuid }
        }
        return base
    }

    // MARK: - Line → normalized event

    static func parse(line: Data, sessionID: String) -> AgentEvent? {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = obj["type"] as? String else { return nil }
        let payload = obj["payload"] as? [String: Any] ?? [:]

        func event(_ kind: EventType) -> AgentEvent {
            AgentEvent(agent: .codex, sessionId: sessionID, eventType: kind,
                       toolName: nil, toolInputSummary: nil, cwd: nil,
                       terminalPid: nil, timestamp: obj["timestamp"] as? String,
                       status: nil, sessionTitle: nil, userPrompt: nil,
                       assistantReply: nil, tasks: nil, origin: nil)
        }

        switch type {
        case "session_meta":
            var e = event(.sessionStart)
            e.cwd = payload["cwd"] as? String
            let originator = (payload["originator"] as? String) ?? ""
            e.origin = originator.lowercased().contains("desktop")
                ? SessionOrigin.codexDesktop.rawValue
                : SessionOrigin.warp.rawValue
            return e

        case "turn_context":
            var e = event(.notification)
            e.cwd = payload["cwd"] as? String
            e.status = "working"
            e.model = payload["model"] as? String
            return e

        case "event_msg":
            guard let sub = payload["type"] as? String else { return nil }
            var e = event(.notification)
            switch sub {
            case "thread_settings_applied":
                if let ts = payload["thread_settings"] as? [String: Any],
                   let m = ts["model"] as? String {
                    e.model = m
                    e.status = "working"
                    return e
                }
                return nil
            case "task_started":
                e.status = "working"
            case "task_complete", "turn_complete":
                e.status = "done"
                if let msg = payload["last_agent_message"] as? String, !msg.isEmpty {
                    e.assistantReply = String(msg.prefix(500))
                }
            case "user_message":
                if let msg = payload["message"] as? String {
                    e.userPrompt = String(msg.prefix(300))
                }
            case "agent_message":
                if let msg = payload["message"] as? String {
                    e.assistantReply = String(msg.prefix(500))
                }
            case let s where s.contains("approval_request"):
                // Can't answer from here — surface as waiting so the user
                // knows to switch to the Codex app.
                e.status = "waiting"
                e.toolInputSummary = "Approve in the Codex app (no remote decision channel)"
            default:
                return nil
            }
            return e

        case "response_item":
            guard let sub = payload["type"] as? String else { return nil }
            switch sub {
            case "message":
                let role = payload["role"] as? String
                let text = Self.joinContent(payload["content"])
                guard !text.isEmpty else { return nil }
                var e = event(.notification)
                if role == "user" {
                    // Skip synthetic context blobs the desktop app injects.
                    if text.hasPrefix("<") { return nil }
                    e.userPrompt = String(text.prefix(300))
                } else if role == "assistant" {
                    e.assistantReply = String(text.prefix(500))
                } else {
                    return nil
                }
                return e
            case "function_call", "custom_tool_call", "local_shell_call":
                var e = event(.toolStart)
                e.toolName = payload["name"] as? String ?? "shell"
                if let args = payload["arguments"] as? String {
                    e.toolInputSummary = String(args.prefix(300))
                }
                return e
            case "function_call_output":
                return event(.toolEnd)
            default:
                return nil
            }

        default:
            return nil
        }
    }

    private static func joinContent(_ content: Any?) -> String {
        guard let items = content as? [[String: Any]] else { return "" }
        return items.compactMap { $0["text"] as? String }.joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
