import AppKit
import Combine
import SwiftUI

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
    var visibleBounds: CGRect?
    var onEntryRemovedOrDisabled: ((String) -> Void)?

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
    private let model = QuickSwitchModel()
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
    private var resizeScheduled = false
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
            button.sendAction(on: [.leftMouseDown])
            button.action = #selector(togglePanel(_:))
            button.target = self
        }
        statusItem = item
    }

    private func observeMenuBarState() {
        Publishers.CombineLatest(model.$sleepDisabled.removeDuplicates(), model.$keepAwakeEnabled.removeDuplicates())
            .receive(on: RunLoop.main)
            .sink { [weak self] sleepDisabled, keepAwake in
                guard let self, let button = self.statusItem?.button else { return }
                button.image = MenuBarArtwork.icon(sleepDisabled: sleepDisabled == true, keepAwake: keepAwake)
                button.toolTip = sleepDisabled == true
                    ? "QuickSwitch（系统睡眠已禁用）"
                    : (keepAwake ? "QuickSwitch（保持亮屏中）" : "QuickSwitch")
            }
            .store(in: &cancellables)

        Publishers.CombineLatest4(
            model.$showingSettings.removeDuplicates(),
            model.$selectedSettingsTab.removeDuplicates(),
            model.$keepAwakeEnabled.removeDuplicates(),
            model.$hiddenItems.removeDuplicates()
        )
        .dropFirst()
        .receive(on: RunLoop.main)
        .sink { [weak self] _, _, _, _ in
            self?.schedulePanelResize(animated: true)
        }
        .store(in: &cancellables)

        Publishers.CombineLatest4(
            model.$sleepError.removeDuplicates(),
            model.$featureError.removeDuplicates(),
            model.$loginItemError.removeDuplicates(),
            model.$launchAtLoginRequiresApproval.removeDuplicates()
        )
        .dropFirst()
        .receive(on: RunLoop.main)
        .sink { [weak self] _, _, _, _ in
            self?.schedulePanelResize(animated: true)
        }
        .store(in: &cancellables)

        Publishers.CombineLatest3(
            model.$hasSleepRule.removeDuplicates(),
            model.$sleepDisabled.removeDuplicates(),
            model.$changingSleep.removeDuplicates()
        )
        .dropFirst()
        .receive(on: RunLoop.main)
        .sink { [weak self] _, _, _ in
            self?.schedulePanelResize(animated: true)
        }
        .store(in: &cancellables)

        Publishers.CombineLatest4(
            model.$audioAppRows.map(\.count).removeDuplicates(),
            model.$showingOutputDevices.removeDuplicates(),
            model.$audioError.removeDuplicates(),
            model.$outputDevices.map(\.count).removeDuplicates()
        )
        .dropFirst()
        .receive(on: RunLoop.main)
        .sink { [weak self] _, _, _, _ in
            self?.schedulePanelResize(animated: true)
        }
        .store(in: &cancellables)
    }

    static func makePanelHost(
        model: QuickSwitchModel,
        switchRegistry: SwitchHitRegistry
    ) -> (controller: NSHostingController<AnyView>, container: NSView) {
        let rootView = AnyView(
            QuickSwitchPanel()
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

        self.hostingController = host.controller
        self.panel = panel
    }

    func windowDidResignKey(_ notification: Notification) {
        panel?.cancelActiveSwitchInteraction()
        guard !isOpeningPanel, !isClosingPanel, !model.changingSleep else { return }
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

        // Keep window hidden (alpha 0) until SwiftUI finishes laying out the post-reset state
        // and the glass compositor warms up, eliminating any single-frame jump or flash.
        panel.alphaValue = 0
        updatePanelFrame(animated: false)
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)

        DispatchQueue.main.async { [weak self] in
            guard let self, self.openGeneration == generation, let panel = self.panel, panel.isVisible else { return }
            self.updatePanelFrame(animated: false)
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

    private func schedulePanelResize(animated: Bool) {
        guard !isOpeningPanel, !isClosingPanel, let panel, panel.isVisible else { return }
        guard !resizeScheduled else { return }
        resizeScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.resizeScheduled = false
            guard !self.isClosingPanel, self.panel?.isVisible == true else { return }
            self.updatePanelFrame(animated: animated)
        }
    }

    private func updatePanelFrame(animated: Bool) {
        guard let panel, let hostingController, let button = statusItem?.button, let buttonWindow = button.window else { return }
        let fitting = hostingController.sizeThatFits(in: CGSize(width: 332, height: CGFloat.greatestFiniteMagnitude))
        let width = max(fitting.width, 332)
        let buttonFrameInWindow = button.convert(button.bounds, to: nil)
        let buttonFrameOnScreen = buttonWindow.convertToScreen(buttonFrameInWindow)
        let screen = buttonWindow.screen ?? NSScreen.main
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let margin: CGFloat = 10
        let maxPanelHeight = max(360, visibleFrame.height - margin * 2 - 20)
        let height = min(max(fitting.height, 120), maxPanelHeight)

        var x = buttonFrameOnScreen.midX - width / 2
        if x + width > visibleFrame.maxX - margin {
            x = visibleFrame.maxX - width - margin
        }
        if x < visibleFrame.minX + margin {
            x = visibleFrame.minX + margin
        }
        let y = max(visibleFrame.minY + margin, buttonFrameOnScreen.minY - height - 6)
        let targetFrame = NSRect(x: round(x), y: round(y), width: round(width), height: round(height))

        guard panel.frame != targetFrame else { return }
        if animated {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.20
                ctx.timingFunction = Self.smoothEaseOut
                ctx.allowsImplicitAnimation = true
                panel.animator().setFrame(targetFrame, display: true)
            }
        } else {
            panel.setFrame(targetFrame, display: true)
        }
    }

    private func installEventMonitors() {
        removeEventMonitors()
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                guard let self, !self.isOpeningPanel, !self.isClosingPanel, !self.model.changingSleep, self.panel?.isVisible == true else { return }
                self.lastResignCloseTime = CACurrentMediaTime()
                self.closePanel()
            }
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
            if event.keyCode == 53 { // Escape
                self?.closePanel()
                return nil
            }
            if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers?.lowercased() == "q" {
                if self?.model.changingSleep == false {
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

    private var activeSwitch: ActiveSwitchInteraction?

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
        guard let active = activeSwitch else { return }
        activeSwitch = nil
        switchRegistry?.entries[active.id]?.onCancel()
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            if activeSwitch != nil {
                cancelActiveSwitchInteraction()
            }
            let pt = panelPoint(from: event)
            let viewport = contentView.map { CGRect(origin: .zero, size: $0.bounds.size) }
                ?? CGRect(origin: .zero, size: frame.size)
            switchRegistry?.visibleBounds = viewport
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

        case .rightMouseDown, .scrollWheel:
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
            let symbol = NSImage(systemSymbolName: "cup.and.saucer.fill", accessibilityDescription: "QuickSwitch（系统睡眠已禁用）")
            symbol?.isTemplate = true
            return symbol ?? normalArtwork
        }
        return keepAwake ? badgedArtwork : normalArtwork
    }

    static let normalArtwork: NSImage = makeArtwork(badged: false)
    static let badgedArtwork: NSImage = makeArtwork(badged: true)

    private static func makeArtwork(badged: Bool) -> NSImage {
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
        image.size = NSSize(width: 16, height: 16)
        image.isTemplate = true
        return image
    }
}

// MARK: - Apple HIG + Controllable Clear Liquid Glass Modular Panel

struct QuickSwitchPanel: View {
    @EnvironmentObject private var model: QuickSwitchModel
    @EnvironmentObject private var switchRegistry: SwitchHitRegistry

    private var versionDisplayText: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "6"
        if short.localizedCaseInsensitiveContains("beta") {
            return "v\(short)"
        }
        if Bundle.main.bundleIdentifier?.hasSuffix(".beta") == true {
            return "v\(short) · 构建 \(build)"
        }
        return "v\(short)"
    }

    var body: some View {
        ViewThatFits(in: .vertical) {
            panelContent.fixedSize(horizontal: false, vertical: true)
            ScrollView(.vertical, showsIndicators: true) {
                panelContent
            }
            .scrollBounceBehavior(.basedOnSize)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
        }
        .frame(width: 332)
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
    }

    private var panelContent: some View {
        glassStage {
            VStack(spacing: 10) {
                headerRow
                if model.showingSettings {
                    settingsCards.transition(.opacity)
                } else {
                    mainCards.transition(.opacity)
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
        HStack(spacing: 8) {
            HStack(spacing: 10) {
                Image(nsImage: MenuBarArtwork.normalArtwork)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 17, height: 17)
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(Color.primary.opacity(0.08)))

                VStack(alignment: .leading, spacing: 1) {
                    Text(model.showingSettings ? "设置" : "QuickSwitch")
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
                withAnimation(.easeOut(duration: 0.20)) {
                    model.showingSettings.toggle()
                }
            }
        }
    }

    private var headerSubtitle: String {
        if model.sleepDisabled == true { return "系统睡眠已禁用" }
        if model.keepAwakeEnabled { return "保持亮屏中" }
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
                }
            }
            .padding(14)
            .modifier(ClearLiquidGlassCardModifier(cornerRadius: 20, tintOpacity: model.glassTintOpacity))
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
                            .transition(.opacity)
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
        }

        if model.hasVisibleSoundSection {
            SoundControlCard()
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
                    withAnimation(.easeOut(duration: 0.18)) {
                        model.selectedSettingsTab = newTab
                    }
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
                    Button("恢复默认") {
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
                    withAnimation(.easeOut(duration: 0.20)) {
                        model.showingSettings = false
                    }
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
                    detail: "登录系统时自动启动 QuickSwitch",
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

private struct AppearanceSettingsCard: View {
    @EnvironmentObject private var model: QuickSwitchModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionEyebrow("液态玻璃质感")

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("底色不透明度")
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
                        withAnimation(.easeOut(duration: 0.16)) {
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

private struct DisplayItemRow: View {
    @EnvironmentObject private var model: QuickSwitchModel
    @StateObject private var hover = HoverState()
    let item: PanelItem

    var body: some View {
        let isVisible = model.isVisible(item)
        let lockLastItem = isVisible && model.visibleItemCount <= 1

        Button {
            guard !lockLastItem else { return }
            withAnimation(.easeOut(duration: 0.16)) {
                model.setItemVisible(!isVisible, for: item)
            }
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
                Toggle(item.title, isOn: .constant(isVisible))
                    .labelsHidden()
                    .toggleStyle(.checkbox)
                    .disabled(lockLastItem)
                    .allowsHitTesting(false)
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(hover.isHovered && !lockLastItem ? Color.primary.opacity(0.06) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(lockLastItem)
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.12)) {
                hover.isHovered = hovering
            }
        }
        .accessibilityLabel(item.title)
        .accessibilityValue(isVisible ? "已显示" : "已隐藏")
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
        (baseOffset(isOn: initialIsOn) + softDelta(dx)) >= 0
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
        withAnimation(.spring(response: 0.22, dampingFraction: 0.72)) {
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
        withAnimation(.spring(response: 0.30, dampingFraction: 0.76)) {
            dragTranslationX = nil
            dragBaseIsOn = nil
            isPressed = false
            if didChangeValue {
                isMorphing = true
                commitValue()
            }
        }
        if didChangeValue {
            scheduleSettle(delayMilliseconds: 260)
        } else if isMorphing {
            scheduleSettle(delayMilliseconds: 150)
        }
    }

    func cancelInteraction() {
        withAnimation(.spring(response: 0.26, dampingFraction: 0.78)) {
            dragTranslationX = nil
            dragBaseIsOn = nil
            isPressed = false
        }
        if isMorphing {
            scheduleSettle(delayMilliseconds: 120)
        }
    }

    func triggerMorph() {
        withAnimation(.spring(response: 0.24, dampingFraction: 0.74)) {
            isMorphing = true
        }
        scheduleSettle(delayMilliseconds: 260)
    }

    private func scheduleSettle(delayMilliseconds: Int) {
        settleTask?.cancel()
        settleTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMilliseconds))
            guard !Task.isCancelled, let self else { return }
            withAnimation(.spring(response: 0.26, dampingFraction: 0.78)) {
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
        .animation(state.isActivelyDragging ? nil : .spring(response: 0.30, dampingFraction: 0.76), value: isOn)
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
            .animation(.spring(response: 0.18, dampingFraction: 0.72), value: configuration.isPressed)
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
            withAnimation(.easeOut(duration: 0.12)) {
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

private struct ControlFeatureRow: View {
    let switchID: String
    let symbol: String
    let tint: Color
    let title: String
    let detail: String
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
            }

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
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.primary.opacity(0.88))
                .frame(width: 46, height: 46)
                .modifier(InteractiveCircleGlassModifier(tint: adaptiveTint))
                .contentShape(Circle())
        }
        .buttonStyle(PressScaleButtonStyle(scale: 0.93))
        .help(helpText)
    }
}

private struct InteractiveCircleGlassModifier: ViewModifier {
    let tint: Color

    func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            content.glassEffect(.clear.tint(tint).interactive(), in: Circle())
        } else {
            content.background(Circle().fill(Color.primary.opacity(0.08)))
        }
        #else
        content.background(Circle().fill(Color.primary.opacity(0.08)))
        #endif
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
