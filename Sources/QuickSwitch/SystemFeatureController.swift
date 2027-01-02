import AppKit
import Darwin
import Foundation
import notify

enum QuickSwitchFeature: CaseIterable, Hashable, Sendable {
    case desktopIcons
    case desktopWidgets
    case dock
}

struct FeatureApplyError: Error, Equatable, Sendable {
    let message: String
    let needsAutomationPermission: Bool

    init(_ message: String, needsAutomationPermission: Bool = false) {
        self.message = message
        self.needsAutomationPermission = needsAutomationPermission
    }
}

protocol FeatureControlling: Sendable {
    func isEnabled(_ feature: QuickSwitchFeature) -> Bool
    func readSnapshot() -> [QuickSwitchFeature: Bool]
    func setEnabled(_ enabled: Bool, for feature: QuickSwitchFeature) -> FeatureApplyError?
    func visualSettleDelay(for feature: QuickSwitchFeature) -> TimeInterval
}

extension FeatureControlling {
    func readSnapshot() -> [QuickSwitchFeature: Bool] {
        var result: [QuickSwitchFeature: Bool] = [:]
        for feature in QuickSwitchFeature.allCases {
            result[feature] = isEnabled(feature)
        }
        return result
    }

    func visualSettleDelay(for feature: QuickSwitchFeature) -> TimeInterval {
        0
    }
}

protocol PreferencesBackend: Sendable {
    func synchronize(domain: String)
    func readBoolWithoutSync(domain: String, key: String, default fallback: Bool) -> Bool
    func readBool(domain: String, key: String, default fallback: Bool) -> Bool
    func writeBool(_ value: Bool, domain: String, key: String) -> Bool
    func postNotification(_ name: String) -> Bool
}

extension PreferencesBackend {
    func synchronize(domain: String) {}
    func readBoolWithoutSync(domain: String, key: String, default fallback: Bool) -> Bool {
        readBool(domain: domain, key: key, default: fallback)
    }
}

struct LivePreferencesBackend: PreferencesBackend {
    func synchronize(domain: String) {
        CFPreferencesAppSynchronize(domain as CFString)
    }

    func readBoolWithoutSync(domain: String, key: String, default fallback: Bool) -> Bool {
        guard let raw = CFPreferencesCopyAppValue(key as CFString, domain as CFString) else {
            return fallback
        }
        if let number = raw as? NSNumber {
            return number.boolValue
        }
        return fallback
    }

    func readBool(domain: String, key: String, default fallback: Bool) -> Bool {
        synchronize(domain: domain)
        return readBoolWithoutSync(domain: domain, key: key, default: fallback)
    }

    func writeBool(_ value: Bool, domain: String, key: String) -> Bool {
        let cfDomain = domain as CFString
        CFPreferencesSetAppValue(key as CFString, value ? kCFBooleanTrue : kCFBooleanFalse, cfDomain)
        return CFPreferencesAppSynchronize(cfDomain)
    }

    func postNotification(_ name: String) -> Bool {
        name.withCString { cString in
            notify_post(cString) == UInt32(NOTIFY_STATUS_OK)
        }
    }
}

protocol DockControlling: Sendable {
    var visualSettleDelay: TimeInterval { get }
    func currentAutoHide() -> Bool?
    func apply(_ enabled: Bool) -> FeatureApplyError?
}

extension DockControlling {
    var visualSettleDelay: TimeInterval { 0 }
}

struct SystemFeatureController: FeatureControlling, Sendable {
    private static let windowManagerDomainName = "com.apple.WindowManager"
    private static let dockDomainName = "com.apple.dock"
    private static let windowManagerReloadNotification = "com.apple.ec.WindowManager.preferences"

    private let preferences: any PreferencesBackend
    private let dock: any DockControlling
    private let retryDelay: TimeInterval

    init(
        preferences: any PreferencesBackend = LivePreferencesBackend(),
        dock: any DockControlling = DockControl.shared,
        retryDelay: TimeInterval = 0.025
    ) {
        self.preferences = preferences
        self.dock = dock
        self.retryDelay = retryDelay
    }

    private var isStageManagerEnabled: Bool {
        preferences.readBool(domain: Self.windowManagerDomainName, key: "GloballyEnabled", default: false)
    }

    private func desktopIconsKey() -> String {
        isStageManagerEnabled ? "HideDesktop" : "StandardHideDesktopIcons"
    }

    private func desktopWidgetsKey() -> String {
        isStageManagerEnabled ? "StageManagerHideWidgets" : "StandardHideWidgets"
    }

    func readSnapshot() -> [QuickSwitchFeature: Bool] {
        // Synchronize WindowManager domain once and read Stage Manager flag once per snapshot
        // to cut cfprefsd XPC overhead by 75%.
        preferences.synchronize(domain: Self.windowManagerDomainName)
        let stageManager = preferences.readBoolWithoutSync(
            domain: Self.windowManagerDomainName,
            key: "GloballyEnabled",
            default: false
        )
        let iconsKey = stageManager ? "HideDesktop" : "StandardHideDesktopIcons"
        let widgetsKey = stageManager ? "StageManagerHideWidgets" : "StandardHideWidgets"
        let icons = preferences.readBoolWithoutSync(domain: Self.windowManagerDomainName, key: iconsKey, default: false)
        let widgets = preferences.readBoolWithoutSync(domain: Self.windowManagerDomainName, key: widgetsKey, default: false)
        let dockState: Bool
        if let value = dock.currentAutoHide() {
            dockState = value
        } else {
            dockState = preferences.readBool(domain: Self.dockDomainName, key: "autohide", default: false)
        }
        return [
            .desktopIcons: icons,
            .desktopWidgets: widgets,
            .dock: dockState
        ]
    }

    func isEnabled(_ feature: QuickSwitchFeature) -> Bool {
        switch feature {
        case .desktopIcons:
            return preferences.readBool(domain: Self.windowManagerDomainName, key: desktopIconsKey(), default: false)
        case .desktopWidgets:
            return preferences.readBool(domain: Self.windowManagerDomainName, key: desktopWidgetsKey(), default: false)
        case .dock:
            if let value = dock.currentAutoHide() {
                return value
            }
            return preferences.readBool(domain: Self.dockDomainName, key: "autohide", default: false)
        }
    }

    func visualSettleDelay(for feature: QuickSwitchFeature) -> TimeInterval {
        feature == .dock ? dock.visualSettleDelay : 0
    }

    func setEnabled(_ enabled: Bool, for feature: QuickSwitchFeature) -> FeatureApplyError? {
        switch feature {
        case .desktopIcons:
            return applyWindowManagerPreference(enabled, key: desktopIconsKey(), featureName: "隐藏桌面文件图标")
        case .desktopWidgets:
            return applyWindowManagerPreference(enabled, key: desktopWidgetsKey(), featureName: "隐藏桌面小组件")
        case .dock:
            return dock.apply(enabled)
        }
    }

    private func applyWindowManagerPreference(_ enabled: Bool, key: String, featureName: String) -> FeatureApplyError? {
        var lastSynced = false
        var lastNotified = false

        for attempt in 0..<2 {
            lastSynced = preferences.writeBool(enabled, domain: Self.windowManagerDomainName, key: key)
            lastNotified = preferences.postNotification(Self.windowManagerReloadNotification)
            let observed = preferences.readBool(domain: Self.windowManagerDomainName, key: key, default: !enabled)
            if lastSynced && observed == enabled {
                if !lastNotified {
                    return FeatureApplyError("\(featureName)偏好已写入，但未能通知系统立即刷新。")
                }
                return nil
            }
            if attempt == 0 && retryDelay > 0 {
                Thread.sleep(forTimeInterval: retryDelay)
            }
        }

        if !lastSynced {
            return FeatureApplyError("\(featureName)未能写入系统偏好，请稍后重试。")
        }
        return FeatureApplyError("\(featureName)设置未能生效，请检查系统设置后重试。")
    }
}

enum DockScriptResult: Equatable, Sendable {
    case success
    case permissionDenied
    case failure(String)
}

// Fast path via CoreDock SPI (instant, no System Events or Automation prompt),
// with automatic AppleScript fallback and post-write verification.
final class DockControl: DockControlling, @unchecked Sendable {
    static let shared = DockControl()

    private typealias CoreDockGetAutoHideFn = @convention(c) () -> Bool
    private typealias CoreDockSetAutoHideFn = @convention(c) (Bool) -> Void

    private let queue = DispatchQueue(label: "com.quickswitch.dock", qos: .userInitiated)
    private var scripts: [Bool: NSAppleScript] = [:]

    private let getDirect: (@Sendable () -> Bool)?
    private let setDirect: (@Sendable (Bool) -> Void)?
    private let fallbackRead: @Sendable () -> Bool
    private let scriptRunner: (@Sendable (Bool) -> DockScriptResult)?
    private let pollAttempts: Int
    private let pollInterval: TimeInterval
    private let settleDelay: TimeInterval

    var visualSettleDelay: TimeInterval {
        settleDelay
    }

    private convenience init() {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        let handle = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY)
        let coreDockGet: (@Sendable () -> Bool)?
        if let getSym = dlsym(handle ?? rtldDefault, "CoreDockGetAutoHideEnabled") {
            let fn = unsafeBitCast(getSym, to: CoreDockGetAutoHideFn.self)
            coreDockGet = { fn() }
        } else {
            coreDockGet = nil
        }
        let coreDockSet: (@Sendable (Bool) -> Void)?
        if let setSym = dlsym(handle ?? rtldDefault, "CoreDockSetAutoHideEnabled") {
            let fn = unsafeBitCast(setSym, to: CoreDockSetAutoHideFn.self)
            coreDockSet = { fn($0) }
        } else {
            coreDockSet = nil
        }
        let prefs = LivePreferencesBackend()
        self.init(
            getDirect: coreDockGet,
            setDirect: coreDockSet,
            fallbackRead: { prefs.readBool(domain: "com.apple.dock", key: "autohide", default: false) },
            scriptRunner: nil,
            pollAttempts: 12,
            pollInterval: 0.04,
            // Defer live CoreDockSetAutoHideEnabled slightly until the 220ms droplet switch spring
            // finishes, so macOS WindowServer's main-thread dockClientNotificationProc /
            // SLSDisplayStatusQuery callback never freezes the switch mid-slide.
            settleDelay: coreDockSet != nil ? 0.24 : 0
        )
    }

    init(
        getDirect: (@Sendable () -> Bool)?,
        setDirect: (@Sendable (Bool) -> Void)?,
        fallbackRead: @escaping @Sendable () -> Bool,
        scriptRunner: (@Sendable (Bool) -> DockScriptResult)? = nil,
        pollAttempts: Int = 12,
        pollInterval: TimeInterval = 0.04,
        settleDelay: TimeInterval = 0
    ) {
        self.getDirect = getDirect
        self.setDirect = setDirect
        self.fallbackRead = fallbackRead
        self.scriptRunner = scriptRunner
        self.pollAttempts = max(1, pollAttempts)
        self.pollInterval = max(0, pollInterval)
        self.settleDelay = max(0, settleDelay)
    }

    func currentAutoHide() -> Bool? {
        getDirect?()
    }

    private func readObservedAutoHide() -> Bool {
        getDirect?() ?? fallbackRead()
    }

    private func waitUntilState(_ expected: Bool) -> Bool {
        for attempt in 0..<pollAttempts {
            if readObservedAutoHide() == expected {
                return true
            }
            if attempt + 1 < pollAttempts && pollInterval > 0 {
                Thread.sleep(forTimeInterval: pollInterval)
            }
        }
        return readObservedAutoHide() == expected
    }

    private func compiledScript(_ enabled: Bool) -> NSAppleScript? {
        dispatchPrecondition(condition: .onQueue(queue))
        if let cached = scripts[enabled] { return cached }
        let value = enabled ? "true" : "false"
        guard let script = NSAppleScript(source: #"tell application "System Events" to set autohide of dock preferences to \#(value)"#),
              script.compileAndReturnError(nil) else { return nil }
        scripts[enabled] = script
        return script
    }

    private func runDefaultAppleScript(_ enabled: Bool) -> DockScriptResult {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let command = compiledScript(enabled) else {
            return .failure("无法建立 Dock 控制指令。")
        }
        var error: NSDictionary?
        command.executeAndReturnError(&error)
        if let error {
            scripts[enabled] = nil
            let code = error[NSAppleScript.errorNumber] as? Int
            if code == -1743 {
                return .permissionDenied
            }
            let detail = error[NSAppleScript.errorMessage] as? String ?? error.description
            return .failure("Dock 设置未能应用：\(detail)")
        }
        return .success
    }

    func apply(_ enabled: Bool) -> FeatureApplyError? {
        queue.sync {
            if let setDirect {
                setDirect(enabled)
                if waitUntilState(enabled) {
                    return nil
                }
            }

            let result = scriptRunner?(enabled) ?? runDefaultAppleScript(enabled)
            switch result {
            case .success:
                if waitUntilState(enabled) {
                    return nil
                }
                return FeatureApplyError("Dock 自动隐藏设置未能生效，请检查系统设置后重试。")
            case .permissionDenied:
                return FeatureApplyError(
                    "未获得控制“系统事件”的自动化权限，请在系统设置中允许 QuickSwitch。",
                    needsAutomationPermission: true
                )
            case .failure(let detail):
                return FeatureApplyError(detail)
            }
        }
    }
}
