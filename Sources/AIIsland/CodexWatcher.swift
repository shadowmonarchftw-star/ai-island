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

    /// Stay responsive while a rollout is being written, back off once the
    /// files go quiet — same shape as DiscoveryWatcher's cadence.
    private static let activeInterval: TimeInterval = 2.0
    /// Deliberately close to the active rate: this doubles as the worst case
    /// for a brand-new Codex Desktop session appearing on the board, and
    /// glanceability is the point of the app. Measured headless idle CPU was
    /// 2.23% before this file's changes, 0.70% with the cheaper scan and no
    /// backoff, 0.52% here, and 0.33% at an 8s idle — the last step buys
    /// ~0.2 points for several extra seconds of latency, which is a bad trade.
    private static let idleInterval: TimeInterval = 3.0
    /// Consecutive scans with no new bytes before backing off.
    private static let settleAfter = 5
    private var quietScans = 0
    private var interval: TimeInterval = CodexWatcher.activeInterval

    func start() {
        // Nothing to tail on a machine without Codex; don't pay for a timer.
        guard FileManager.default.fileExists(atPath: root) else {
            Log.info("codex watcher: \(root) not present, skipping")
            return
        }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: interval)
        t.setEventHandler { [weak self] in self?.scan() }
        t.resume()
        timer = t
        Log.info("codex watcher on \(root)")
    }

    /// Re-arms the timer only when the cadence actually changes.
    private func retime(_ new: TimeInterval) {
        guard new != interval, let t = timer else { return }
        interval = new
        t.schedule(deadline: .now() + new, repeating: new)
    }

    // MARK: - Scanning

    private func scan() {
        let fm = FileManager.default
        guard let files = try? recentRolloutFiles(fm) else { return }
        var sawNewBytes = false
        for path in files {
            let attrs = try? fm.attributesOfItem(atPath: path)
            let size = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
            if offsets[path] == nil && !seeded {
                // Pre-existing file at launch: skip history, follow appends.
                offsets[path] = size
                continue
            }
            let offset = offsets[path] ?? 0
            if size > offset {
                sawNewBytes = true
                consume(path: path, from: offset, to: size)
            }
        }
        if seeded { checkStalls() }
        seeded = true
        // A stall can only be detected while we are still watching, so keep the
        // fast cadence until the pending-call set is empty too.
        if sawNewBytes || !pendingCallAt.isEmpty {
            quietScans = 0
            retime(Self.activeInterval)
        } else {
            quietScans += 1
            if quietScans >= Self.settleAfter { retime(Self.idleInterval) }
        }
    }

    /// The few most recent `YYYY/MM/DD` directories under root.
    ///
    /// Chosen from what is actually on disk rather than from today's date, so
    /// this still finds an active session whose directory is older than the
    /// calendar window. Only directory names are read — no per-file stats —
    /// which is what makes this cheap compared with walking every session.
    private func newestDayDirs(_ fm: FileManager) -> [String] {
        func sortedEntries(_ path: String) -> [String] {
            (try? fm.contentsOfDirectory(atPath: path))?.filter { !$0.hasPrefix(".") }.sorted() ?? []
        }
        var days: [String] = []
        // Two years / two months of tail covers a year or month rollover.
        for year in sortedEntries(root).suffix(2) {
            let yDir = (root as NSString).appendingPathComponent(year)
            for month in sortedEntries(yDir).suffix(2) {
                let mDir = (yDir as NSString).appendingPathComponent(month)
                for day in sortedEntries(mDir) {
                    days.append((mDir as NSString).appendingPathComponent(day))
                }
            }
        }
        // Zero-padded components sort chronologically. Five days rather than
        // the two the 48h cutoff strictly needs: after a restart nothing is
        // tracked yet, so a still-active session whose directory is a few days
        // old would otherwise be invisible. Only directory names are read here,
        // so widening the window costs almost nothing.
        return Array(days.sorted().suffix(5))
    }

    /// Rollout files modified in the last 48h.
    ///
    /// Codex lays sessions out as `<root>/YYYY/MM/DD/rollout-*.jsonl`, and a
    /// brand-new rollout always lands in today's directory — so only the last
    /// few day directories can hold a file we have not seen yet. Reading those
    /// directly replaces a full recursive walk of the whole history on every
    /// tick, which cost O(all sessions ever) and grew without bound.
    private func recentRolloutFiles(_ fm: FileManager) throws -> [String] {
        let cutoff = Date().addingTimeInterval(-48 * 3600)
        var out: [String] = []
        for dir in newestDayDirs(fm) {
            guard let names = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for name in names where name.hasSuffix(".jsonl") && name.contains("rollout-") {
                let full = (dir as NSString).appendingPathComponent(name)
                if let mtime = (try? fm.attributesOfItem(atPath: full)[.modificationDate]) as? Date,
                   mtime > cutoff {
                    out.append(full)
                }
            }
        }
        // A session started days ago keeps appending to the directory it was
        // created in, so keep following files we already track while they stay
        // fresh — and drop them once they go quiet, so offsets cannot grow
        // without bound.
        for path in offsets.keys where !out.contains(path) {
            guard let mtime = (try? fm.attributesOfItem(atPath: path)[.modificationDate]) as? Date,
                  mtime > cutoff else {
                offsets.removeValue(forKey: path)
                continue
            }
            out.append(path)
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
