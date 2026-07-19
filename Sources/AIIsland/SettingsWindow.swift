import AppKit
import SwiftUI

struct SettingsView: View {
    @AppStorage("muted") private var muted = false
    @AppStorage("centerLabel") private var centerLabel = true
    @State private var health: [HealthItem] = []
    @State private var installerOutput = ""
    @State private var installerRunning = false

    var body: some View {
        Form {
            Section("Island") {
                Toggle("Play sound when a session needs input", isOn: $muted.inverted)
                Toggle("Show activity label in the bar center (non-notch area)", isOn: $centerLabel)
            }

            Section("Hook health") {
                ForEach(health) { item in
                    HStack(alignment: .top) {
                        Image(systemName: item.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                            .foregroundStyle(item.ok ? .green : .orange)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.id).font(.system(size: 12, weight: .semibold))
                            Text(item.detail).font(.system(size: 10)).foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                }
                HStack {
                    Button(installerRunning ? "Running…" : "Run hook installer") {
                        runInstaller()
                    }
                    .disabled(installerRunning)
                    Button("Re-check") { health = HookHealth.check() }
                }
                if !installerOutput.isEmpty {
                    ScrollView {
                        Text(installerOutput)
                            .font(.system(size: 9, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(height: 100)
                }
            }

            Section {
                HStack {
                    Text("AI Island · local server on 127.0.0.1:\(String(HTTPServer.port))")
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                    Spacer()
                    Button("Quit AI Island") { NSApp.terminate(nil) }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 480)
        .onAppear { health = HookHealth.check() }
    }

    private func runInstaller() {
        installerRunning = true
        installerOutput = ""
        let script = HookHealth.repoRoot + "/scripts/install-hooks.sh"
        DispatchQueue.global().async {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/bash")
            proc.arguments = [script]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = pipe
            do {
                try proc.run()
                proc.waitUntilExit()
                let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                DispatchQueue.main.async {
                    installerOutput = out
                    installerRunning = false
                    health = HookHealth.check()
                }
            } catch {
                DispatchQueue.main.async {
                    installerOutput = "failed to run \(script): \(error.localizedDescription)"
                    installerRunning = false
                }
            }
        }
    }
}

extension Binding where Value == Bool {
    var inverted: Binding<Bool> {
        Binding(get: { !wrappedValue }, set: { wrappedValue = !$0 })
    }
}

final class SettingsWindowController {
    private var window: NSWindow?

    func show() {
        if window == nil {
            let w = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 460, height: 480),
                styleMask: [.titled, .closable],
                backing: .buffered, defer: false)
            w.title = "AI Island Settings"
            w.contentView = NSHostingView(rootView: SettingsView())
            w.isReleasedWhenClosed = false
            w.center()
            window = w
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}
