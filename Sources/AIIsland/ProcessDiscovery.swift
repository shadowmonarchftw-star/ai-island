import AppKit
import Foundation

/// Zero-config fallback discovery.
///
/// Hooks are the primary source of truth — they are the only thing that can
/// carry an approval request — but they need an installer run, and when a hook
/// silently breaks the island simply shows nothing and reads as a dead app.
/// This layer answers a narrower question the OS can always answer: *is an
/// agent process running right now?*
///
/// Technique ported from realfishsam/agent-notch (itself from
/// open-vibe-island): `ps` finds terminal-attached agent processes, one batched
/// `lsof` maps each to the transcript file it holds open and its cwd.
///
/// Everything produced here is read-only ("observed"). It never touches a
/// session a hook owns, never carries a pending request, and is never
/// persisted — worst case it finds nothing and the app behaves exactly as it
/// did before.
struct DiscoveredAgent {
    let kind: AgentKind
    let pid: Int
    let tty: String
    let cwd: String?
    let transcriptPath: String?

    /// Transcript written recently ⇒ the agent is mid-turn. Only a heuristic:
    /// there is a short afterglow at the end of a turn, which is precisely
    /// what hooks exist to remove.
    var looksBusy: Bool {
        guard let transcriptPath,
              let attrs = try? FileManager.default.attributesOfItem(atPath: transcriptPath),
              let mtime = attrs[.modificationDate] as? Date else { return false }
        return Date().timeIntervalSince(mtime) < 30
    }

    /// Claude and Codex both name the transcript after the session id, so this
    /// matches a discovered process to a hook session exactly rather than by
    /// the cwd approximation.
    var sessionHint: String? {
        guard let transcriptPath else { return nil }
        return URL(fileURLWithPath: transcriptPath).deletingPathExtension().lastPathComponent
    }

    var lastWrite: Date? {
        guard let transcriptPath,
              let attrs = try? FileManager.default.attributesOfItem(atPath: transcriptPath) else { return nil }
        return attrs[.modificationDate] as? Date
    }
}

enum ProcessDiscovery {
    // agent-notch uses 0.5s/0.2s and notes that Process-spawn overhead under
    // load (a codex swarm compiling) blows straight through them, at which
    // point every agent reads as dead. Generous budgets, one batched lsof.
    private static let psTimeout: TimeInterval = 2.0
    private static let lsofTimeout: TimeInterval = 2.0

    /// Blocking — call off the main thread.
    static func scan() -> [DiscoveredAgent] {
        guard let psOut = run("/bin/ps", ["-Ao", "pid=,ppid=,tty=,command="], timeout: psTimeout) else {
            return []
        }
        var candidates: [(pid: String, tty: String, kind: AgentKind)] = []
        for line in psOut.split(whereSeparator: \.isNewline) {
            let parts = line.trimmingCharacters(in: .whitespacesAndNewlines)
                .split(maxSplits: 3, whereSeparator: \.isWhitespace)
            guard parts.count == 4 else { continue }
            let pid = String(parts[0]), tty = String(parts[2])
            let command = String(parts[3]).trimmingCharacters(in: .whitespacesAndNewlines)
            // A TTY is required: it is what distinguishes an interactive agent
            // from background tooling that happens to share the name.
            guard tty != "??", !command.isEmpty else { continue }
            guard let kind = classify(command) else { continue }
            candidates.append((pid, tty, kind))
        }
        guard !candidates.isEmpty else { return [] }

        let chunks = lsofChunks(pids: candidates.map(\.pid))
        var out: [DiscoveredAgent] = []
        var claimed = Set<String>()
        for (pid, tty, kind) in candidates {
            let lsof = chunks[pid] ?? ""
            let cwd = workingDirectory(from: lsof)
            // Claude subagents run in .claude/worktrees/agent-* — they are
            // detail on the parent session, not sessions of their own.
            if kind == .claudeCode, let cwd, cwd.contains("/.claude/worktrees/agent-") { continue }
            let path: String?
            switch kind {
            case .claudeCode:
                // Claude appends and closes, so lsof usually shows no open
                // jsonl for it; cwd is the fallback identity.
                path = bestClaudeTranscript(in: lsof, cwd: cwd) ?? newestClaudeTranscript(cwd: cwd)
                guard path != nil || cwd != nil else { continue }
            case .codex:
                path = bestCodexTranscript(in: lsof)
            default:
                path = nil
            }
            // One session per terminal: a transcript path if we have one,
            // otherwise the tty.
            guard claimed.insert("\(kind.rawValue):\(path ?? tty)").inserted else { continue }
            out.append(DiscoveredAgent(kind: kind, pid: Int(pid) ?? 0, tty: tty,
                                       cwd: cwd, transcriptPath: path))
        }
        return out
    }

    /// Interpreters that front a script — the agent's name is the next token.
    /// Gemini and OpenCode ship as node scripts, so matching only argv[0]
    /// would never see them.
    private static let interpreters: Set<String> = [
        "node", "bun", "deno", "python", "python3", "ruby", "perl",
        "sh", "bash", "zsh",
    ]

    private static func classify(_ command: String) -> AgentKind? {
        let lowered = command.lowercased()
        if lowered.contains("/.local/bin/claude") { return .claudeCode }
        let tokens = lowered.split(separator: " ").map(String.init)
        guard let first = tokens.first else { return nil }
        var exe = (first as NSString).lastPathComponent
        if Self.interpreters.contains(exe), tokens.count > 1,
           !tokens[1].hasPrefix("-") {
            exe = (tokens[1] as NSString).lastPathComponent
        }
        for ext in [".js", ".mjs", ".cjs"] where exe.hasSuffix(ext) {
            exe = String(exe.dropLast(ext.count))
        }
        switch exe {
        case "claude": return .claudeCode
        case "codex": return .codex
        case "gemini": return .gemini
        case "opencode": return .openCode
        default:
            if lowered.contains("/codex/codex") { return .codex }
            return nil
        }
    }

    /// One lsof for every pid; `-Fn` output is split on its `p<pid>` markers.
    private static func lsofChunks(pids: [String]) -> [String: String] {
        guard !pids.isEmpty,
              let text = run("/usr/sbin/lsof",
                             ["-a", "-p", pids.joined(separator: ","), "-Fn"],
                             timeout: lsofTimeout) else { return [:] }
        var chunks: [String: String] = [:]
        var current: String?
        var buffer = ""
        for line in text.split(whereSeparator: \.isNewline) {
            if line.first == "p" {
                if let p = current { chunks[p] = buffer }
                current = String(line.dropFirst())
                buffer = ""
            } else {
                buffer += line + "\n"
            }
        }
        if let p = current { chunks[p] = buffer }
        return chunks
    }

    private static func workingDirectory(from lsof: String) -> String? {
        let lines = lsof.split(whereSeparator: \.isNewline).map(String.init)
        for i in lines.indices where lines[i] == "fcwd" && lines.indices.contains(i + 1) {
            let next = lines[i + 1]
            guard next.first == "n" else { continue }
            let v = String(next.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            if v.hasPrefix("/") { return v }
        }
        return nil
    }

    private static func paths(in lsof: String, containing fragment: String) -> [String] {
        lsof.split(whereSeparator: \.isNewline).compactMap {
            guard $0.first == "n" else { return nil }
            let v = String($0.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            return v.contains(fragment) && v.hasSuffix(".jsonl") ? v : nil
        }
    }

    private static func bestClaudeTranscript(in lsof: String, cwd: String?) -> String? {
        let all = paths(in: lsof, containing: "/.claude/projects/")
        // One claude process can hold several project transcripts open; prefer
        // the one whose encoded project dir matches the process cwd.
        if all.count > 1, let cwd {
            let encoded = cwd.replacingOccurrences(of: "/", with: "-")
            if let preferred = all.first(where: { $0.contains(encoded) }) { return preferred }
        }
        return all.first
    }

    /// Claude appends-and-closes, so its transcript is almost never in lsof —
    /// without it every observed Claude row would read as permanently idle.
    /// The project dir is derived from cwd: every character outside
    /// [A-Za-z0-9_-] becomes "-", so "/Users/me/ai island" maps to
    /// "-Users-me-ai-island". Newest .jsonl in that dir is the live turn.
    private static func newestClaudeTranscript(cwd: String?) -> String? {
        guard let cwd, !cwd.isEmpty else { return nil }
        let encoded = String(cwd.map { ch in
            ch.isLetter || ch.isNumber || ch == "-" || ch == "_" ? ch : "-"
        })
        let dir = NSHomeDirectory() + "/.claude/projects/" + encoded
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return nil }
        let fm = FileManager.default
        return names.filter { $0.hasSuffix(".jsonl") }
            .map { dir + "/" + $0 }
            .max {
                let a = (try? fm.attributesOfItem(atPath: $0)[.modificationDate] as? Date) ?? nil
                let b = (try? fm.attributesOfItem(atPath: $1)[.modificationDate] as? Date) ?? nil
                return (a ?? .distantPast) < (b ?? .distantPast)
            }
    }

    private static func bestCodexTranscript(in lsof: String) -> String? {
        // Rollout filenames embed a timestamp, so the greatest name is newest.
        paths(in: lsof, containing: "/.codex/sessions/").max {
            URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent
                < URL(fileURLWithPath: $1).deletingPathExtension().lastPathComponent
        }
    }

    private static func run(_ path: String, _ args: [String], timeout: TimeInterval) -> String? {
        guard FileManager.default.isExecutableFile(atPath: path) else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        // A watchdog SIGKILLs the child if it overruns. SIGKILL (not the old
        // SIGTERM, which ps/lsof can stall on) is uncatchable, so the kernel
        // closes the child's stdout — readDataToEndOfFile below then hits EOF
        // and waitUntilExit returns. The read runs inline on the caller's
        // serial discovery queue, so no worker thread is ever abandoned. The
        // previous detached-thread design leaked one thread per stalled scan,
        // eventually exhausting the GCD pool and starving the main thread.
        let killer = DispatchWorkItem {
            if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: killer)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        killer.cancel()
        // lsof/ps often exit non-zero on partial access, so keep their output;
        // only discard when our watchdog SIGKILLed an overrunning scan.
        return p.terminationReason == .uncaughtSignal ? nil : String(data: data, encoding: .utf8)
    }
}

/// Polls `ProcessDiscovery` and hands the result to the store.
final class DiscoveryWatcher {
    /// Defaults on — the point of this layer is that it works before setup.
    static var enabled: Bool {
        UserDefaults.standard.object(forKey: "processDiscovery") as? Bool ?? true
    }

    // Every poll spawns ps and lsof, so a fixed fast cadence pays that cost
    // forever even on a machine where nothing has changed for an hour. Stay
    // fast while the picture is moving, back off once it settles. (Idea from
    // FunplayAI/EchoIsland's scan-loop notes; their numbers are 3s/15s too.)
    private static let activeInterval: TimeInterval = 3
    private static let idleInterval: TimeInterval = 15
    /// Consecutive identical scans before backing off.
    private static let settleAfter = 4

    private let store: EventStore
    private let queue = DispatchQueue(label: "ai-island.discovery", qos: .utility)
    private var timer: Timer?
    private var interval: TimeInterval = DiscoveryWatcher.activeInterval
    private var unchanged = 0
    private var lastSignature: Set<String> = []

    init(store: EventStore) { self.store = store }

    func start() { tick() }

    /// Scheduled after each scan completes rather than on a repeating timer,
    /// so a slow ps can never stack scans on top of each other.
    private func scheduleNext() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
            self?.tick()
        }
    }

    private func tick() {
        guard Self.enabled else {
            store.applyDiscovery([])
            interval = Self.idleInterval   // nothing to scan; just keep a pulse
            scheduleNext()
            return
        }
        queue.async { [weak self] in
            let found = ProcessDiscovery.scan()
            DispatchQueue.main.async {
                guard let self else { return }
                self.store.applyDiscovery(found)
                self.adjustCadence(found)
                self.scheduleNext()
            }
        }
    }

    private func adjustCadence(_ found: [DiscoveredAgent]) {
        // Busy-ness is part of the signature: a transcript being written keeps
        // the cadence fast for as long as the agent is actually working.
        let signature = Set(found.map { "\($0.kind.rawValue):\($0.pid):\($0.looksBusy)" })
        if signature == lastSignature {
            unchanged += 1
        } else {
            unchanged = 0
            lastSignature = signature
        }
        let next = unchanged >= Self.settleAfter ? Self.idleInterval : Self.activeInterval
        if next != interval {
            Log.info("discovery cadence → \(Int(next))s")
            interval = next
        }
    }
}
