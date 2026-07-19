import AppKit
import Combine
import SwiftUI

/// Shared UI state for the notch island.
final class NotchState: ObservableObject {
    /// Bar grown downward into the full session list.
    @Published var expanded = false
    /// User clicked the menu-bar icon / bar: stay open until unpinned.
    @Published var pinned = false
    /// One-shot attention bounce of the closed bar (needs-input pop).
    @Published var popping = false
}

/// Persistent island hugging the notch: an always-visible black bar flush with
/// the top of the built-in screen, wings on both sides of the notch showing
/// compact status. Hover (or click) expands it downward into the session list.
/// On screens without a notch it renders the same bar below the menu bar.
final class PanelController {
    private let panel: KeyablePanel
    private let hosting: NSHostingView<NotchRootView>
    private let state = NotchState()
    private let store: EventStore
    private var cancellables: Set<AnyCancellable> = []
    private var collapseWork: DispatchWorkItem?

    init(store: EventStore, usageMonitor: UsageMonitor) {
        self.store = store
        hosting = NSHostingView(rootView: NotchRootView(store: store, state: state, usageMonitor: usageMonitor))
        panel = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 40),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.hidesOnDeactivate = false
        panel.contentView = hosting
        panel.isReleasedWhenClosed = false

        state.$expanded
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] expanded in
                guard let self else { return }
                // Window geometry changes instantly in both directions — only
                // content animates. Deferred shrinking (to let the collapse
                // spring play) mis-centered the bar; instant resize is the
                // behavior that has always been correct.
                self.layout(expanded: expanded)
                if expanded { self.panel.makeKey() }
            }
            .store(in: &cancellables)
        // Content growth/shrink while expanded (rows appearing etc.).
        store.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in
                DispatchQueue.main.async { self?.layout() }
            }
            .store(in: &cancellables)
    }

    // MARK: - Geometry

    /// Deterministic screen pick: notched display, else the built-in panel,
    /// else main. Never varies with which window is key, so the island can't
    /// drift between layouts.
    private var screen: NSScreen? {
        let screens = NSScreen.screens
        if let notched = screens.first(where: { $0.safeAreaInsets.top > 0 }) { return notched }
        if let builtin = screens.first(where: { s in
            guard let id = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return false }
            return CGDisplayIsBuiltin(id) != 0
        }) { return builtin }
        return NSScreen.main ?? screens.first
    }

    /// (barHeight, notchWidth, hasNotch) for the target screen. The bar always
    /// lives in the menu-bar strip at the physical top; on screens/display
    /// modes without a reported notch safe-area it matches the menu bar height
    /// and fakes a notch-sized center.
    static func notchMetrics(_ screen: NSScreen) -> (barHeight: CGFloat, notchWidth: CGFloat, hasNotch: Bool) {
        let inset = screen.safeAreaInsets.top
        if inset > 0 {
            var notchWidth: CGFloat = 180
            if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
                notchWidth = screen.frame.width - left.width - right.width
            }
            return (inset, notchWidth, true)
        }
        let menuBarHeight = max(screen.frame.maxY - screen.visibleFrame.maxY, 24)
        // Wider fake-notch center so the activity label has room.
        return (menuBarHeight, 210, false)
    }

    var isVisible: Bool { panel.isVisible }

    func show() {
        layout()
        panel.orderFrontRegardless()
    }

    func hide() { panel.orderOut(nil) }

    func toggle() {
        state.pinned.toggle()
        state.expanded = state.pinned || store.sessions.contains { $0.pending != nil }
        show()
    }

    /// Waiting session appeared — bounce the bar, then open.
    func expandForAttention() {
        state.popping = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.state.popping = false
        }
        state.expanded = true
        show()
    }

    func layout(expanded: Bool? = nil) {
        guard let screen else { return }
        let m = Self.notchMetrics(screen)
        let isExpanded = expanded ?? state.expanded

        // Widths are fixed per mode — never derived from fittingSize, which
        // still includes mid-transition content and would mis-center the bar.
        // On screens with an exposed notch the collapsed island is EXACTLY the
        // cutout's size (invisible merge); a slim chin below it appears only
        // while sessions are active.
        let collapsedWidth = m.hasNotch ? m.notchWidth : m.notchWidth + 2 * NotchRootView.wingWidth
        let expandedWidth = max(m.notchWidth + 2 * NotchRootView.wingWidth, 480)
        let width = isExpanded ? expandedWidth : collapsedWidth

        let height: CGFloat
        if isExpanded {
            hosting.layoutSubtreeIfNeeded()
            height = min(hosting.fittingSize.height, screen.frame.height * 0.75)
        } else {
            let chin: CGFloat = (m.hasNotch && store.activeCount > 0) ? NotchRootView.chinHeight : 0
            height = m.barHeight + chin
        }

        // Always flush with the physical top — the bar overlays the menu-bar
        // strip (window level > menu bar), hugging the notch when present.
        let topY = screen.frame.maxY
        let origin = NSPoint(x: screen.frame.midX - width / 2, y: topY - height)
        panel.setFrame(NSRect(origin: origin, size: NSSize(width: width, height: height)), display: true)
    }

    // MARK: - Hover intent (called from SwiftUI)

    func hoverChanged(_ inside: Bool) {
        collapseWork?.cancel()
        if inside {
            state.expanded = true
        } else {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let mustStay = self.state.pinned || self.store.sessions.contains { $0.pending != nil }
                if !mustStay { self.state.expanded = false }
            }
            collapseWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
        }
    }
}

final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

// MARK: - Root view: bar + optional expanded list

struct NotchRootView: View {
    @ObservedObject var store: EventStore
    @ObservedObject var state: NotchState
    @ObservedObject var usageMonitor: UsageMonitor
    static let wingWidth: CGFloat = 64

    /// Injected by AppDelegate so hover reaches the controller.
    static var hoverSink: ((Bool) -> Void)?

    private var metrics: (barHeight: CGFloat, notchWidth: CGFloat, hasNotch: Bool) {
        if let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main {
            return PanelController.notchMetrics(screen)
        }
        return (30, 170, false)
    }

    @State private var hovering = false

    /// Island motion language: soft spring for open/close, snappier
    /// under-damped spring for the attention pop.
    static let openSpring = Animation.spring(response: 0.42, dampingFraction: 0.8)
    static let popSpring = Animation.spring(response: 0.3, dampingFraction: 0.5)

    var body: some View {
        let m = metrics
        VStack(spacing: 0) {
            notchBar(m)
                .scaleEffect(barScale, anchor: .top)
                .animation(Self.popSpring, value: state.popping)
                .animation(Self.openSpring, value: hovering)
            if state.expanded {
                IslandPanelView(store: store, usageMonitor: usageMonitor)
                    .padding(.top, 6)
                    // Springy grow on open; plain fast fade on close because
                    // the window shrinks instantly and would clip a long
                    // removal animation.
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.92, anchor: .top).combined(with: .opacity),
                        removal: .opacity
                    ))
            }
        }
        .fixedSize()
        .onHover { inside in
            hovering = inside
            NotchRootView.hoverSink?(inside)
        }
        .animation(Self.openSpring, value: state.expanded)
        .environment(\.colorScheme, .dark)
    }

    private var barScale: CGFloat {
        if state.popping { return 1.07 }
        if hovering && !state.expanded { return 1.04 }
        return 1.0
    }

    @AppStorage("centerLabel") private var showCenterLabel = true
    static let chinHeight: CGFloat = 18

    @ViewBuilder
    private func notchBar(_ m: (barHeight: CGFloat, notchWidth: CGFloat, hasNotch: Bool)) -> some View {
        if m.hasNotch {
            exactNotchBar(m)
        } else {
            wingedBar(m)
        }
    }

    /// Exposed-notch mode: the island is the cutout itself — pure black,
    /// exact width/height. Sessions add a slim chin strip below the cutout.
    private func exactNotchBar(_ m: (barHeight: CGFloat, notchWidth: CGFloat, hasNotch: Bool)) -> some View {
        VStack(spacing: 0) {
            Color.black.frame(width: m.notchWidth, height: m.barHeight)
            if store.activeCount > 0 {
                HStack(spacing: 5) {
                    ForEach(store.sessions.prefix(3)) { session in
                        PixelSpriteView(seed: session.id, status: session.status)
                            .frame(width: 13, height: 9)
                    }
                    Spacer(minLength: 4)
                    if store.waitingCount > 0 {
                        BreathingView {
                            HStack(spacing: 2) {
                                Image(systemName: "exclamationmark.circle.fill")
                                    .font(.system(size: 8, weight: .bold))
                                Text("\(store.waitingCount)")
                                    .font(.system(size: 9, weight: .heavy))
                            }
                            .foregroundStyle(Color(red: 1.0, green: 0.62, blue: 0.25))
                        }
                    } else {
                        HStack(spacing: 2) {
                            Circle()
                                .fill(Color(red: 0.45, green: 0.90, blue: 0.45))
                                .frame(width: 5, height: 5)
                            Text("\(store.activeCount)")
                                .font(.system(size: 9, weight: .heavy))
                                .foregroundStyle(Color(white: 0.75))
                        }
                    }
                }
                .padding(.horizontal, 12)
                .frame(width: m.notchWidth, height: Self.chinHeight)
            }
        }
        .background(
            UnevenRoundedRectangle(
                topLeadingRadius: 0, bottomLeadingRadius: 12,
                bottomTrailingRadius: 12, topTrailingRadius: 0,
                style: .continuous
            )
            .fill(.black)
        )
        .contentShape(Rectangle())
        .onTapGesture { state.pinned.toggle(); state.expanded = true }
    }

    private func wingedBar(_ m: (barHeight: CGFloat, notchWidth: CGFloat, hasNotch: Bool)) -> some View {
        HStack(spacing: 0) {
            leftWing
                .frame(width: Self.wingWidth, height: m.barHeight)
            // Behind a physical notch this is dead space (camera housing);
            // without one it doubles as the live-activity label slot.
            Group {
                if !m.hasNotch && showCenterLabel, let label = centerLabel {
                    Text(label)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(centerLabelColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 6)
                } else {
                    Color.clear
                }
            }
            .frame(width: m.notchWidth, height: m.barHeight)
            rightWing
                .frame(width: Self.wingWidth, height: m.barHeight)
        }
        .background(
            UnevenRoundedRectangle(
                topLeadingRadius: 0,
                bottomLeadingRadius: 12,
                bottomTrailingRadius: 12,
                topTrailingRadius: 0,
                style: .continuous
            )
            .fill(.black)
        )
        .contentShape(Rectangle())
        .onTapGesture { state.pinned.toggle(); state.expanded = true }
    }

    /// One-line summary of what the island most wants you to know.
    private var centerLabel: String? {
        if let waiting = store.sessions.first(where: { $0.status == .waiting }) {
            return "⚠ \(waiting.label) needs input"
        }
        if let working = store.sessions.first(where: { $0.status == .working }) {
            if let step = working.currentStep {
                return "\(working.label) · \(step.index)/\(step.total) \(step.subject)"
            }
            if let activity = working.currentActivity {
                return "\(working.label) · \(activity)"
            }
            return "\(working.label) · working"
        }
        return nil
    }

    private var centerLabelColor: Color {
        store.waitingCount > 0
            ? Color(red: 1.0, green: 0.62, blue: 0.25)
            : Color(white: 0.62)
    }

    private var leftWing: some View {
        HStack(spacing: 4) {
            Spacer(minLength: 2)
            ForEach(store.sessions.prefix(3)) { session in
                PixelSpriteView(seed: session.id, status: session.status)
                    .frame(width: 14, height: 10)
            }
            if store.sessions.isEmpty {
                Text("✳")
                    .font(.system(size: 9, weight: .black))
                    .foregroundStyle(Color(white: 0.35))
            }
        }
        .padding(.trailing, 4)
    }

    private var rightWing: some View {
        HStack(spacing: 4) {
            if store.waitingCount > 0 {
                BreathingView {
                    HStack(spacing: 2) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.system(size: 8, weight: .bold))
                        Text("\(store.waitingCount)")
                            .font(.system(size: 9, weight: .heavy))
                    }
                    .foregroundStyle(Color(red: 1.0, green: 0.62, blue: 0.25))
                }
            } else if store.activeCount > 0 {
                HStack(spacing: 2) {
                    Circle()
                        .fill(Color(red: 0.45, green: 0.90, blue: 0.45))
                        .frame(width: 5, height: 5)
                    Text("\(store.activeCount)")
                        .font(.system(size: 9, weight: .heavy))
                        .foregroundStyle(Color(white: 0.75))
                }
            }
            Spacer(minLength: 2)
        }
        .padding(.leading, 4)
    }
}

/// Breathing 0.35↔1.0 opacity pulse for needs-attention chrome.
struct BreathingView<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var pulse = false

    var body: some View {
        content
            .opacity(pulse ? 1.0 : 0.35)
            .onAppear {
                withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            }
    }
}
