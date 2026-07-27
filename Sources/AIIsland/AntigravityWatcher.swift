import Foundation
import SQLite3

/// Monitor-only integration for Google Antigravity. No hooks API exists, but
/// each conversation writes plaintext state under
/// `~/.gemini/antigravity/brain/<conversation-id>/`:
///   - `.system_generated/logs/transcript.jsonl` — steps (USER_INPUT,
///     PLANNER_RESPONSE, RUN_COMMAND, VIEW_FILE, …) with status
///   - `task.md` — markdown checkbox task list
///   - `task.md.metadata.json` — human summary, used as the session title
/// This is reverse-engineered, undocumented format — the watcher is defensive
/// and logs loudly when shapes change. Allow/Deny is impossible from here;
/// approvals live in Antigravity's own UI.
final class AntigravityWatcher {
    private let store: EventStore
    private let roots: [String]
    private let queue = DispatchQueue(label: "island.antigravity-watcher", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var offsets: [String: UInt64] = [:]
    private var taskMtimes: [String: Date] = [:]
    private var titleMtimes: [String: Date] = [:]
    private var seeded = false
    /// Convos whose pending question we've already surfaced.
    private var questionFlagged: Set<String> = []

    init(store: EventStore, roots: [String]? = nil) {
        self.store = store
        if let env = ProcessInfo.processInfo.environment["ISLAND_ANTIGRAVITY_DIR"] {
            self.roots = [env]
        } else {
            // Both Antigravity variants write the same brain layout.
            self.roots = roots ?? [
                ("~/.gemini/antigravity/brain" as NSString).expandingTildeInPath,
                ("~/.gemini/antigravity-ide/brain" as NSString).expandingTildeInPath,
            ]
        }
    }

    /// Fast while a transcript is growing, slower once everything is quiet.
    /// The idle rate stays close to the active one because it also bounds how
    /// long a new Antigravity conversation takes to appear on the board.
    private static let activeInterval: TimeInterval = 2.5
    private static let idleInterval: TimeInterval = 3.0
    private static let settleAfter = 5
    private var quietScans = 0
    private var interval: TimeInterval = AntigravityWatcher.activeInterval

    /// Re-arms the timer only when the cadence actually changes.
    private func retime(_ new: TimeInterval) {
        guard new != interval, let t = timer else { return }
        interval = new
        t.schedule(deadline: .now() + new, repeating: new)
    }

    func start() {
        let existing = roots.filter { FileManager.default.fileExists(atPath: $0) }
        guard !existing.isEmpty else {
            Log.info("antigravity watcher: no brain dirs present, skipping")
            return
        }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1.5, repeating: interval)
        t.setEventHandler { [weak self] in self?.scan() }
        t.resume()
        timer = t
        Log.info("antigravity watcher on \(existing.joined(separator: ", "))")
    }

    // MARK: - Scan

    private func scan() {
        var sawNewBytes = false
        for root in roots {
            if scanRoot(root) { sawNewBytes = true }
            if seeded { checkConversations(root: root) }
        }
        seeded = true
        if sawNewBytes {
            quietScans = 0
            retime(Self.activeInterval)
        } else {
            quietScans += 1
            if quietScans >= Self.settleAfter { retime(Self.idleInterval) }
        }
    }

    /// Pending-attention pass over conversation dbs — independent of the
    /// transcripts, because approval/question steps never reach them.
    private func checkConversations(root: String) {
        let fm = FileManager.default
        let convDir = ((root as NSString).deletingLastPathComponent as NSString)
            .appendingPathComponent("conversations")
        guard let files = try? fm.contentsOfDirectory(atPath: convDir) else { return }
        let origin: SessionOrigin = root.contains("antigravity-ide") ? .antigravityIDE : .antigravity
        let cutoff = Date().addingTimeInterval(-48 * 3600)
        for file in files where file.hasSuffix(".db") {
            let path = (convDir as NSString).appendingPathComponent(file)
            guard let mtime = (try? fm.attributesOfItem(atPath: path)[.modificationDate]) as? Date,
                  mtime > cutoff else { continue }
            checkPendingAttention(dbPath: path, convo: String(file.dropLast(3)), origin: origin)
        }
    }

    /// Returns true when any transcript grew, which keeps the fast cadence.
    @discardableResult
    private func scanRoot(_ root: String) -> Bool {
        var grew = false
        let fm = FileManager.default
        guard let convos = try? fm.contentsOfDirectory(atPath: root) else { return false }
        let cutoff = Date().addingTimeInterval(-48 * 3600)
        for convo in convos where !convo.hasPrefix(".") && !convo.contains("temp") {
            let dir = (root as NSString).appendingPathComponent(convo)
            let transcript = dir + "/.system_generated/logs/transcript.jsonl"
            guard let attrs = try? fm.attributesOfItem(atPath: transcript),
                  let mtime = attrs[.modificationDate] as? Date, mtime > cutoff else { continue }
            let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0

            if offsets[transcript] == nil && !seeded {
                offsets[transcript] = size    // pre-existing: follow appends only
                continue
            }
            let offset = offsets[transcript] ?? 0
            let origin: SessionOrigin = root.contains("antigravity-ide") ? .antigravityIDE : .antigravity
            if size > offset {
                grew = true
                consumeTranscript(path: transcript, convo: convo, from: offset, to: size, origin: origin)
                refreshSidecars(dir: dir, convo: convo, fm: fm)
            }
        }
        return grew
    }

    private func consumeTranscript(path: String, convo: String, from: UInt64, to: UInt64, origin: SessionOrigin) {
        guard let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }
        handle.seek(toFileOffset: from)
        guard let data = try? handle.read(upToCount: Int(to - from)) else { return }
        var consumed = from
        var start = data.startIndex
        var events: [AgentEvent] = []
        while let nl = data[start...].firstIndex(of: 0x0A) {
            let line = data.subdata(in: start..<nl)
            consumed += UInt64(nl - start + 1)
            start = data.index(after: nl)
            if var event = Self.parse(line: line, convo: convo) {
                event.origin = origin.rawValue
                events.append(event)
            }
        }
        offsets[path] = consumed
        for event in events {
            DispatchQueue.main.async {
                self.store.handle(event: event) { _, _ in }   // monitor-only
            }
        }
    }

    /// task.md → tasks card; metadata summary → session title.
    private func refreshSidecars(dir: String, convo: String, fm: FileManager) {
        let taskPath = dir + "/task.md"
        if let m = (try? fm.attributesOfItem(atPath: taskPath)[.modificationDate]) as? Date,
           m != taskMtimes[taskPath],
           let text = try? String(contentsOfFile: taskPath, encoding: .utf8) {
            taskMtimes[taskPath] = m
            let tasks = Self.parseTaskList(text)
            if !tasks.isEmpty {
                var e = Self.baseEvent(convo: convo)
                e.tasks = tasks
                DispatchQueue.main.async { self.store.handle(event: e) { _, _ in } }
            }
        }
        let metaPath = dir + "/task.md.metadata.json"
        if let m = (try? fm.attributesOfItem(atPath: metaPath)[.modificationDate]) as? Date,
           m != titleMtimes[metaPath],
           let data = fm.contents(atPath: metaPath),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let summary = obj["summary"] as? String, !summary.isEmpty {
            titleMtimes[metaPath] = m
            var e = Self.baseEvent(convo: convo)
            e.sessionTitle = String(summary.prefix(120))
            DispatchQueue.main.async { self.store.handle(event: e) { _, _ in } }
        }
    }

    // MARK: - Pending questions (conversation sqlite)

    /// Questions AND command approvals never reach the transcript — they live
    /// in `conversations/<id>.db`, `steps` table. Any last step with status 9
    /// is awaiting the user (138 = ask_question, 21 = command approval, …).
    /// Display-only: no answer channel exists; the card sends the user to
    /// Antigravity. Reverse-engineered schema.
    private func checkPendingAttention(dbPath: String, convo: String, origin: SessionOrigin) {
        var db: OpaquePointer?
        guard sqlite3_open_v2("file:\(dbPath)?immutable=1", &db,
                              SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              let db else { return }
        defer { sqlite3_close(db) }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db,
            "SELECT step_type, status, step_payload FROM steps ORDER BY idx DESC LIMIT 1",
            -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_step(stmt) == SQLITE_ROW else { return }

        let status = sqlite3_column_int(stmt, 1)
        let pending = status == 9

        if pending, !questionFlagged.contains(convo) {
            questionFlagged.insert(convo)
            var message = "Needs your attention in Antigravity"
            if let bytes = sqlite3_column_blob(stmt, 2) {
                let count = Int(sqlite3_column_bytes(stmt, 2))
                let data = Data(bytes: bytes, count: count)
                if let m = Self.attentionMessage(from: data) { message = m }
            }
            var e = Self.baseEvent(convo: convo)
            e.origin = origin.rawValue
            e.status = "waiting"
            e.toolInputSummary = message + " — respond in Antigravity"
            DispatchQueue.main.async { self.store.handle(event: e) { _, _ in } }
        } else if !pending, questionFlagged.contains(convo) {
            questionFlagged.remove(convo)
            var e = Self.baseEvent(convo: convo)
            e.origin = origin.rawValue
            e.status = "working"
            DispatchQueue.main.async { self.store.handle(event: e) { _, _ in } }
        }
    }

    /// Builds a human line from the pending step's proto blob: the first
    /// embedded JSON object holds either a question or a command approval.
    static func attentionMessage(from data: Data) -> String? {
        guard let start = data.range(of: Data("{\"".utf8))?.lowerBound else { return nil }
        var depth = 0
        var end = start
        for i in start..<min(data.count, start + 8192) {
            let b = data[i]
            if b == UInt8(ascii: "{") { depth += 1 }
            if b == UInt8(ascii: "}") {
                depth -= 1
                if depth == 0 { end = i + 1; break }
            }
        }
        guard end > start,
              let obj = try? JSONSerialization.jsonObject(with: data[start..<end]) as? [String: Any] else {
            return nil
        }
        if let questions = obj["questions"] as? [[String: Any]],
           let text = questions.first?["question"] as? String {
            return "Q: " + String(text.prefix(180))
        }
        if let summary = obj["toolSummary"] as? String {
            let cmd = obj["CommandLine"] as? String
            return "Approve: " + String(summary.prefix(120))
                + (cmd.map { " (\(String($0.prefix(60))))" } ?? "")
        }
        if let cmd = obj["CommandLine"] as? String {
            return "Approve command: " + String(cmd.prefix(120))
        }
        return nil
    }

    // MARK: - Parsing

    private static func baseEvent(convo: String) -> AgentEvent {
        AgentEvent(agent: .antigravity, sessionId: convo, eventType: .notification,
                   toolName: nil, toolInputSummary: nil, cwd: nil, terminalPid: nil,
                   timestamp: nil, status: nil, sessionTitle: nil, userPrompt: nil,
                   assistantReply: nil, tasks: nil, origin: nil)
    }

    static func parse(line: Data, convo: String) -> AgentEvent? {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              let type = obj["type"] as? String else { return nil }
        let content = (obj["content"] as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var e = baseEvent(convo: convo)
        e.timestamp = obj["created_at"] as? String

        switch type {
        case "USER_INPUT":
            var text = content
            if let r = text.range(of: "<USER_REQUEST>") {
                text = String(text[r.upperBound...])
            }
            if let r = text.range(of: "</USER_REQUEST>") {
                text = String(text[..<r.lowerBound])
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            e.userPrompt = String(text.prefix(300))
            e.status = "working"
            return e

        case "PLANNER_RESPONSE":
            guard !content.isEmpty else { return nil }
            e.assistantReply = String(content.prefix(500))
            // Turns typically end on a planner response; if more steps follow,
            // the next tool event flips the session back to working.
            e.status = "done"
            return e

        case "RUN_COMMAND", "CODE_ACTION", "VIEW_FILE", "GREP_SEARCH",
             "LIST_DIRECTORY", "GENERIC":
            var t = baseEvent(convo: convo)
            t = AgentEvent(agent: .antigravity, sessionId: convo, eventType: .toolStart,
                           toolName: type.lowercased(), toolInputSummary: String(content.prefix(300)),
                           cwd: nil, terminalPid: nil, timestamp: obj["created_at"] as? String,
                           status: nil, sessionTitle: nil, userPrompt: nil,
                           assistantReply: nil, tasks: nil, origin: nil)
            return t

        case "ERROR_MESSAGE":
            guard !content.isEmpty else { return nil }
            e.assistantReply = "⚠︎ " + String(content.prefix(400))
            return e

        default:
            return nil   // CONVERSATION_HISTORY, SYSTEM_MESSAGE, etc.
        }
    }

    /// `- [x] done` / `- [ ] open` / `- [/]`, `- [-]` treated as in progress.
    static func parseTaskList(_ text: String) -> [TaskItem] {
        var out: [TaskItem] = []
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("- [") , line.count > 5 else { continue }
            let marker = line[line.index(line.startIndex, offsetBy: 3)]
            let subject = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces)
            guard !subject.isEmpty else { continue }
            let status: String
            switch marker {
            case "x", "X": status = "done"
            case "/", "-": status = "in_progress"
            default: status = "open"
            }
            out.append(TaskItem(subject: String(subject.prefix(120)), status: status))
            if out.count == 20 { break }
        }
        return out
    }
}
