import AppKit
import Combine
import SwiftUI

enum QuickSwitchMotion {
    // Critically-damped, tight native Control Center curves: instant response on frame 0
    // with zero delayed rubbery overshoot or two-stage Liquid Glass bounce.
    static let panelTransition: Animation = .spring(response: 0.22, dampingFraction: 0.96)
    static let drawer: Animation = .spring(response: 0.22, dampingFraction: 0.95)
    static let switchSpring: Animation = .spring(response: 0.22, dampingFraction: 0.84)
    static let press: Animation = .spring(response: 0.14, dampingFraction: 0.82)
    static let hover: Animation = .easeOut(duration: 0.09)
    static var windowCurve: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.20, 0.90, 0.25, 1.0)
    }
}

/// Pins QuickSwitchPanel to the exact top edge of NSHostingView whenever the transparent window
/// canvas is taller than the content (eliminating competing NSWindow.animator().setFrame animations),
/// while still reporting exact natural content height for sizeThatFits(in: .greatestFiniteMagnitude).
struct TopAlignedLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let child = subviews.first else { return .zero }
        let childSize = child.sizeThatFits(proposal)
        if let proposedH = proposal.height, proposedH.isFinite, proposedH < 10000 {
            return CGSize(width: childSize.width, height: max(childSize.height, proposedH))
        }
        return childSize
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let child = subviews.first else { return }
        let childSize = child.sizeThatFits(ProposedViewSize(width: bounds.width, height: bounds.height))
        child.place(
            at: CGPoint(x: bounds.midX, y: bounds.minY),
            anchor: .top,
            proposal: ProposedViewSize(width: bounds.width, height: min(childSize.height, bounds.height))
        )
    }
}

@main
struct QuickSwitchApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
    }
}

// MARK: - Window-Level Droplet Switch Hit Registry

private struct DisplayRowBounds: PreferenceKey {
    static let defaultValue: [PanelItem: CGRect] = [:]
    static func reduce(value: inout [PanelItem: CGRect], nextValue: () -> [PanelItem: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

@MainActor
final class SwitchHitRegistry: ObservableObject {
    static let coordinateSpaceName = "QuickSwitchPanelSpace"

    struct Entry {
        let id: String
        let token: ObjectIdentifier
        var frameInPanel: CGRect
        var isOn: () -> Bool
        var isEnabled: () -> Bool
        var onPressBegan: (Bool) -> Void
        var onDragChanged: (CGFloat?) -> Void
        var onCommit: (Bool) -> Void
        var onCancel: () -> Void
    }

    private(set) var entries: [String: Entry] = [:]
    private(set) var activeScopePrefix: String = "main."
    var activeScopeProvider: (() -> String)?
    var hiddenMainSwitchIDsProvider: (() -> Set<String>)?
    weak var displayModel: QuickSwitchModel?
    var displayRows: [PanelItem: CGRect] = [:]
    func displayItem(at point: CGPoint) -> PanelItem? {
        guard let model = displayModel, model.showingSettings, model.selectedSettingsTab == .display,
              visibleBounds?.contains(point) != false else { return nil }
        return displayRows.first { $0.value.contains(point) }?.key
    }

    var visibleBounds: CGRect?
    var onEntryRemovedOrDisabled: ((String) -> Void)?

    static func scopePrefix(showingSettings: Bool, selectedTab: SettingsTab) -> String {
        if !showingSettings {
            return "main."
        }
        return selectedTab == .general ? "settings." : "none."
    }

    static func hiddenMainSwitchIDs(from hiddenItems: Set<PanelItem>) -> Set<String> {
        Set(hiddenItems.compactMap { item in
            switch item {
            case .desktopIcons: return "main.desktopIcons"
            case .desktopWidgets: return "main.desktopWidgets"
            case .dock: return "main.dock"
            case .darkMode: return "main.darkMode"
            case .keepAwake: return "main.keepAwake"
            case .lidSleep: return "main.lidSleep"
            case .soundControl: return nil
            }
        })
    }

    var effectiveScopePrefix: String {
        activeScopeProvider?() ?? activeScopePrefix
    }

    func isIDActive(_ id: String) -> Bool {
        let scope = effectiveScopePrefix
        guard id.hasPrefix(scope) else { return false }
        if scope == "main.", let hidden = hiddenMainSwitchIDsProvider?(), hidden.contains(id) {
            return false
        }
        return true
    }

    var activeEntries: [String: Entry] {
        entries.filter { isIDActive($0.key) }
    }

    func cancelInactiveInteractions() {
        for id in entries.keys where !isIDActive(id) {
            onEntryRemovedOrDisabled?(id)
        }
    }

    func upsert(_ entry: Entry) {
        let wasEnabled = entries[entry.id]?.isEnabled() ?? true
        entries[entry.id] = entry
        if wasEnabled && !entry.isEnabled() {
            onEntryRemovedOrDisabled?(entry.id)
        }
    }

    func remove(id: String, token: ObjectIdentifier) {
        guard entries[id]?.token == token else { return }
        if entries.removeValue(forKey: id) != nil {
            onEntryRemovedOrDisabled?(id)
        }
    }

    func hitTest(panelPoint: CGPoint, visibleBounds overrideBounds: CGRect? = nil, padding: CGFloat = 3) -> Entry? {
        let clipBounds = overrideBounds ?? visibleBounds
        if let clipBounds, !clipBounds.contains(panelPoint) {
            return nil
        }
        for entry in entries.values {
            guard isIDActive(entry.id) else { continue }
            guard entry.frameInPanel.width > 0, entry.frameInPanel.height > 0 else { continue }
            if let clipBounds {
                // Reject switches scrolled out of the visible viewport (or barely peeking by < 6pt).
                let visibleFrame = entry.frameInPanel.intersection(clipBounds)
                guard !visibleFrame.isNull, visibleFrame.width >= 6, visibleFrame.height >= 6 else {
                    continue
                }
                let hitRect = visibleFrame.insetBy(dx: -padding, dy: -padding).intersection(clipBounds)
                if !hitRect.isNull && hitRect.contains(panelPoint) {
                    return entry
                }
            } else if entry.frameInPanel.insetBy(dx: -padding, dy: -padding).contains(panelPoint) {
                return entry
            }
        }
        return nil
    }
}

// MARK: - AppDelegate & Borderless Floating Glass Panel

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let model = QuickSwitchModel(lidDisplaySystem: .live)
    private let switchRegistry = SwitchHitRegistry()
    private var statusItem: NSStatusItem?
    private var panel: FloatingGlassPanel?
    private var hostingController: NSHostingController<AnyView>?
    private var globalClickMonitor: Any?
    private var localKeyMonitor: Any?
    private var refreshTask: Task<Void, Never>?
    private var lastResignCloseTime: TimeInterval = 0
    private var isOpeningPanel = false
    private var isClosingPanel = false
    private var openGeneration = 0
    private var cancellables = Set<AnyCancellable>()

    private static var smoothEaseOut: CAMediaTimingFunction {
        CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        setupStatusItem()
        setupPanel()
        observeMenuBarState()
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopRefreshLoop()
        removeEventMonitors()
        model.shutdown()
    }

    private func setupStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        if let button = item.button {
            button.image = MenuBarArtwork.icon(sleepDisabled: model.sleepDisabled == true, keepAwake: model.keepAwakeEnabled)
            button.imagePosition = .imageOnly
            button.setAccessibilityLabel("YuBox")
            button.sendAction(on: [.leftMouseDown])
            button.action = #selector(togglePanel(_:))
            button.target = self
        }
        statusItem = item
    }

    private func observeMenuBarState() {
        Publishers.CombineLatest(model.$sleepDisabled.removeDuplicates(), model.$keepAwakeEnabled.removeDuplicates())
            .sink { [weak self] sleepDisabled, keepAwake in
                guard let self, let button = self.statusItem?.button else { return }
                button.image = MenuBarArtwork.icon(sleepDisabled: sleepDisabled == true, keepAwake: keepAwake)
                button.toolTip = sleepDisabled == true
                    ? "YuBox（系统睡眠已禁用）"
                    : (keepAwake ? "YuBox（保持亮屏中）" : "YuBox")
            }
            .store(in: &cancellables)

        Publishers.CombineLatest3(
            model.$showingSettings.removeDuplicates(),
            model.$selectedSettingsTab.removeDuplicates(),
            model.$hiddenItems.removeDuplicates()
        )
        .dropFirst()
        .sink { [weak self] _, _, _ in
            self?.switchRegistry.cancelInactiveInteractions()
        }
        .store(in: &cancellables)
    }

    static func makePanelHost(
        model: QuickSwitchModel,
        switchRegistry: SwitchHitRegistry
    ) -> (controller: NSHostingController<AnyView>, container: NSView) {
        switchRegistry.displayModel = model
        switchRegistry.activeScopeProvider = { [weak model] in
            guard let model else { return "none." }
            return SwitchHitRegistry.scopePrefix(
                showingSettings: model.showingSettings,
                selectedTab: model.selectedSettingsTab
            )
        }
        switchRegistry.hiddenMainSwitchIDsProvider = { [weak model] in
            guard let model else { return [] }
            return SwitchHitRegistry.hiddenMainSwitchIDs(from: model.hiddenItems)
        }
        let rootView = AnyView(
            TopAlignedLayout {
                QuickSwitchPanel()
            }
            .environmentObject(model)
            .environmentObject(switchRegistry)
        )
        let controller = NSHostingController(rootView: rootView)
        // Disable SwiftUI's automatic NSWindow resizing and wrap the hosting view inside an
        // ordinary container NSView so NSHostingView.windowDidLayout() never invokes
        // updateAnimatedWindowSize(_:) and causes an NSDisplayCycle constraint-update crash.
        controller.sizingOptions = []
        let hostingView = controller.view
        if let nhv = hostingView as? NSHostingView<AnyView> {
            nhv.sizingOptions = []
        }
        hostingView.wantsLayer = true
        hostingView.layer?.backgroundColor = NSColor.clear.cgColor
        hostingView.translatesAutoresizingMaskIntoConstraints = true
        hostingView.autoresizingMask = [.width, .height]

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 332, height: 320))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor
        container.autoresizesSubviews = true
        hostingView.frame = container.bounds
        container.addSubview(hostingView)
        return (controller, container)
    }

    private func setupPanel() {
        let host = Self.makePanelHost(model: model, switchRegistry: switchRegistry)

        let panel = FloatingGlassPanel(
            contentRect: NSRect(x: 0, y: 0, width: 332, height: 320),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.switchRegistry = switchRegistry
        panel.delegate = self
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.isMovable = false
        panel.hidesOnDeactivate = false
        panel.contentView = host.container
        panel.contentHeightProvider = { [weak self] in
            guard let self, let hostingController = self.hostingController, let panel = self.panel else {
                return 0
            }
            let fitting = hostingController.sizeThatFits(
                in: CGSize(width: 332, height: CGFloat.greatestFiniteMagnitude)
            )
            return min(max(fitting.height, 120), panel.frame.height)
        }
        panel.onOutsideContentClick = { [weak self] in
            guard let self,
                  !self.isOpeningPanel,
                  !self.isClosingPanel,
                  !self.model.changingSleep,
                  !self.model.isRequestingAppearancePermission,
                  self.panel?.isVisible == true else { return }
            self.lastResignCloseTime = CACurrentMediaTime()
            self.closePanel()
        }

        self.hostingController = host.controller
        self.panel = panel
    }

    func windowDidResignKey(_ notification: Notification) {
        panel?.cancelActiveSwitchInteraction()
        guard !isOpeningPanel, !isClosingPanel, !model.changingSleep, !model.isRequestingAppearancePermission else { return }
        if panel?.isVisible == true {
            lastResignCloseTime = CACurrentMediaTime()
            closePanel()
        }
    }

    @objc private func togglePanel(_ sender: Any?) {
        guard let panel else { return }
        if panel.isVisible && !isClosingPanel {
            closePanel()
            return
        }
        // Prevent immediate re-open when clicking the status bar icon caused windowDidResignKey.
        if !isClosingPanel && CACurrentMediaTime() - lastResignCloseTime < 0.22 {
            return
        }
        openPanel()
    }

    private func openPanel() {
        guard let panel else { return }
        openGeneration += 1
        let generation = openGeneration
        isClosingPanel = false
        isOpeningPanel = true
        model.onPanelOpen()
        switchRegistry.cancelInactiveInteractions()

        // Position once at the full transparent canvas height (maxPanelHeight) anchored under the
        // menu bar icon. Never calling panel.setFrame while open guarantees:
        // 1) Zero mid-click window coordinate jumps that drop button/switch clicks
        // 2) Zero ViewThatFits fixedSize <-> ScrollView flapping (zero delayed Q-bounce)
        // 3) Clicks in the invisible area below visible content dismiss cleanly via onOutsideContentClick.
        panel.alphaValue = 0
        positionPanelForOpen()
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)

        DispatchQueue.main.async { [weak self] in
            guard let self, self.openGeneration == generation, let panel = self.panel, panel.isVisible else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.15
                ctx.timingFunction = Self.smoothEaseOut
                panel.animator().alphaValue = 1
            }
            self.isOpeningPanel = false
        }

        installEventMonitors()
        startRefreshLoop()
    }

    private func closePanel() {
        guard let panel else { return }
        openGeneration += 1
        let generation = openGeneration
        isOpeningPanel = false
        isClosingPanel = true
        panel.cancelActiveSwitchInteraction()
        stopRefreshLoop()
        removeEventMonitors()
        model.onPanelClose()

        guard panel.isVisible else {
            isClosingPanel = false
            panel.alphaValue = 1
            return
        }

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.09
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().alphaValue = 0
        } completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.openGeneration == generation else { return }
                self.isClosingPanel = false
                self.panel?.orderOut(nil)
                self.panel?.alphaValue = 1
            }
        }
    }

    private func startRefreshLoop() {
        stopRefreshLoop()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { break }
                self?.model.refreshAsync()
            }
        }
    }

    private func stopRefreshLoop() {
        refreshTask?.cancel()
        refreshTask = nil
    }

    /// Positions the borderless transparent canvas once when opening, pinned directly beneath
    /// the menu bar status icon with full available vertical room up to maxPanelHeight.
    private func positionPanelForOpen() {
        guard let panel, let button = statusItem?.button, let buttonWindow = button.window else { return }
        let width: CGFloat = 332
        let buttonFrameInWindow = button.convert(button.bounds, to: nil)
        let buttonFrameOnScreen = buttonWindow.convertToScreen(buttonFrameInWindow)
        let screen = buttonWindow.screen ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let margin: CGFloat = 10
        let maxPanelHeight = round(max(360, visibleFrame.height - margin * 2 - 20))
        let anchorTopY = round(buttonFrameOnScreen.minY - 6)
        let y = round(max(visibleFrame.minY + margin, anchorTopY - maxPanelHeight))
        let height = round(max(360, anchorTopY - y))

        var x = buttonFrameOnScreen.midX - width / 2
        if x + width > visibleFrame.maxX - margin {
            x = visibleFrame.maxX - width - margin
        }
        if x < visibleFrame.minX + margin {
            x = visibleFrame.minX + margin
        }
        let targetFrame = NSRect(x: round(x), y: y, width: width, height: height)
        if panel.frame != targetFrame {
            panel.setFrame(targetFrame, display: true)
        }
    }

    private func installEventMonitors() {
        removeEventMonitors()
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.isOpeningPanel, !self.isClosingPanel, !self.model.changingSleep, !self.model.isRequestingAppearancePermission, self.panel?.isVisible == true else { return }
                self.lastResignCloseTime = CACurrentMediaTime()
                self.closePanel()
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            if event.keyCode == 53 { // Escape
                if self?.model.changingSleep == false && self?.model.isRequestingAppearancePermission == false {
                    self?.closePanel()
                }
                return nil
            }
            if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "q" {
                if self?.model.changingSleep == false && self?.model.isRequestingAppearancePermission == false {
                    NSApplication.shared.terminate(nil)
                }
                return nil
            }
            return event
        }
    }

    private func removeEventMonitors() {
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
            self.globalClickMonitor = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
    }
}

final class FloatingGlassPanel: NSPanel {
    private struct ActiveSwitchInteraction {
        let id: String
        var gesture: DropletSwitchGesture
        let downScreenPoint: CGPoint
    }

    weak var switchRegistry: SwitchHitRegistry? {
        didSet {
            switchRegistry?.onEntryRemovedOrDisabled = { [weak self] id in
                guard let self, self.activeSwitch?.id == id else { return }
                self.cancelActiveSwitchInteraction()
            }
        }
    }

    var contentHeightProvider: (() -> CGFloat)?
    var onOutsideContentClick: (() -> Void)?
    private var activeSwitch: ActiveSwitchInteraction?
    private var pressedDisplayRow: (item: PanelItem, visible: Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    private func panelPoint(from event: NSEvent) -> CGPoint {
        if let contentView {
            let pt = contentView.convert(event.locationInWindow, from: nil)
            if contentView.isFlipped {
                return pt
            }
            return CGPoint(x: pt.x, y: contentView.bounds.height - pt.y)
        }
        return CGPoint(x: event.locationInWindow.x, y: frame.height - event.locationInWindow.y)
    }

    func cancelActiveSwitchInteraction() {
        pressedDisplayRow = nil
        guard let active = activeSwitch else { return }
        activeSwitch = nil
        switchRegistry?.entries[active.id]?.onCancel()
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            if activeSwitch != nil || pressedDisplayRow != nil {
                cancelActiveSwitchInteraction()
            }
            let pt = panelPoint(from: event)
            if let contentHeight = contentHeightProvider?(), pt.y > contentHeight + 6 {
                onOutsideContentClick?()
                return
            }
            let viewport = contentView.map { CGRect(origin: .zero, size: $0.bounds.size) }
                ?? CGRect(origin: .zero, size: frame.size)
            switchRegistry?.visibleBounds = viewport
            // Glass containers can intercept clicks before they reach the checkbox.
            // Use the current visible row bounds and consume the pair exactly once.
            if let item = switchRegistry?.displayItem(at: pt), let model = switchRegistry?.displayModel {
                if !isKeyWindow { makeKey() }
                pressedDisplayRow = (item, model.isVisible(item))
                return
            }
            if let entry = switchRegistry?.hitTest(panelPoint: pt, visibleBounds: viewport) {
                guard entry.isEnabled() else {
                    return
                }
                if !isKeyWindow {
                    makeKey()
                }
                let startIsOn = entry.isOn()
                let downScreen = convertPoint(toScreen: event.locationInWindow)
                activeSwitch = ActiveSwitchInteraction(
                    id: entry.id,
                    gesture: DropletSwitchGesture(initialIsOn: startIsOn, downTimestamp: event.timestamp),
                    downScreenPoint: downScreen
                )
                entry.onPressBegan(startIsOn)
                return
            }

        case .leftMouseDragged:
            if pressedDisplayRow != nil { return }
            if var active = activeSwitch {
                guard let entry = switchRegistry?.entries[active.id], entry.isEnabled() else {
                    cancelActiveSwitchInteraction()
                    return
                }
                let currentScreen = convertPoint(toScreen: event.locationInWindow)
                let dx = currentScreen.x - active.downScreenPoint.x
                let dy = currentScreen.y - active.downScreenPoint.y
                let dragX = active.gesture.update(dx: dx, dy: dy)
                activeSwitch = active
                entry.onDragChanged(dragX)
                return
            }

        case .leftMouseUp:
            if let press = pressedDisplayRow {
                pressedDisplayRow = nil
                guard isVisible, let model = switchRegistry?.displayModel,
                      switchRegistry?.displayItem(at: panelPoint(from: event)) == press.item,
                      model.isVisible(press.item) == press.visible else { return }
                model.setItemVisible(!press.visible, for: press.item)
                return
            }
            if let active = activeSwitch {
                activeSwitch = nil
                guard let entry = switchRegistry?.entries[active.id], entry.isEnabled(), isVisible else {
                    switchRegistry?.entries[active.id]?.onCancel()
                    return
                }
                // Avoid overwriting newer external state if value changed while held down.
                guard entry.isOn() == active.gesture.initialIsOn else {
                    entry.onCancel()
                    return
                }
                let currentScreen = convertPoint(toScreen: event.locationInWindow)
                let dx = currentScreen.x - active.downScreenPoint.x
                let dy = currentScreen.y - active.downScreenPoint.y
                let pt = panelPoint(from: event)
                let localPoint = CGPoint(
                    x: pt.x - entry.frameInPanel.minX,
                    y: pt.y - entry.frameInPanel.minY
                )
                let localBounds = CGRect(origin: .zero, size: entry.frameInPanel.size)
                let targetOn = active.gesture.resolveTarget(
                    dx: dx,
                    dy: dy,
                    upTimestamp: event.timestamp,
                    upLocationInBounds: localPoint,
                    bounds: localBounds
                )
                entry.onCommit(targetOn)
                return
            }

        case .rightMouseDown:
            cancelActiveSwitchInteraction()
            let pt = panelPoint(from: event)
            if let contentHeight = contentHeightProvider?(), pt.y > contentHeight + 6 {
                onOutsideContentClick?()
                return
            }

        case .scrollWheel:
            cancelActiveSwitchInteraction()

        default:
            break
        }

        super.sendEvent(event)
    }
}

enum MenuBarArtwork {
    static func icon(sleepDisabled: Bool, keepAwake: Bool) -> NSImage {
        if sleepDisabled {
            let symbol = NSImage(systemSymbolName: "cup.and.saucer.fill", accessibilityDescription: "YuBox（系统睡眠已禁用）")
            symbol?.isTemplate = true
            return symbol ?? normalArtwork
        }
        return keepAwake ? badgedArtwork : normalArtwork
    }

    static let normalArtwork: NSImage = loadMenuBarTemplate() ?? makeFallbackArtwork(badged: false)
    static let badgedArtwork: NSImage = makeBadgedMenuArtwork()
    static let homeArtwork: NSImage = loadHomeArtwork() ?? normalArtwork

    private static func loadMenuBarTemplate() -> NSImage? {
        guard let raw = Bundle.main.image(forResource: "YuBoxMenuTemplate"),
              let copy = raw.copy() as? NSImage else {
            return nil
        }
        copy.size = NSSize(width: 18, height: 18)
        copy.isTemplate = true
        return copy
    }

    private static func loadHomeArtwork() -> NSImage? {
        guard let raw = Bundle.main.image(forResource: "YuBoxHome"),
              let copy = raw.copy() as? NSImage else {
            return nil
        }
        copy.size = NSSize(width: 28, height: 28)
        copy.isTemplate = false
        return copy
    }

    private static func makeBadgedMenuArtwork() -> NSImage {
        guard let base = loadMenuBarTemplate() else {
            return makeFallbackArtwork(badged: true)
        }
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            base.draw(in: rect)
            NSColor.black.setFill()
            NSBezierPath(ovalIn: NSRect(x: 13.5, y: 13.5, width: 4.0, height: 4.0)).fill()
            return true
        }
        image.size = NSSize(width: 18, height: 18)
        image.isTemplate = true
        return image
    }

    private static func makeFallbackArtwork(badged: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 36, height: 36), flipped: false) { _ in
            NSColor.black.setStroke()
            NSColor.black.setFill()

            let upperTrack = NSBezierPath(roundedRect: NSRect(x: 3, y: 21, width: 30, height: 10), xRadius: 5, yRadius: 5)
            upperTrack.lineWidth = 2.5
            upperTrack.stroke()
            NSBezierPath(ovalIn: NSRect(x: 23, y: 22, width: 8, height: 8)).fill()

            let lowerTrack = NSBezierPath(roundedRect: NSRect(x: 3, y: 5, width: 30, height: 10), xRadius: 5, yRadius: 5)
            lowerTrack.lineWidth = 2.5
            lowerTrack.stroke()
            NSBezierPath(ovalIn: NSRect(x: 5, y: 6, width: 8, height: 8)).fill()

            if badged {
                NSBezierPath(ovalIn: NSRect(x: 27, y: 27, width: 8, height: 8)).fill()
            }
            return true
        }
        image.size = NSSize(width: 18, height: 18)
        image.isTemplate = true
        return image
    }
}

// MARK: - Apple HIG + Controllable Clear Liquid Glass Modular Panel

@MainActor
private final class PanelContentMetrics: ObservableObject {
    @Published var contentHeight: CGFloat = 0
}

struct QuickSwitchPanel: View {
    @EnvironmentObject private var model: QuickSwitchModel
    @EnvironmentObject private var switchRegistry: SwitchHitRegistry
    @StateObject private var contentMetrics = PanelContentMetrics()

    private var versionDisplayText: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "7"
        return "v\(short) · 构建 \(build)"
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            panelContent
                .background(
                    GeometryReader { proxy in
                        let measuredHeight = ceil(proxy.size.height)
                        Color.clear
                            .onAppear {
                                if measuredHeight > 0, abs(contentMetrics.contentHeight - measuredHeight) > 0.5 {
                                    contentMetrics.contentHeight = measuredHeight
                                }
                            }
                            .onChange(of: measuredHeight) { _, newHeight in
                                if newHeight > 0, abs(contentMetrics.contentHeight - newHeight) > 0.5 {
                                    contentMetrics.contentHeight = newHeight
                                }
                            }
                    }
                )
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: 332)
        .frame(maxHeight: contentMetrics.contentHeight > 0 ? contentMetrics.contentHeight : nil)
        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .background(
            GeometryReader { proxy in
                let bounds = CGRect(origin: .zero, size: proxy.size)
                Color.clear
                    .onAppear { switchRegistry.visibleBounds = bounds }
                    .onChange(of: bounds) { _, newBounds in
                        switchRegistry.visibleBounds = newBounds
                    }
            }
        )
        .coordinateSpace(name: SwitchHitRegistry.coordinateSpaceName)
        .onPreferenceChange(DisplayRowBounds.self) { rows in
            switchRegistry.displayRows = rows
        }
        .onAppear {
            if switchRegistry.activeScopeProvider == nil {
                let modelRef = model
                switchRegistry.activeScopeProvider = { [weak modelRef] in
                    guard let modelRef else { return "none." }
                    return SwitchHitRegistry.scopePrefix(
                        showingSettings: modelRef.showingSettings,
                        selectedTab: modelRef.selectedSettingsTab
                    )
                }
                switchRegistry.hiddenMainSwitchIDsProvider = { [weak modelRef] in
                    guard let modelRef else { return [] }
                    return SwitchHitRegistry.hiddenMainSwitchIDs(from: modelRef.hiddenItems)
                }
            }
            switchRegistry.cancelInactiveInteractions()
        }
        .onChange(of: model.showingSettings) { _, _ in
            switchRegistry.cancelInactiveInteractions()
        }
        .onChange(of: model.selectedSettingsTab) { _, _ in
            switchRegistry.cancelInactiveInteractions()
        }
        .onChange(of: model.hiddenItems) { _, _ in
            switchRegistry.cancelInactiveInteractions()
        }
    }

    private var panelContent: some View {
        glassStage {
            VStack(spacing: 10) {
                headerRow
                if model.showingSettings {
                    settingsCards
                        .transition(.opacity)
                } else {
                    mainCards
                        .transition(.opacity)
                }
                footerCard
            }
            .padding(10)
            .frame(width: 332)
        }
    }

    @ViewBuilder
    private func glassStage<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: 10) {
                content()
            }
        } else {
            content()
        }
        #else
        content()
        #endif
    }

    // MARK: Header Floating Row

    private var headerRow: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Image(nsImage: MenuBarArtwork.homeArtwork)
                    .renderingMode(.original)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 28, height: 28)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 1) {
                    Text(model.showingSettings ? "设置" : "YuBox")
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(model.showingSettings ? "偏好、外观与显示" : headerSubtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity)
            .modifier(ClearLiquidGlassCardModifier(cornerRadius: 22, tintOpacity: model.glassTintOpacity))

            HeaderCircleButton(
                systemName: model.showingSettings ? "chevron.backward" : "gearshape.fill",
                helpText: model.showingSettings ? "返回主面板" : "打开设置",
                tintOpacity: model.glassTintOpacity
            ) {
                let nextShowingSettings = !model.showingSettings
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    if model.showingSettings {
                        model.cancelAppearanceScheduleDraft()
                    }
                    model.showingSettings = nextShowingSettings
                }
                switchRegistry.cancelInactiveInteractions()
            }
            .frame(width: 46, height: 46)
            .fixedSize()
        }
    }

    private var headerSubtitle: String {
        if model.sleepDisabled == true { return "系统睡眠已禁用" }
        if model.keepAwakeEnabled { return "保持亮屏中" }
        if model.inputSwitchPending { return "正在切换麦克风…" }
        if model.inputMutePending { return "正在确认麦克风状态…" }
        if model.inputMuted { return model.inputMuteUsesSoftwareGain ? "麦克风增益 0%" : "麦克风已静音" }
        return "桌面、电源与声音"
    }

    // MARK: Main Modular Control Center Cards

    @ViewBuilder
    private var mainCards: some View {
        if model.hasVisibleDesktopSection {
            VStack(alignment: .leading, spacing: 10) {
                SectionEyebrow("桌面与 Dock")

                VStack(spacing: 12) {
                    if model.isVisible(.desktopIcons) {
                        ControlFeatureRow(
                            switchID: "main.desktopIcons",
                            symbol: "eye.slash.fill",
                            tint: .blue,
                            title: "隐藏桌面文件图标",
                            detail: "文件保留在原位置",
                            isOn: model.binding(for: .desktopIcons),
                            isPending: false
                        )
                    }
                    if model.isVisible(.desktopWidgets) {
                        ControlFeatureRow(
                            switchID: "main.desktopWidgets",
                            symbol: "square.grid.2x2.fill",
                            tint: .indigo,
                            title: "隐藏桌面小组件",
                            detail: "小组件不会被删除",
                            isOn: model.binding(for: .desktopWidgets),
                            isPending: false
                        )
                    }
                    if model.isVisible(.dock) {
                        ControlFeatureRow(
                            switchID: "main.dock",
                            symbol: "dock.rectangle",
                            tint: .blue,
                            title: "Dock 自动隐藏",
                            detail: "移到屏幕边缘可唤出",
                            isOn: model.binding(for: .dock),
                            isPending: false
                        )
                    }
                    if model.isVisible(.darkMode) {
                        ControlFeatureRow(
                            switchID: "main.darkMode",
                            symbol: model.darkModeIconSymbol,
                            tint: .indigo,
                            title: "深色模式",
                            detail: model.darkModeSubtitle,
                            accessibilityDetail: model.darkModeAccessibilityDetail,
                            isOn: model.darkModeBinding,
                            isPending: model.isDarkModeControlDisabled
                        )

                        if model.pendingAutomaticSwitchTarget != nil {
                            VStack(alignment: .leading, spacing: 6) {
                                Text("切换可能关闭 macOS 的自动外观")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.primary)
                                HStack(spacing: 8) {
                                    Button("取消") {
                                        withAnimation(QuickSwitchMotion.drawer) {
                                            model.cancelManualAppearanceSwitchFromAutomatic()
                                        }
                                    }
                                    .buttonStyle(.link)
                                    .font(.caption)

                                    Button("打开系统外观设置") {
                                        withAnimation(QuickSwitchMotion.drawer) {
                                            model.cancelManualAppearanceSwitchFromAutomatic()
                                        }
                                        model.openAppearanceSettings()
                                    }
                                    .buttonStyle(.link)
                                    .font(.caption)

                                    Spacer(minLength: 4)

                                    Button("仍要切换") {
                                        withAnimation(QuickSwitchMotion.drawer) {
                                            model.confirmManualAppearanceSwitchFromAutomatic()
                                        }
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.mini)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .fill(Color.primary.opacity(0.06))
                            )
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }

                        MainAppearanceScheduleSection()
                    }
                }
            }
            .padding(14)
            .modifier(ClearLiquidGlassCardModifier(cornerRadius: 20, tintOpacity: model.glassTintOpacity))
            .animation(QuickSwitchMotion.drawer, value: model.isMainScheduleDrawerVisible)
            .animation(QuickSwitchMotion.drawer, value: model.pendingAutomaticSwitchTarget)
            .animation(QuickSwitchMotion.drawer, value: model.appearanceManualOverride != nil)
            .animation(QuickSwitchMotion.drawer, value: model.appearanceScheduleRecentlyDisabled)
        }

        if model.hasVisiblePowerSection {
            VStack(alignment: .leading, spacing: 10) {
                SectionEyebrow("电源与休眠")

                VStack(spacing: 12) {
                    if model.isVisible(.keepAwake) {
                        ControlFeatureRow(
                            switchID: "main.keepAwake",
                            symbol: "sun.max.fill",
                            tint: .orange,
                            title: "保持亮屏唤醒",
                            detail: model.keepAwakeDetail,
                            isOn: model.keepAwakeBinding,
                            isPending: false
                        )

                        if model.keepAwakeEnabled {
                            Picker("保持亮屏时长", selection: Binding(
                                get: { model.keepAwakeDuration },
                                set: { model.selectKeepAwakeDuration($0) }
                            )) {
                                ForEach(KeepAwakeDuration.allCases) { duration in
                                    Text(duration.rawValue).tag(duration)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .controlSize(.small)
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }
                    }

                    if model.isVisible(.lidSleep) {
                        ControlFeatureRow(
                            switchID: "main.lidSleep",
                            symbol: "cup.and.saucer.fill",
                            tint: .orange,
                            title: "合盖不休眠",
                            detail: model.sleepDetail,
                            isOn: model.sleepBinding,
                            isPending: model.changingSleep || model.sleepDisabled == nil
                        )

                        if model.sleepDisabled == true {
                            LidAutoDisplaySleepRow(
                                isOn: model.lidAutoDisplaySleepBinding,
                                disabled: model.changingSleep
                            )
                            .transition(.opacity.combined(with: .move(edge: .top)))
                        }

                        if let error = model.sleepError {
                            ErrorBanner(
                                message: error.message,
                                isWarning: error.isWarning,
                                onDismiss: { model.dismissSleepError() }
                            )
                            .transition(.opacity)
                        }
                    }
                }
            }
            .padding(14)
            .modifier(ClearLiquidGlassCardModifier(cornerRadius: 20, tintOpacity: model.glassTintOpacity))
            .animation(QuickSwitchMotion.drawer, value: model.keepAwakeEnabled)
            .animation(QuickSwitchMotion.drawer, value: model.sleepDisabled)
        }

        if model.hasVisibleSoundSection {
            SoundControlCard()
        }

        let duplicateMainPauseError = model.isVisible(.darkMode)
            && model.isAppearanceSchedulePaused
            && model.appearanceError?.message == model.appearanceSchedulePauseReason?.detailMessage
        if let error = model.appearanceError, !duplicateMainPauseError {
            VStack(alignment: .leading, spacing: 6) {
                ErrorBanner(
                    message: error.message,
                    isWarning: error.isWarning,
                    onDismiss: { model.dismissAppearanceError() }
                )
                HStack(spacing: 10) {
                    if error.needsAutomationPermission {
                        Button("前往隐私与安全性 → 自动化") {
                            model.openAutomationSettings()
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                    if error.needsAppearanceSettings {
                        Button("打开系统外观设置") {
                            model.openAppearanceSettings()
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                    if model.isAppearanceSchedulePaused && !model.isVisible(.darkMode) {
                        Spacer(minLength: 4)
                        Button("恢复定时") {
                            model.resumePausedAppearanceSchedule()
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                        .disabled(model.isSavingAppearanceSchedule)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(ClearLiquidGlassCardModifier(cornerRadius: 16, tintOpacity: model.glassTintOpacity))
            .transition(.opacity)
        }

        if let error = model.featureError {
            VStack(alignment: .leading, spacing: 6) {
                ErrorBanner(
                    message: error.message,
                    isWarning: error.isWarning,
                    onDismiss: { model.dismissFeatureError() }
                )
                if error.needsAutomationPermission {
                    Button("前往隐私与安全性 → 自动化") {
                        model.openAutomationSettings()
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .modifier(ClearLiquidGlassCardModifier(cornerRadius: 16, tintOpacity: model.glassTintOpacity))
            .transition(.opacity)
        }
    }

    // MARK: Settings Modular Cards

    private var settingsCards: some View {
        VStack(spacing: 10) {
            Picker("设置分组", selection: Binding(
                get: { model.selectedSettingsTab },
                set: { newTab in
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        model.selectedSettingsTab = newTab
                    }
                    switchRegistry.cancelInactiveInteractions()
                }
            )) {
                ForEach(SettingsTab.allCases) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .padding(8)
            .modifier(ClearLiquidGlassCardModifier(cornerRadius: 16, tintOpacity: model.glassTintOpacity))

            Group {
                switch model.selectedSettingsTab {
                case .general:
                    GeneralSettingsCard()
                        .transition(.opacity)
                case .appearance:
                    AppearanceSettingsCard()
                        .transition(.opacity)
                case .display:
                    DisplaySettingsCard()
                        .transition(.opacity)
                }
            }
            .padding(14)
            .modifier(ClearLiquidGlassCardModifier(cornerRadius: 20, tintOpacity: model.glassTintOpacity))
        }
    }

    // MARK: Footer Floating Bar

    private var footerCard: some View {
        HStack {
            if model.showingSettings {
                switch model.selectedSettingsTab {
                case .display:
                    Button("恢复默认") {
                        withAnimation(.easeOut(duration: 0.18)) {
                            model.resetVisibleItems()
                        }
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 12))
                    .disabled(model.hiddenItems.isEmpty)
                case .appearance:
                    Button("重置玻璃透明度") {
                        withAnimation(.easeOut(duration: 0.16)) {
                            model.resetGlassOpacity()
                        }
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 12))
                    .disabled(model.isDefaultGlassOpacity)
                case .general:
                    Text(versionDisplayText)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }

                Spacer()

                Button("完成") {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        model.cancelAppearanceScheduleDraft()
                        model.showingSettings = false
                    }
                    switchRegistry.cancelInactiveInteractions()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            } else {
                if model.sleepDisabled == true {
                    Label("装包前请关闭合盖不休眠", systemImage: "exclamationmark.circle.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.orange)
                } else {
                    Text(versionDisplayText)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }

                Spacer()

                FooterQuitButton(disabled: model.changingSleep) {
                    NSApplication.shared.terminate(nil)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .modifier(ClearLiquidGlassCardModifier(cornerRadius: 18, tintOpacity: model.glassTintOpacity))
    }
}

// MARK: - Settings Cards

private struct GeneralSettingsCard: View {
    @EnvironmentObject private var model: QuickSwitchModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                SectionEyebrow("启动")

                ControlFeatureRow(
                    switchID: "settings.launchAtLogin",
                    symbol: "power",
                    tint: .green,
                    title: "开机自启动",
                    detail: "登录系统时自动启动 YuBox",
                    isOn: model.launchAtLoginBinding,
                    isPending: false
                )

                if model.launchAtLoginRequiresApproval {
                    HStack(spacing: 6) {
                        Text("需在系统设置中允许后台启动")
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("前往设置") { model.openLoginItemsSettings() }
                            .buttonStyle(.link)
                    }
                    .font(.caption)
                }

                if let loginError = model.loginItemError {
                    ErrorBanner(
                        message: loginError.message,
                        isWarning: loginError.isWarning,
                        onDismiss: { model.dismissLoginItemError() }
                    )
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                SectionEyebrow("权限管理")

                if model.hasSleepRule {
                    HStack(alignment: .center, spacing: 10) {
                        IconBadge(symbol: "lock.shield.fill", tint: .blue, active: true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("合盖免密授权")
                                .font(.system(size: 13, weight: .medium))
                            Text(sleepRuleSubtitle)
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 6)
                        Button("撤销") { model.revokeSleepRule() }
                            .buttonStyle(.link)
                            .font(.system(size: 12))
                            .disabled(!model.canRevokeSleepRule)
                    }
                } else {
                    HStack(spacing: 10) {
                        IconBadge(symbol: "lock.shield", tint: .secondary, active: false)
                        Text("合盖免密授权")
                            .font(.system(size: 13, weight: .medium))
                        Spacer()
                        Text("未授权")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                }

                if model.needsSleepRecovery {
                    HStack(alignment: .center, spacing: 8) {
                        Text(model.sleepDisabled == true ? "系统睡眠已禁用，撤销不会恢复睡眠" : "无法读取系统睡眠状态，请先恢复")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 4)
                        Button("恢复系统睡眠") { model.restoreSleepWithAdmin() }
                            .buttonStyle(.link)
                            .font(.caption)
                            .disabled(model.changingSleep)
                    }
                }

                if let error = model.sleepError {
                    ErrorBanner(
                        message: error.message,
                        isWarning: error.isWarning,
                        onDismiss: { model.dismissSleepError() }
                    )
                }
            }
        }
    }

    private var sleepRuleSubtitle: String {
        switch model.sleepDisabled {
        case false:
            return "当前账户已授权免密切换睡眠"
        case true:
            return "请先关闭合盖不休眠再撤销"
        case nil:
            return "睡眠状态未知，请先恢复后再撤销"
        }
    }
}

private struct MainAppearanceScheduleSection: View {
    @EnvironmentObject private var model: QuickSwitchModel
    @StateObject private var hover = HoverState()

    private var compactBadgeText: String {
        if model.isAppearanceSchedulePaused {
            return "已暂停"
        }
        if model.isEditingAppearanceScheduleDraft && !model.appearanceSchedule.isEnabled {
            return "设置时间"
        }
        if model.appearanceSchedule.isEnabled {
            return model.appearanceScheduleCompactRangeText
        }
        return "未开启"
    }

    private var iconColor: Color {
        if model.isAppearanceSchedulePaused { return .orange }
        if model.showAppearanceScheduleEditor { return .indigo }
        return .secondary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(QuickSwitchMotion.drawer) {
                        model.toggleMainAppearanceScheduleExpanded()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: model.showAppearanceScheduleEditor ? "clock.fill" : "clock")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(iconColor)
                            .frame(width: 14)

                        Text("定时切换")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.primary)

                        Text(compactBadgeText)
                            .font(.system(size: 10.5))
                            .monospacedDigit()
                            .foregroundStyle(model.isAppearanceSchedulePaused ? Color.orange : Color.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        Spacer(minLength: 2)

                        if model.appearanceSchedule.isEnabled {
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .rotationEffect(.degrees(model.isMainScheduleDrawerVisible ? 180 : 0))
                                .animation(QuickSwitchMotion.drawer, value: model.isMainScheduleDrawerVisible)
                        }
                    }
                    .padding(.leading, 10)
                    .padding(.vertical, 7)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.isSavingAppearanceSchedule)
                .onHover { hovering in
                    withAnimation(QuickSwitchMotion.hover) {
                        hover.isHovered = hovering
                    }
                }

                Toggle("", isOn: Binding(
                    get: { model.showAppearanceScheduleEditor },
                    set: { newValue in
                        withAnimation(QuickSwitchMotion.drawer) {
                            model.setAppearanceScheduleToggle(newValue)
                        }
                    }
                ))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .disabled(model.isSavingAppearanceSchedule)
                .padding(.trailing, 10)
                .padding(.vertical, 6)
            }

            if model.isMainScheduleDrawerVisible {
                VStack(alignment: .leading, spacing: 8) {
                    Divider()
                        .opacity(0.45)

                    AppearanceScheduleEditorBody(compact: true)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 9)
                .transition(.opacity.combined(with: .move(edge: .top)))
            } else if model.isAppearanceSchedulePaused, let pauseReason = model.appearanceSchedulePauseReason {
                HStack(spacing: 6) {
                    Text(pauseReason.shortStatus)
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                    Spacer(minLength: 4)
                    Button("恢复定时") {
                        withAnimation(QuickSwitchMotion.drawer) {
                            model.resumePausedAppearanceSchedule()
                        }
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 10.5, weight: .medium))
                    .disabled(model.isSavingAppearanceSchedule)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 7)
                .transition(.opacity)
            } else if model.isAppearanceScheduleRunning && model.appearanceManualOverride != nil {
                HStack(spacing: 6) {
                    Text("已临时覆盖定时计划")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button("立即恢复计划") {
                        withAnimation(QuickSwitchMotion.drawer) {
                            model.restoreAppearanceScheduleNow()
                        }
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 10.5, weight: .medium))
                    .disabled(model.isSwitchingAppearance || model.isSavingAppearanceSchedule)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 7)
                .transition(.opacity)
            } else if model.appearanceScheduleRecentlyDisabled {
                HStack {
                    Button("前往系统设置 → 外观") {
                        model.openAppearanceSettings()
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 10.5))
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 7)
                .transition(.opacity)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(hover.isHovered && !model.isMainScheduleDrawerVisible ? 0.08 : 0.05))
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .animation(QuickSwitchMotion.drawer, value: model.isMainScheduleDrawerVisible)
    }
}

private struct AppearanceScheduleEditorBody: View {
    @EnvironmentObject private var model: QuickSwitchModel
    let compact: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Label("切换为浅色", systemImage: "sun.max.fill")
                    .font(.system(size: compact ? 11.5 : 12.5))
                    .foregroundStyle(.primary)
                Spacer()
                DatePicker(
                    "切换为浅色",
                    selection: model.draftLightTimeDateBinding,
                    displayedComponents: .hourAndMinute
                )
                .labelsHidden()
                .datePickerStyle(.stepperField)
                .controlSize(.small)
                .disabled(model.isSavingAppearanceSchedule)
            }

            HStack {
                Label("切换为深色", systemImage: "moon.fill")
                    .font(.system(size: compact ? 11.5 : 12.5))
                    .foregroundStyle(.primary)
                Spacer()
                DatePicker(
                    "切换为深色",
                    selection: model.draftDarkTimeDateBinding,
                    displayedComponents: .hourAndMinute
                )
                .labelsHidden()
                .datePickerStyle(.stepperField)
                .controlSize(.small)
                .disabled(model.isSavingAppearanceSchedule)
            }

            if model.draftTimesConflict {
                Text("请选择两个不同的时间")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.orange)
            }

            if model.hasUnsavedAppearanceScheduleDraft {
                if model.appearancePolicy == .automatic {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("系统已开启「自动」外观，请先在系统设置选择固定浅色或深色，返回后重新检查。")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 10) {
                            Button("打开系统外观设置") {
                                model.openAppearanceSettings()
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                            Button("重新检查") {
                                model.recheckAppearancePolicy()
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        }
                    }
                } else if model.appearancePolicy == .unknown {
                    HStack(spacing: 8) {
                        Text("暂时无法确认系统外观策略")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.orange)
                        Spacer(minLength: 4)
                        Button("重新检查") {
                            model.recheckAppearancePolicy()
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                } else {
                    if let preview = model.appearanceScheduleDraftPreviewText {
                        Text(preview)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Text("保存并应用后会按当前时段调整 Mac 系统外观。")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    Spacer()
                    Button("取消") {
                        withAnimation(QuickSwitchMotion.drawer) {
                            model.cancelAppearanceScheduleDraft()
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(model.isSavingAppearanceSchedule)

                    Button(model.isSavingAppearanceSchedule ? "正在应用…" : "保存并应用") {
                        withAnimation(QuickSwitchMotion.drawer) {
                            model.saveAndApplyAppearanceScheduleDraft()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!model.canSaveAppearanceScheduleDraft)
                }
                .padding(.top, 2)
            } else if model.isAppearanceSchedulePaused, let pauseReason = model.appearanceSchedulePauseReason {
                VStack(alignment: .leading, spacing: 5) {
                    Text(pauseReason.detailMessage)
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 10) {
                        if pauseReason == .automaticPolicy {
                            Button("打开系统外观设置") {
                                model.openAppearanceSettings()
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        } else if pauseReason == .permissionDenied {
                            Button("前往隐私与安全性 → 自动化") {
                                model.openAutomationSettings()
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        } else {
                            Button("重新检查") {
                                model.recheckAppearancePolicy()
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        }
                        Spacer(minLength: 4)
                        Button("恢复定时") {
                            withAnimation(QuickSwitchMotion.drawer) {
                                model.resumePausedAppearanceSchedule()
                            }
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                        .disabled(model.isSavingAppearanceSchedule)
                    }
                }
            } else if let summary = model.appearanceScheduleRunningSummaryText {
                Text(summary)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if model.appearanceManualOverride != nil {
                    Button("立即恢复计划") {
                        withAnimation(QuickSwitchMotion.drawer) {
                            model.restoreAppearanceScheduleNow()
                        }
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                    .disabled(model.isSwitchingAppearance || model.isSavingAppearanceSchedule)
                }
            }

            Text("仅在 YuBox 运行时执行")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        }
    }
}

private struct AppearanceSettingsCard: View {
    @EnvironmentObject private var model: QuickSwitchModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionEyebrow("面板外观")

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("玻璃底色不透明度")
                        .font(.system(size: 13, weight: .medium))
                    Spacer()
                    Text("\(Int(round(model.glassTintOpacity * 100)))%")
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }

                Slider(value: $model.glassTintOpacity, in: 0.0...1.0, step: 0.01)
                    .controlSize(.small)

                HStack {
                    Text("0% 全通透")
                    Spacer()
                    Text("100% 不透明")
                }
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            }

            HStack(spacing: 6) {
                ForEach(GlassPreset.allCases) { preset in
                    let isSelected = abs(model.glassTintOpacity - preset.opacity) < 0.03
                    Button {
                        withAnimation(QuickSwitchMotion.drawer) {
                            model.glassTintOpacity = preset.opacity
                        }
                    } label: {
                        Text(preset.rawValue)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.06))
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(PressScaleButtonStyle(scale: 0.96))
                }
            }

            Text("拖动滑块可实时调节玻璃在复杂壁纸或窗口上的文字可读性。")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

private struct DisplaySettingsCard: View {
    @EnvironmentObject private var model: QuickSwitchModel

    private let groups = ["桌面与 Dock", "电源与休眠", "声音控制"]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(groups, id: \.self) { group in
                VStack(alignment: .leading, spacing: 6) {
                    SectionEyebrow(group)
                        .padding(.bottom, 2)

                    ForEach(PanelItem.allCases.filter { $0.group == group }) { item in
                        DisplayItemRow(item: item)
                    }
                }

                if group != groups.last {
                    Divider()
                }
            }
        }
    }
}

@MainActor
final class HoverState: ObservableObject {
    @Published var isHovered = false
}

// Use a real AppKit control beside the label button. AppKit owns mouse tracking,
// keyboard activation and accessibility for the square.
private struct VisibilityCheckbox: NSViewRepresentable {
    let title: String
    @Binding var isOn: Bool
    @Environment(\.isEnabled) private var enabled

    @MainActor final class Coordinator: NSObject {
        var value: Binding<Bool>
        init(_ value: Binding<Bool>) { self.value = value }

        @objc func changed(_ sender: NSButton) {
            value.wrappedValue = sender.state == .on
            // The model may reject hiding the last visible item.
            sender.state = value.wrappedValue ? .on : .off
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator($isOn) }

    func makeNSView(context: Context) -> NSButton {
        let box = NSButton(checkboxWithTitle: "", target: context.coordinator,
                           action: #selector(Coordinator.changed(_:)))
        box.setAccessibilityLabel(title)
        return box
    }

    func updateNSView(_ box: NSButton, context: Context) {
        context.coordinator.value = $isOn
        box.isEnabled = enabled
        let state: NSControl.StateValue = isOn ? .on : .off
        if box.state != state { box.state = state }
    }
}

private struct DisplayItemRow: View {
    @EnvironmentObject private var model: QuickSwitchModel
    @StateObject private var hover = HoverState()
    let item: PanelItem

    var body: some View {
        let visibility = model.visibilityBinding(for: item)
        let isVisible = visibility.wrappedValue
        let lockLastItem = isVisible && model.visibleItemCount <= 1

        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 0) {
                Button {
                    visibility.wrappedValue.toggle()
                } label: {
                    HStack(spacing: 10) {
                        Text(item.title)
                            .font(.system(size: 13))
                            .foregroundStyle(.primary)
                        if model.isItemCurrentlyActive(item) {
                            Text("运行中")
                                .font(.system(size: 10, weight: .medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.accentColor.opacity(0.14)))
                                .foregroundStyle(Color.accentColor)
                        }
                        Spacer(minLength: 8)
                    }
                    .padding(.leading, 6)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHidden(true)
                VisibilityCheckbox(title: item.title, isOn: visibility)
                    .frame(width: 16, height: 16)
                    .padding(.trailing, 6)
            }
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(hover.isHovered && !lockLastItem ? Color.primary.opacity(0.06) : Color.clear)
            )
            .background(GeometryReader { proxy in
                Color.clear.preference(key: DisplayRowBounds.self, value: [
                    item: proxy.frame(in: .named(SwitchHitRegistry.coordinateSpaceName))
                ])
            })
            .disabled(lockLastItem)
            .onHover { hovering in
                withAnimation(QuickSwitchMotion.hover) { hover.isHovered = hovering }
            }
            .help(lockLastItem ? "至少保留一个显示项目" : (isVisible ? "在主面板隐藏" : "在主面板显示"))

            if item == .darkMode && !isVisible && model.appearanceSchedule.isEnabled {
                HStack(spacing: 6) {
                    Text(model.isAppearanceSchedulePaused ? "定时已暂停" : "定时仍在运行")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    Button("重新显示") {
                        withAnimation(QuickSwitchMotion.drawer) {
                            model.setItemVisible(true, for: .darkMode)
                        }
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 10.5))
                }
                .padding(.horizontal, 6)
                .padding(.bottom, 2)
            }
        }
    }
}

// MARK: - Droplet Switch Gesture Engine (Continuous Zero-Jump Drag + Unified Preview & Commit)

struct DropletSwitchGesture: Sendable {
    static let trackWidth: CGFloat = 46
    static let trackHeight: CGFloat = 24
    static let restKnobWidth: CGFloat = 24
    static let restKnobHeight: CGFloat = 20
    static let glassKnobWidth: CGFloat = 31
    static let glassKnobHeight: CGFloat = 26
    static let hitWidth: CGFloat = 58
    static let hitHeight: CGFloat = 34
    static let maxTravel: CGFloat = (trackWidth - restKnobWidth) / 2 - 2 // 9pt

    /// Small deadzone before visual tracking begins; subtracted smoothly so motion starts at 0pt with zero jump.
    static let dragDeadzone: CGFloat = 2.0
    /// Horizontal movement beyond this is treated as a deliberate drag (unless matching short-excursion tap).
    static let tapMaxHorizontalDrift: CGFloat = 5.5
    static let tapMaxVerticalDrift: CGFloat = 10.0

    static let shortExcursionMaxPeakX: CGFloat = 14
    static let shortExcursionMaxPeakY: CGFloat = 14
    static let shortExcursionReturnX: CGFloat = 3.5
    static let shortExcursionReturnY: CGFloat = 12
    static let shortExcursionMaxDuration: TimeInterval = 0.18
    static let verticalCancelThreshold: CGFloat = 40
    static let hitSlop: CGFloat = 10

    var initialIsOn: Bool
    var downTimestamp: TimeInterval
    var isTrackingDrag: Bool = false
    var maxAbsDX: CGFloat = 0
    var maxAbsDY: CGFloat = 0
    var currentDX: CGFloat = 0
    var currentDY: CGFloat = 0

    init(initialIsOn: Bool, downTimestamp: TimeInterval) {
        self.initialIsOn = initialIsOn
        self.downTimestamp = downTimestamp
    }

    static func baseOffset(isOn: Bool) -> CGFloat {
        isOn ? maxTravel : -maxTravel
    }

    /// Continuous deadzone-subtracted delta: 0 for |dx| <= 2pt, then 1:1 linear with zero discontinuity.
    static func softDelta(_ dx: CGFloat) -> CGFloat {
        if abs(dx) <= dragDeadzone {
            return 0
        }
        return dx > 0 ? (dx - dragDeadzone) : (dx + dragDeadzone)
    }

    static func clampedOffset(initialIsOn: Bool, dx: CGFloat) -> CGFloat {
        min(max(baseOffset(isOn: initialIsOn) + softDelta(dx), -maxTravel), maxTravel)
    }

    /// Continuous 0...1 progress along the track for smooth tint interpolation while dragging.
    static func visualProgress(initialIsOn: Bool, dx: CGFloat) -> Double {
        let offset = clampedOffset(initialIsOn: initialIsOn, dx: dx)
        return Double((offset + maxTravel) / (maxTravel * 2))
    }

    static func projectedIsOn(initialIsOn: Bool, dx: CGFloat) -> Bool {
        let pos = baseOffset(isOn: initialIsOn) + softDelta(dx)
        return initialIsOn ? (pos > 0) : (pos >= 0)
    }

    mutating func update(dx: CGFloat, dy: CGFloat) -> CGFloat? {
        currentDX = dx
        currentDY = dy
        maxAbsDX = max(maxAbsDX, abs(dx))
        maxAbsDY = max(maxAbsDY, abs(dy))

        if !isTrackingDrag && maxAbsDX > Self.dragDeadzone && abs(dx) >= abs(dy) * 0.5 {
            isTrackingDrag = true
        }
        return isTrackingDrag ? dx : nil
    }

    func resolveTarget(
        dx: CGFloat,
        dy: CGFloat,
        upTimestamp: TimeInterval,
        upLocationInBounds: CGPoint,
        bounds: CGRect
    ) -> Bool {
        let elapsed = max(0, upTimestamp - downTimestamp)

        // 1. Clean tap (minimal drift inside generous hit area)
        let isCleanTap = maxAbsDX <= Self.tapMaxHorizontalDrift && maxAbsDY <= Self.tapMaxVerticalDrift
        if isCleanTap {
            let expandedHit = bounds.insetBy(dx: -Self.hitSlop, dy: -Self.hitSlop)
            return expandedHit.contains(upLocationInBounds) ? !initialIsOn : initialIsOn
        }

        // 2. Brief, small outward-and-back trackpad jitter -> still treated as a tap
        let isShortExcursionTap =
            elapsed <= Self.shortExcursionMaxDuration &&
            maxAbsDX <= Self.shortExcursionMaxPeakX &&
            maxAbsDY <= Self.shortExcursionMaxPeakY &&
            abs(dx) <= Self.shortExcursionReturnX &&
            abs(dy) <= Self.shortExcursionReturnY
        if isShortExcursionTap {
            return !initialIsOn
        }

        // 3. Deliberate drag: vertical pull-away cancels; otherwise commit matches exact drag preview
        if abs(dy) > Self.verticalCancelThreshold {
            return initialIsOn
        }
        return Self.projectedIsOn(initialIsOn: initialIsOn, dx: dx)
    }
}

// MARK: - Native Clear Liquid Glass Droplet Switch (Pure SwiftUI Visual + Window-Level Event Capture)

@MainActor
final class DropletSwitchState: ObservableObject {
    @Published var isPressed = false
    @Published var isMorphing = false
    @Published var dragTranslationX: CGFloat? = nil
    @Published var dragBaseIsOn: Bool? = nil
    private var settleTask: Task<Void, Never>?

    var isActivelyDragging: Bool {
        dragTranslationX != nil
    }

    func beginPress(initialIsOn: Bool) {
        settleTask?.cancel()
        settleTask = nil
        dragBaseIsOn = initialIsOn
        dragTranslationX = nil
        withAnimation(QuickSwitchMotion.press) {
            isPressed = true
        }
    }

    func updateDrag(_ translationX: CGFloat?) {
        // Direct 1:1 pointer tracking with zero animation lag or snap jumps.
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            dragTranslationX = translationX
        }
    }

    func finishPress(didChangeValue: Bool, commitValue: () -> Void) {
        withAnimation(QuickSwitchMotion.switchSpring) {
            dragTranslationX = nil
            dragBaseIsOn = nil
            isPressed = false
            if didChangeValue {
                isMorphing = true
                commitValue()
            }
        }
        if didChangeValue {
            scheduleSettle(delayMilliseconds: 220)
        } else if isMorphing {
            scheduleSettle(delayMilliseconds: 120)
        }
    }

    func cancelInteraction() {
        withAnimation(QuickSwitchMotion.switchSpring) {
            dragTranslationX = nil
            dragBaseIsOn = nil
            isPressed = false
        }
        if isMorphing {
            scheduleSettle(delayMilliseconds: 110)
        }
    }

    func triggerMorph() {
        withAnimation(QuickSwitchMotion.switchSpring) {
            isMorphing = true
        }
        scheduleSettle(delayMilliseconds: 220)
    }

    private func scheduleSettle(delayMilliseconds: Int) {
        settleTask?.cancel()
        settleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMilliseconds))
            guard !Task.isCancelled, let self else { return }
            withAnimation(QuickSwitchMotion.switchSpring) {
                self.isMorphing = false
            }
            self.settleTask = nil
        }
    }

    deinit {
        settleTask?.cancel()
    }
}

private struct LiquidDropletSwitch: View {
    let switchID: String
    let title: String
    @Binding var isOn: Bool
    let activeTint: Color
    let isEnabled: Bool

    @EnvironmentObject private var switchRegistry: SwitchHitRegistry
    @StateObject private var state = DropletSwitchState()

    private var isLiquidActive: Bool {
        state.isPressed || state.isMorphing
    }

    private var knobWidth: CGFloat {
        isLiquidActive ? DropletSwitchGesture.glassKnobWidth : DropletSwitchGesture.restKnobWidth
    }

    private var knobHeight: CGFloat {
        isLiquidActive ? DropletSwitchGesture.glassKnobHeight : DropletSwitchGesture.restKnobHeight
    }

    private var effectiveOffsetX: CGFloat {
        if let dx = state.dragTranslationX {
            let baseIsOn = state.dragBaseIsOn ?? isOn
            return DropletSwitchGesture.clampedOffset(initialIsOn: baseIsOn, dx: dx)
        }
        return DropletSwitchGesture.baseOffset(isOn: isOn)
    }

    private var trackTintProgress: Double {
        if let dx = state.dragTranslationX {
            let baseIsOn = state.dragBaseIsOn ?? isOn
            return DropletSwitchGesture.visualProgress(initialIsOn: baseIsOn, dx: dx)
        }
        return isOn ? 1.0 : 0.0
    }

    var body: some View {
        ZStack {
            ZStack {
                Capsule()
                    .fill(Color.primary.opacity(0.16))
                Capsule()
                    .fill(activeTint)
                    .opacity(trackTintProgress)
            }
            .frame(width: DropletSwitchGesture.trackWidth, height: DropletSwitchGesture.trackHeight)

            dropletKnob
                .offset(x: effectiveOffsetX)
        }
        .frame(width: DropletSwitchGesture.hitWidth, height: DropletSwitchGesture.hitHeight)
        .contentShape(Rectangle())
        .opacity(isEnabled ? 1.0 : 0.45)
        .animation(state.isActivelyDragging ? nil : QuickSwitchMotion.switchSpring, value: isOn)
        .background(
            GeometryReader { proxy in
                let frame = proxy.frame(in: .named(SwitchHitRegistry.coordinateSpaceName))
                Color.clear
                    .onAppear {
                        registerFrame(frame)
                    }
                    .onChange(of: frame) { _, newFrame in
                        registerFrame(newFrame)
                    }
                    .onChange(of: isEnabled) { _, _ in
                        registerFrame(frame)
                    }
            }
        )
        .onChange(of: isOn) { _, _ in
            if !state.isActivelyDragging && !state.isMorphing {
                state.triggerMorph()
            }
        }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled {
                state.cancelInteraction()
            }
        }
        .onDisappear {
            state.cancelInteraction()
            switchRegistry.remove(id: switchID, token: ObjectIdentifier(state))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(isOn ? "已开启" : "已关闭")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            guard isEnabled else { return }
            isOn.toggle()
        }
    }

    private func registerFrame(_ frame: CGRect) {
        let entry = SwitchHitRegistry.Entry(
            id: switchID,
            token: ObjectIdentifier(state),
            frameInPanel: frame,
            isOn: { isOn },
            isEnabled: { isEnabled },
            onPressBegan: { initial in
                state.beginPress(initialIsOn: initial)
            },
            onDragChanged: { dx in
                state.updateDrag(dx)
            },
            onCommit: { targetOn in
                let didChange = targetOn != isOn
                state.finishPress(didChangeValue: didChange) {
                    isOn = targetOn
                }
            },
            onCancel: {
                state.cancelInteraction()
            }
        )
        switchRegistry.upsert(entry)
    }

    @ViewBuilder
    private var dropletKnob: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            ZStack {
                Capsule()
                    .fill(Color.white.opacity(isLiquidActive ? 0.06 : 0.98))
                    .shadow(
                        color: Color.black.opacity(isLiquidActive ? 0.10 : 0.18),
                        radius: isLiquidActive ? 4 : 2,
                        x: 0,
                        y: isLiquidActive ? 2 : 1
                    )
            }
            .frame(width: knobWidth, height: knobHeight)
            .glassEffect(.clear, in: Capsule())
        } else {
            Capsule()
                .fill(Color.white.opacity(isLiquidActive ? 0.55 : 0.98))
                .frame(width: knobWidth, height: knobHeight)
                .shadow(color: Color.black.opacity(0.18), radius: 2.5, x: 0, y: 1.2)
        }
        #else
        Capsule()
            .fill(Color.white.opacity(isLiquidActive ? 0.55 : 0.98))
            .frame(width: knobWidth, height: knobHeight)
            .shadow(color: Color.black.opacity(0.18), radius: 2.5, x: 0, y: 1.2)
        #endif
    }
}

// MARK: - Controllable Clear Liquid Glass Card & Reusable Primitives

struct PressScaleButtonStyle: ButtonStyle {
    var scale: CGFloat = 0.94

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1.0)
            .opacity(configuration.isPressed ? 0.88 : 1.0)
            .animation(QuickSwitchMotion.press, value: configuration.isPressed)
    }
}

private struct FooterQuitButton: View {
    let disabled: Bool
    let action: () -> Void
    @StateObject private var hover = HoverState()

    var body: some View {
        Button(action: action) {
            Text("退出")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(hover.isHovered ? .primary : .secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(hover.isHovered && !disabled ? Color.primary.opacity(0.08) : Color.clear)
                )
                .contentShape(Rectangle())
        }
        .disabled(disabled)
        .buttonStyle(PressScaleButtonStyle(scale: 0.95))
        .onHover { hovering in
            withAnimation(QuickSwitchMotion.hover) {
                hover.isHovered = hovering
            }
        }
    }
}

struct ClearLiquidGlassCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let cornerRadius: CGFloat
    let tintOpacity: Double

    private var adaptiveTint: Color {
        if colorScheme == .dark {
            return Color(white: 0.10).opacity(tintOpacity)
        }
        return Color.white.opacity(tintOpacity)
    }

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            content
                .glassEffect(
                    .clear.tint(adaptiveTint),
                    in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                )
        } else {
            fallback(content)
        }
        #else
        fallback(content)
        #endif
    }

    private func fallback(_ content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(adaptiveTint)
                    )
                    .shadow(color: Color.black.opacity(0.14), radius: 14, x: 0, y: 6)
            )
    }
}

struct SectionEyebrow: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
    }
}

private struct IconBadge: View {
    let symbol: String
    let tint: Color
    let active: Bool

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(active ? Color.white : Color.primary.opacity(0.78))
            .frame(width: 28, height: 28)
            .background(
                Circle()
                    .fill(active ? tint : Color.primary.opacity(0.09))
            )
            .animation(.spring(response: 0.24, dampingFraction: 0.78), value: active)
    }
}

private struct LidAutoDisplaySleepRow: View {
    @Binding var isOn: Bool
    let disabled: Bool

    var body: some View {
        HStack(spacing: 8) {
            Button {
                isOn.toggle()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isOn ? "moon.fill" : "display")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isOn ? Color.orange : Color.secondary)
                        .frame(width: 16)

                    VStack(alignment: .leading, spacing: 1) {
                        Text("合盖自动熄屏")
                            .font(.system(size: 12, weight: .medium))
                        Text(isOn ? "仅内建屏时合盖熄屏，不影响外屏" : "默认关闭，不主动干预屏幕熄灭")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 6)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(disabled)

            Toggle("", isOn: $isOn)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .disabled(disabled)
        }
        .opacity(disabled ? 0.55 : 1)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
        .help("仅使用内建屏幕时，合盖自动熄屏；连接外接屏或退出应用时自动交由系统管理。")
    }
}

private struct ControlFeatureRow: View {
    let switchID: String
    let symbol: String
    let tint: Color
    let title: String
    let detail: String
    var accessibilityDetail: String? = nil
    @Binding var isOn: Bool
    let isPending: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Button {
                guard !isPending else { return }
                isOn.toggle()
            } label: {
                IconBadge(symbol: symbol, tint: tint, active: isOn)
                    .contentShape(Circle())
            }
            .buttonStyle(PressScaleButtonStyle(scale: 0.90))
            .disabled(isPending)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .medium))
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(title)
            .accessibilityValue(accessibilityDetail ?? detail)
            .help(accessibilityDetail ?? detail)

            Spacer(minLength: 4)

            LiquidDropletSwitch(
                switchID: switchID,
                title: title,
                isOn: $isOn,
                activeTint: tint,
                isEnabled: !isPending
            )
            .fixedSize()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct HeaderCircleButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var hover = HoverState()
    let systemName: String
    let helpText: String
    let tintOpacity: Double
    let action: () -> Void

    private var adaptiveTint: Color {
        if colorScheme == .dark {
            return Color(white: 0.10).opacity(tintOpacity)
        }
        return Color.white.opacity(tintOpacity)
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .fill(Color.primary.opacity(hover.isHovered ? 0.08 : 0.0))
                Image(systemName: systemName)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.88))
            }
            .frame(width: 46, height: 46)
            .modifier(CircleGlassModifier(tint: adaptiveTint))
            .contentShape(Circle())
        }
        .buttonStyle(PressScaleButtonStyle(scale: 0.93))
        .onHover { hovering in
            withAnimation(QuickSwitchMotion.hover) {
                hover.isHovered = hovering
            }
        }
        .help(helpText)
    }
}

private struct CircleGlassModifier: ViewModifier {
    let tint: Color

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            // Avoid .interactive() inside GlassEffectContainer: combining .interactive() with
            // custom press-scale and window alpha fade-in causes macOS 26/27 Liquid Glass to
            // occasionally drop the circular backing surface on open/transition.
            content.glassEffect(.clear.tint(tint), in: Circle())
        } else {
            fallback(content)
        }
        #else
        fallback(content)
        #endif
    }

    private func fallback(_ content: Content) -> some View {
        content
            .background(
                Circle()
                    .fill(.ultraThinMaterial)
                    .overlay(Circle().fill(tint))
                    .shadow(color: Color.black.opacity(0.14), radius: 10, x: 0, y: 4)
            )
    }
}

struct ErrorBanner: View {
    let message: String
    let isWarning: Bool
    var onDismiss: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: isWarning ? "info.circle.fill" : "exclamationmark.triangle.fill")
                .font(.caption)
                .padding(.top, 1)
            Text(message)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
            if let onDismiss {
                Spacer(minLength: 4)
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(3)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("关闭提示")
            }
        }
        .foregroundStyle(isWarning ? Color.secondary : Color.red)
    }
}
