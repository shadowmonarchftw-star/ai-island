import AppKit

/// Brings a session's host app to the front. App-level only: none of these
/// apps expose per-tab/pane/conversation navigation (Warp has no AppleScript
/// dictionary at all), so activating the app is the honest maximum.
enum AppActivator {
    static func activate(_ origin: SessionOrigin) {
        // Remote sessions have no local app; front the local terminal instead.
        if origin == .ssh {
            activate(.warp)
            return
        }
        var ids = [origin.bundleID].compactMap { $0 }
        if origin == .warp {
            ids += ["dev.warp.Warp", "dev.warp.Warp-Preview"]
        }
        for id in ids {
            if let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first {
                app.activate(options: [.activateAllWindows])
                return
            }
        }
        // Not running (or unknown bundle id) — fall back to `open -a`.
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        proc.arguments = ["-a", origin.appName]
        try? proc.run()
    }
}

enum WarpActivator {
    static func bringToFront() { AppActivator.activate(.warp) }
}
