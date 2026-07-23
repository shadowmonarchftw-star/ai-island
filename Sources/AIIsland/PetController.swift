import AppKit
import Combine
import SwiftUI

/// A small floating "pet" — an animated sprite you can park anywhere on
/// screen. Entirely optional and independent of the island: either surface
/// can be enabled alone, or both together.
///
/// Clicking it opens a compact popover with just the session that needs you
/// (including Allow/Deny), rather than the full board.
final class PetController {
    static var enabled: Bool {
        UserDefaults.standard.bool(forKey: "showPet")
    }

    private let store: EventStore
    private var panel: KeyablePanel?
    private var popover: KeyablePanel?
    private var cancellables: Set<AnyCancellable> = []
    private let size: CGFloat = 58

    init(store: EventStore) {
        self.store = store
        // Re-evaluate the popover contents whenever the board changes.
        store.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                DispatchQueue.main.async { self?.refreshPopoverIfOpen() }
            }
            .store(in: &cancellables)
    }

    // MARK: - Lifecycle

    func applyPreference() {
        if Self.enabled { show() } else { hide() }
    }

    func show() {
        if panel == nil { build() }
        panel?.orderFrontRegardless()
    }

    func hide() {
        closePopover()
        panel?.orderOut(nil)
    }

    private func build() {
        let p = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: size, height: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        // Drag anywhere on the sprite; taps still reach the SwiftUI gesture.
        p.isMovableByWindowBackground = true
        p.contentView = NSHostingView(rootView: PetView(store: store) { [weak self] in
            self?.togglePopover()
        })
        p.setFrame(NSRect(origin: restoredOrigin(), size: NSSize(width: size, height: size)),
                   display: true)
        panel = p

        // Remember wherever the user drops it.
        NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification, object: p, queue: .main
        ) { [weak self] _ in
            guard let self, let f = self.panel?.frame else { return }
            UserDefaults.standard.set(["x": f.origin.x, "y": f.origin.y], forKey: "petOrigin")
            self.repositionPopover()
        }
    }

    /// Saved spot, clamped back on-screen (a display can be unplugged between
    /// runs), else a sensible default near the top-right.
    private func restoredOrigin() -> NSPoint {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        var origin = NSPoint(x: visible.maxX - size - 40, y: visible.maxY - size - 40)
        if let saved = UserDefaults.standard.dictionary(forKey: "petOrigin") as? [String: CGFloat],
           let x = saved["x"], let y = saved["y"] {
            origin = NSPoint(x: x, y: y)
        }
        origin.x = min(max(origin.x, visible.minX), visible.maxX - size)
        origin.y = min(max(origin.y, visible.minY), visible.maxY - size)
        return origin
    }

    func resetPosition() {
        UserDefaults.standard.removeObject(forKey: "petOrigin")
        panel?.setFrame(NSRect(origin: restoredOrigin(),
                               size: NSSize(width: size, height: size)), display: true)
    }

    /// A session needs input — make sure the pet is visible and pop its card.
    func alert() {
        guard Self.enabled else { return }
        show()
        openPopover()
    }

    // MARK: - Popover

    private func togglePopover() {
        if popover == nil { openPopover() } else { closePopover() }
    }

    private func openPopover() {
        closePopover()
        let width: CGFloat = 300
        let p = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 120),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.level = .statusBar
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.contentView = NSHostingView(rootView: PetPopoverView(store: store) { [weak self] in
            self?.closePopover()
        })
        popover = p
        repositionPopover()
        p.orderFrontRegardless()
        p.makeKey()
    }

    private func closePopover() {
        popover?.orderOut(nil)
        popover = nil
    }

    private func refreshPopoverIfOpen() {
        guard popover != nil else { return }
        repositionPopover()
    }

    /// Sits under the pet, flipping above it near the bottom of the screen and
    /// staying inside the visible frame horizontally.
    private func repositionPopover() {
        guard let pop = popover, let pet = panel,
              let hosting = pop.contentView else { return }
        hosting.layoutSubtreeIfNeeded()
        let fit = hosting.fittingSize
        let size = NSSize(width: 300, height: max(fit.height, 80))
        let visible = (NSScreen.screens.first { $0.frame.intersects(pet.frame) }
                       ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        var x = pet.frame.midX - size.width / 2
        x = min(max(x, visible.minX + 8), visible.maxX - size.width - 8)
        var y = pet.frame.minY - size.height - 8          // below the pet
        if y < visible.minY + 8 {
            y = pet.frame.maxY + 8                        // no room: flip above
        }
        pop.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: size), display: true)
    }
}

// MARK: - Pet sprite

struct PetView: View {
    @ObservedObject var store: EventStore
    let onTap: () -> Void

    /// Waiting beats working beats most-recent — the pet shows what matters.
    private var focus: Session? {
        store.sessions.first { $0.status == .waiting }
            ?? store.sessions.first { $0.status == .working }
            ?? store.sessions.first
    }

    var body: some View {
        let session = focus
        ZStack {
            Circle()
                .fill(.black.opacity(0.82))
                .overlay(
                    Circle().strokeBorder(
                        session?.status == .waiting
                            ? Color(red: 1.0, green: 0.62, blue: 0.25)
                            : .white.opacity(0.10),
                        lineWidth: session?.status == .waiting ? 2 : 1)
                )
                .shadow(color: .black.opacity(0.45), radius: 6, y: 2)

            if let session {
                PixelSpriteView(agent: session.agent, status: session.status, seed: session.id)
                    .frame(width: 30, height: 26)
            } else {
                Text("✳")
                    .font(.system(size: 15, weight: .black))
                    .foregroundStyle(Color(white: 0.4))
            }

            if store.waitingCount > 0 {
                Text("\(store.waitingCount)")
                    .font(.system(size: 10, weight: .heavy))
                    .foregroundStyle(.white)
                    .frame(width: 17, height: 17)
                    .background(Circle().fill(Color(red: 1.0, green: 0.62, blue: 0.25)))
                    .offset(x: 19, y: -19)
            }
        }
        .frame(width: 58, height: 58)
        .contentShape(Circle())
        .onTapGesture(perform: onTap)
        .help("AI Island — drag to move, click for details")
    }
}

// MARK: - Compact popover

struct PetPopoverView: View {
    @ObservedObject var store: EventStore
    let onClose: () -> Void
    @State private var denyReason = ""

    private var urgent: Session? {
        store.sessions.first { $0.pending != nil }
            ?? store.sessions.first { $0.status == .waiting }
            ?? store.sessions.first { $0.status == .working }
            ?? store.sessions.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let s = urgent {
                HStack(spacing: 7) {
                    PixelSpriteView(agent: s.agent, status: s.status, seed: s.id)
                        .frame(width: 22, height: 20)
                    Text(s.label)
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Spacer()
                    Text(s.agent.displayName)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill(agentColor(s.agent)))
                }
                if let activity = s.currentActivity, s.status != .done {
                    Text(activity)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(s.status == .waiting
                                         ? Color(red: 1.0, green: 0.62, blue: 0.25)
                                         : Color(red: 0.45, green: 0.90, blue: 0.45))
                        .lineLimit(2)
                } else if let reply = s.lastAssistantReply {
                    Text(reply)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Color(white: 0.6))
                        .lineLimit(2)
                }

                if let pending = s.pending {
                    Divider().overlay(.white.opacity(0.12))
                    Text(pending.toolName)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                    if !pending.summary.isEmpty {
                        Text(pending.summary)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(Color(white: 0.7))
                            .lineLimit(3)
                            .padding(5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 5).fill(.black.opacity(0.4)))
                    }
                    if pending.options.isEmpty {
                        TextField("Deny reason (optional)", text: $denyReason)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 10))
                        HStack(spacing: 6) {
                            Button("✓ Allow") {
                                store.resolve(requestID: pending.id, decision: .allow)
                            }
                            .buttonStyle(.borderedProminent).tint(.green)
                            Button("✕ Deny") {
                                let r = denyReason.trimmingCharacters(in: .whitespaces)
                                store.resolve(requestID: pending.id, decision: .deny,
                                              reason: r.isEmpty ? "Denied from AI Island" : r)
                                denyReason = ""
                            }
                            .buttonStyle(.bordered).tint(.red)
                        }
                        .font(.system(size: 11, weight: .semibold))
                    } else {
                        ForEach(pending.options, id: \.self) { option in
                            Button(option) {
                                store.resolve(requestID: pending.id, decision: .deny,
                                              reason: "The user answered: \(option)")
                            }
                            .buttonStyle(.bordered).tint(.orange)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }

                if store.activeCount > 1 {
                    Text("+\(store.activeCount - 1) other session\(store.activeCount == 2 ? "" : "s")")
                        .font(.system(size: 9))
                        .foregroundStyle(Color(white: 0.45))
                }
            } else {
                Text("No active agent sessions")
                    .font(.system(size: 11))
                    .foregroundStyle(Color(white: 0.5))
            }
        }
        .padding(11)
        .frame(width: 300)
        .background(Color(red: 0.075, green: 0.078, blue: 0.085),
                    in: RoundedRectangle(cornerRadius: 13, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 13, style: .continuous)
                .strokeBorder(.white.opacity(0.08))
        )
        .environment(\.colorScheme, .dark)
    }

    private func agentColor(_ agent: AgentKind) -> Color {
        switch agent {
        case .claudeCode: return Color(red: 0.85, green: 0.50, blue: 0.25)
        case .codex: return Color(red: 0.30, green: 0.45, blue: 0.85)
        case .gemini: return Color(red: 0.45, green: 0.35, blue: 0.85)
        case .antigravity: return Color(red: 0.15, green: 0.60, blue: 0.55)
        case .cursor: return Color(red: 0.35, green: 0.38, blue: 0.42)
        case .openCode: return Color(red: 0.55, green: 0.45, blue: 0.20)
        case .grok: return Color(red: 0.20, green: 0.20, blue: 0.24)
        }
    }
}
