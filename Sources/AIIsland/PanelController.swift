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
    /// Folds the panel back after an unanswered approval has been on screen a
    /// while; cancelled whenever the pointer is on the island.
    private var attentionWork: DispatchWorkItem?
    private var hovering = false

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
        panel.isReleasedWhenClosed = false
        // The window is a fixed, screen-sized sheet of glass; the island is a
        // subview inside it. Resizing that subview is a layer change Core
        // Animation can composite, where resizing the window itself re-backs it
        // — the old cost on every event, and what made growth feel like jank.
        // PassthroughView returns nil for points outside the island so the rest
        // of the glass never swallows a click.
        let glass = PassthroughView()
        glass.autoresizingMask = [.width, .height]
        glass.addSubview(hosting)
        panel.contentView = glass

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
        // Observation has no publisher to subscribe to, and the store already
        // coalesces these, so resize from its change callback instead.
        store.addChangeObserver { [weak self] in
            DispatchQueue.main.async { self?.layout() }
        }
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

    /// Unified island silhouette: 220×38pt on every device (the size of a
    /// typical MacBook notch). Exposed-notch screens clamp width/height up to
    /// the physical cutout so the island always fully merges with it;
    /// notchless/scaled displays draw the same shape below the top edge.
    static let standardIslandWidth: CGFloat = 220
    static let standardIslandHeight: CGFloat = 38

    static func notchMetrics(_ screen: NSScreen) -> (barHeight: CGFloat, notchWidth: CGFloat, hasNotch: Bool) {
        let inset = screen.safeAreaInsets.top
        if inset > 0 {
            var notchWidth: CGFloat = standardIslandWidth
            if let left = screen.auxiliaryTopLeftArea, let right = screen.auxiliaryTopRightArea {
                notchWidth = screen.frame.width - left.width - right.width
            }
            return (inset, max(notchWidth, standardIslandWidth), true)
        }
        return (standardIslandHeight, standardIslandWidth, false)
    }

    var isVisible: Bool { panel.isVisible }

    /// Menu-bar-only mode: island hidden, status item still tracks state.
    static var islandHidden: Bool {
        get { UserDefaults.standard.bool(forKey: "hideIsland") }
        set { UserDefaults.standard.set(newValue, forKey: "hideIsland") }
    }

    func applyHiddenPreference() {
        if Self.islandHidden { hide() } else { show() }
    }

    func show() {
        guard !Self.islandHidden else { return }
        layout()
        panel.orderFrontRegardless()
        if ProcessInfo.processInfo.environment["ISLAND_HITTEST_CHECK"] == "1" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                self?.runHitTestSelfCheck()
            }
        }
    }

    func hide() { panel.orderOut(nil) }

    func toggle() {
        state.pinned.toggle()
        state.expanded = state.pinned || store.sessions.contains { $0.pending != nil }
        // Pinning is an explicit "stay open"; unpinning hands it back to the
        // bounded window rather than leaving it open indefinitely.
        attentionWork?.cancel()
        if !state.pinned, state.expanded { scheduleAttentionCollapse() }
        show()
    }

    /// How long an unanswered approval keeps the island open before it folds
    /// back to the bar. An expanded panel re-renders on every agent event and
    /// accumulates IOSurfaces while it does, so an approval nobody answers used
    /// to hold it open — and leaking — indefinitely. The bar still shows the
    /// waiting state, and hovering reopens instantly, so nothing is lost.
    private static let attentionWindow: TimeInterval = 12

    /// Waiting session appeared — bounce the bar, then open.
    func expandForAttention() {
        state.popping = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.state.popping = false
        }
        state.expanded = true
        show()
        scheduleAttentionCollapse()
    }

    /// Folds the panel back after `attentionWindow`, unless the user pinned it
    /// open or is currently pointing at it.
    private func scheduleAttentionCollapse() {
        attentionWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.state.pinned, !self.hovering else { return }
            self.state.expanded = false
        }
        attentionWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.attentionWindow, execute: work)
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
        let collapsedWidth = m.notchWidth
        let expandedWidth = max(m.notchWidth, 480)
        let width = isExpanded ? expandedWidth : collapsedWidth

        let height: CGFloat
        if isExpanded {
            hosting.layoutSubtreeIfNeeded()
            height = min(hosting.fittingSize.height, screen.frame.height * 0.75)
        } else {
            let chin: CGFloat = (m.hasNotch && store.activeCount > 0) ? NotchRootView.chinHeight : 0
            height = m.barHeight + chin
        }

        // The window is parked over the whole top strip and never moves. Only
        // the island subview inside it changes size, which Core Animation can
        // composite without re-backing the window.
        let glassHeight = (screen.frame.height * 0.75).rounded()
        let glassFrame = NSRect(x: screen.frame.minX,
                                y: screen.frame.maxY - glassHeight,
                                width: screen.frame.width,
                                height: glassHeight)
        if panel.frame != glassFrame { panel.setFrame(glassFrame, display: false) }

        // Island hangs from the top of the glass, centred on the notch.
        let target = NSRect(x: ((screen.frame.width - width) / 2).rounded(),
                            y: glassHeight - height,
                            width: width,
                            height: height)
        guard hosting.frame != target else { return }
        hosting.frame = target
    }

    // MARK: - Hover intent (called from SwiftUI)

    func hoverChanged(_ inside: Bool) {
        collapseWork?.cancel()
        hovering = inside
        if inside {
            // Reading it counts as attending to it — never fold under the
            // pointer.
            attentionWork?.cancel()
            state.expanded = true
        } else {
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let mustStay = self.state.pinned || self.store.sessions.contains { $0.pending != nil }
                if !mustStay { self.state.expanded = false }
            }
            collapseWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
            // A pending approval keeps it open past that 0.4s, so restart the
            // bounded window rather than letting it stay open forever.
            if state.expanded, store.sessions.contains(where: { $0.pending != nil }) {
                scheduleAttentionCollapse()
            }
        }
    }
}

final class KeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

/// Transparent container that only claims the clicks landing on the island.
/// The panel spans the whole top of the screen so it never has to be resized,
/// so without this every click near the top would be swallowed by empty glass.
final class PassthroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === self ? nil : hit
    }
}

extension PanelController {
    /// ISLAND_HITTEST_CHECK=1 asserts the glass really is click-through. The
    /// panel covers the top half of the screen, so a regression here would
    /// silently eat every click up there — worth a self-test rather than trust.
    func runHitTestSelfCheck() {
        guard let glass = panel.contentView else { print("hittest: no contentView"); return }
        let b = glass.bounds
        let island = hosting.frame
        let cases: [(String, NSPoint, Bool)] = [
            ("centre of island", NSPoint(x: island.midX, y: island.midY), true),
            ("far left of glass", NSPoint(x: 20, y: b.midY), false),
            ("far right of glass", NSPoint(x: b.maxX - 20, y: b.midY), false),
            ("bottom of glass", NSPoint(x: b.midX, y: 20), false),
            ("beside island, same row", NSPoint(x: 40, y: island.midY), false),
        ]
        var failures = 0
        for (name, p, shouldHit) in cases {
            let hit = glass.hitTest(glass.convert(p, to: glass.superview)) != nil
            let ok = hit == shouldHit
            if !ok { failures += 1 }
            Log.info("hittest: \(ok ? "PASS" : "FAIL") \(name) — hit=\(hit) expected=\(shouldHit)")
        }
        Log.info("hittest: \(failures == 0 ? "ALL PASS — glass is click-through" : "\(failures) FAILED")")
    }
}

// MARK: - Unified island silhouette

/// One continuous surface hanging from the top edge: a full-width flush top
/// (so the strip beside the physical notch is black too and the whole thing
/// reads as attached), squared where it meets the screen edge, rounded at the
/// bottom. The notch merges invisibly because everything around it is black.
struct IslandSurface: Shape {
    var topRadius: CGFloat = 0
    var bottomRadius: CGFloat

    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        let tr = min(topRadius, w / 2), br = min(bottomRadius, w / 2)
        var p = Path()
        p.move(to: CGPoint(x: tr, y: 0))                                    // top edge, left of the corner
        p.addLine(to: CGPoint(x: w - tr, y: 0))                            // full-width top edge
        p.addQuadCurve(to: CGPoint(x: w, y: tr), control: CGPoint(x: w, y: 0))   // top-right corner
        p.addLine(to: CGPoint(x: w, y: h - br))                            // right edge down
        p.addQuadCurve(to: CGPoint(x: w - br, y: h), control: CGPoint(x: w, y: h))
        p.addLine(to: CGPoint(x: br, y: h))                                 // bottom edge
        p.addQuadCurve(to: CGPoint(x: 0, y: h - br), control: CGPoint(x: 0, y: h))
        p.addLine(to: CGPoint(x: 0, y: tr))                                 // left edge up
        p.addQuadCurve(to: CGPoint(x: tr, y: 0), control: CGPoint(x: 0, y: 0))   // top-left corner
        p.closeSubpath()
        return p
    }
}

// MARK: - Root view: bar + optional expanded list

struct NotchRootView: View {
    var store: EventStore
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

    /// Vertical span of the shoulder flare between notch and body.
    static let shoulder: CGFloat = 18

    var body: some View {
        let m = metrics
        Group {
            if state.expanded {
                expandedIsland(m)
                    // Unfurl from the notch: the shape scales up from its top
                    // center as one piece, rather than a card appearing below.
                    .transition(.asymmetric(
                        insertion: .scale(scale: 0.82, anchor: .top).combined(with: .opacity),
                        removal: .opacity
                    ))
            } else {
                notchBar(m)
                    .scaleEffect(barScale, anchor: .top)
                    .animation(Self.popSpring, value: state.popping)
                    .animation(Self.openSpring, value: hovering)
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

    /// The one continuous surface: notch-width flush top flaring into the
    /// session-list body, a single black shape with the panel content inside.
    private func expandedIsland(_ m: (barHeight: CGFloat, notchWidth: CGFloat, hasNotch: Bool)) -> some View {
        ZStack(alignment: .top) {
            IslandSurface(topRadius: 14, bottomRadius: 18)
                .fill(.black)
                .overlay(
                    IslandSurface(topRadius: 14, bottomRadius: 18).stroke(.white.opacity(0.06), lineWidth: 1)
                )
            VStack(spacing: 0) {
                // Clear the notch strip so content sits below it. The header's
                // sides stay clear of the centered notch, so this can sit a
                // little tighter than the full inset.
                Color.clear.frame(height: max(m.barHeight - 8, 22))
                IslandPanelView(store: store, usageMonitor: usageMonitor, embedded: true)
            }
        }
        .frame(width: max(m.notchWidth, 480))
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
                        PixelSpriteView(agent: session.agent, status: session.status, seed: session.id)
                            .frame(width: 13, height: 12)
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

    /// Notchless/scaled displays: the same 220×38 island silhouette, but the
    /// interior is visible screen — content lives inside it.
    private func wingedBar(_ m: (barHeight: CGFloat, notchWidth: CGFloat, hasNotch: Bool)) -> some View {
        HStack(spacing: 6) {
            ForEach(store.sessions.prefix(3)) { session in
                PixelSpriteView(agent: session.agent, status: session.status, seed: session.id)
                    .frame(width: 15, height: 14)
            }
            if store.sessions.isEmpty {
                Text("✳")
                    .font(.system(size: 10, weight: .black))
                    .foregroundStyle(Color(white: 0.35))
            }
            Spacer(minLength: 4)
            if showCenterLabel, let label = centerLabel {
                Text(label)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(centerLabelColor)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
            }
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
        }
        .padding(.horizontal, 12)
        .frame(width: m.notchWidth, height: m.barHeight)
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
