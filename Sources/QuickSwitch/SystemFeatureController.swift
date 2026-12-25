import AppKit
import Darwin
import Foundation
import notify

enum QuickSwitchFeature: CaseIterable, Hashable, Sendable {
    case desktopIcons
    case desktopWidgets
    case dock
}

struct SystemFeatureController: Sendable {
    private static let windowManagerDomain = "com.apple.WindowManager" as CFString
    private static let dockDomain = "com.apple.dock" as CFString

    private var isStageManagerEnabled: Bool {
        readBool(domain: Self.windowManagerDomain, key: "GloballyEnabled", default: false)
    }

    private func desktopIconsKey() -> String {
        isStageManagerEnabled ? "HideDesktop" : "StandardHideDesktopIcons"
    }

    private func desktopWidgetsKey() -> String {
        isStageManagerEnabled ? "StageManagerHideWidgets" : "StandardHideWidgets"
    }

    func isEnabled(_ feature: QuickSwitchFeature) -> Bool {
        switch feature {
        case .desktopIcons:
            return readBool(domain: Self.windowManagerDomain, key: desktopIconsKey(), default: false)
        case .desktopWidgets:
            return readBool(domain: Self.windowManagerDomain, key: desktopWidgetsKey(), default: false)
        case .dock:
            if let value = DockControl.shared.currentAutoHide() {
                return value
            }
            return readBool(domain: Self.dockDomain, key: "autohide", default: false)
        }
    }

    func setEnabled(_ enabled: Bool, for feature: QuickSwitchFeature) -> FeatureApplyError? {
        switch feature {
        case .desktopIcons:
            writeBool(enabled, domain: Self.windowManagerDomain, key: desktopIconsKey())
            postPreferenceReload("com.apple.ec.WindowManager.preferences")
            return nil
        case .desktopWidgets:
            writeBool(enabled, domain: Self.windowManagerDomain, key: desktopWidgetsKey())
            postPreferenceReload("com.apple.ec.WindowManager.preferences")
            return nil
        case .dock:
            return DockControl.shared.apply(enabled)
        }
    }

    private func readBool(domain: CFString, key: String, default fallback: Bool) -> Bool {
        CFPreferencesAppSynchronize(domain)
        guard let raw = CFPreferencesCopyAppValue(key as CFString, domain) else {
            return fallback
        }
        if let number = raw as? NSNumber {
            return number.boolValue
        }
        return fallback
    }

    private func writeBool(_ value: Bool, domain: CFString, key: String) {
        CFPreferencesSetAppValue(key as CFString, value ? kCFBooleanTrue : kCFBooleanFalse, domain)
        CFPreferencesAppSynchronize(domain)
    }

    private func postPreferenceReload(_ notification: String) {
        // Post in-process via Darwin notify API: zero subprocess overhead and no Dock/Finder restart.
        notification.withCString { cString in
            _ = notify_post(cString)
        }
    }
}

struct FeatureApplyError: Error, Sendable {
    let message: String
    let needsAutomationPermission: Bool

    init(_ message: String, needsAutomationPermission: Bool = false) {
        self.message = message
        self.needsAutomationPermission = needsAutomationPermission
    }
}

// Fast path via CoreDock SPI (instant, no System Events or Automation prompt),
// with automatic AppleScript fallback if CoreDock symbols are unavailable.
final class DockControl: @unchecked Sendable {
    static let shared = DockControl()

    private typealias CoreDockGetAutoHideFn = @convention(c) () -> Bool
    private typealias CoreDockSetAutoHideFn = @convention(c) (Bool) -> Void

    private let queue = DispatchQueue(label: "com.quickswitch.dock", qos: .userInitiated)
    private var scripts: [Bool: NSAppleScript] = [:]

    private let coreDockGet: CoreDockGetAutoHideFn?
    private let coreDockSet: CoreDockSetAutoHideFn?

    private init() {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        let handle = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_LAZY)
        if let getSym = dlsym(handle ?? rtldDefault, "CoreDockGetAutoHideEnabled") {
            coreDockGet = unsafeBitCast(getSym, to: CoreDockGetAutoHideFn.self)
        } else {
            coreDockGet = nil
        }
        if let setSym = dlsym(handle ?? rtldDefault, "CoreDockSetAutoHideEnabled") {
            coreDockSet = unsafeBitCast(setSym, to: CoreDockSetAutoHideFn.self)
        } else {
            coreDockSet = nil
        }
    }

    func currentAutoHide() -> Bool? {
        coreDockGet?()
    }

    private func script(_ enabled: Bool) -> NSAppleScript? {
        dispatchPrecondition(condition: .onQueue(queue))
        if let cached = scripts[enabled] { return cached }
        let value = enabled ? "true" : "false"
        guard let script = NSAppleScript(source: #"tell application "System Events" to set autohide of dock preferences to \#(value)"#),
              script.compileAndReturnError(nil) else { return nil }
        scripts[enabled] = script
        return script
    }

    func apply(_ enabled: Bool) -> FeatureApplyError? {
        if let coreDockSet {
            coreDockSet(enabled)
            return nil
        }
        return queue.sync {
            guard let command = script(enabled) else {
                return FeatureApplyError("无法建立 Dock 控制指令。")
            }
            var error: NSDictionary?
            command.executeAndReturnError(&error)
            if let error {
                scripts[enabled] = nil
                let code = error[NSAppleScript.errorNumber] as? Int
                if code == -1743 {
                    return FeatureApplyError(
                        "未获得控制“系统事件”的自动化权限，请在系统设置中允许 QuickSwitch。",
                        needsAutomationPermission: true
                    )
                }
                let detail = error[NSAppleScript.errorMessage] as? String ?? error.description
                return FeatureApplyError("Dock 设置未能应用：\(detail)")
            }
            return nil
        }
    }
}
