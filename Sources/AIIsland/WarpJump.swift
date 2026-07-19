import AppKit
import ApplicationServices
import SQLite3

/// Precision jump to the Warp pane hosting a session, via Warp's internal
/// SQLite state (`terminal_panes.cwd` / `is_active`) plus Accessibility-API
/// tab cycling. Technique from open-vibe-island (re-implemented): synthetic
/// keystrokes don't reach Warp's key-equivalent lookup, but clicking the
/// "Switch to Next Tab" menu item via AX does.
///
/// This depends on Warp's unsupported internal schema. Every failure path
/// degrades to plain app activation.
enum WarpJump {
    private static let dbPath = NSHomeDirectory()
        + "/Library/Group Containers/2BBY89MBSN.dev.warp"
        + "/Library/Application Support/dev.warp.Warp-Stable/warp.sqlite"

    static func jump(cwd: String) {
        DispatchQueue.global(qos: .userInitiated).async {
            jumpSync(cwd: cwd)
        }
    }

    private static func jumpSync(cwd: String) {
        AppActivator.activate(.warp)
        guard !cwd.isEmpty, let target = paneID(forCwd: cwd) else { return }
        if isActive(paneID: target) { return }

        // Tab cycling needs Accessibility permission; prompt once.
        guard AXIsProcessTrustedWithOptions(
            [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        ) else {
            Log.info("warp jump: accessibility not granted, activation only")
            return
        }
        guard let warp = NSRunningApplication
            .runningApplications(withBundleIdentifier: SessionOrigin.warp.bundleID!).first else { return }

        for _ in 0..<15 {
            guard clickNextTab(pid: warp.processIdentifier) else {
                Log.info("warp jump: menu item not reachable, stopping")
                return
            }
            // Warp writes is_active asynchronously; poll briefly.
            for _ in 0..<6 {
                usleep(120_000)
                if isActive(paneID: target) { return }
            }
        }
        Log.info("warp jump: pane for \(cwd) not reached after cycling")
    }

    // MARK: - SQLite (read-only)

    private static func withDB<T>(_ body: (OpaquePointer) -> T?) -> T? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbPath, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            return nil
        }
        defer { sqlite3_close(db) }
        return body(db)
    }

    /// Both firmlink spellings of a path (`/tmp/x` ↔ `/private/tmp/x`).
    private static func firmlinkForms(_ cwd: String) -> [String] {
        var forms = [cwd]
        for prefix in ["/tmp", "/var", "/etc"] {
            if cwd.hasPrefix(prefix + "/") || cwd == prefix {
                forms.append("/private" + cwd)
            }
            if cwd.hasPrefix("/private" + prefix) {
                forms.append(String(cwd.dropFirst("/private".count)))
            }
        }
        return forms
    }

    private static func paneID(forCwd cwd: String) -> Int64? {
        withDB { db in
            let forms = firmlinkForms(cwd)
            let placeholders = forms.map { _ in "?" }.joined(separator: ",")
            let sql = "SELECT id FROM terminal_panes WHERE cwd IN (\(placeholders)) ORDER BY id DESC LIMIT 1"
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(stmt) }
            for (i, form) in forms.enumerated() {
                sqlite3_bind_text(stmt, Int32(i + 1), form, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return sqlite3_column_int64(stmt, 0)
        }
    }

    private static func isActive(paneID: Int64) -> Bool {
        withDB { db in
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT is_active FROM terminal_panes WHERE id = ?", -1, &stmt, nil) == SQLITE_OK else {
                return false
            }
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, paneID)
            guard sqlite3_step(stmt) == SQLITE_ROW else { return false }
            return sqlite3_column_int(stmt, 0) != 0
        } ?? false
    }

    // MARK: - AX tab cycling

    private static func clickNextTab(pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        var menuBar: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute as CFString, &menuBar) == .success,
              let bar = menuBar else { return false }

        guard let tabMenu = child(of: bar as! AXUIElement, titled: "Tab"),
              let menu = firstChild(of: tabMenu),
              let item = child(of: menu, titled: "Switch to Next Tab") else { return false }
        return AXUIElementPerformAction(item, kAXPressAction as CFString) == .success
    }

    private static func children(of element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
              let array = value as? [AXUIElement] else { return [] }
        return array
    }

    private static func firstChild(of element: AXUIElement) -> AXUIElement? {
        children(of: element).first
    }

    private static func child(of element: AXUIElement, titled title: String) -> AXUIElement? {
        for c in children(of: element) {
            var t: CFTypeRef?
            if AXUIElementCopyAttributeValue(c, kAXTitleAttribute as CFString, &t) == .success,
               (t as? String) == title {
                return c
            }
        }
        return nil
    }
}
