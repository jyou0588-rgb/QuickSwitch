import AppKit
import Foundation

enum QuickSwitchFeature: CaseIterable, Hashable, Sendable {
    case desktopIcons
    case desktopWidgets
    case dock
}

struct SystemFeatureController: Sendable {
    func isEnabled(_ feature: QuickSwitchFeature) -> Bool {
        switch feature {
        case .desktopIcons:
            return readBool(domain: "com.apple.WindowManager", key: "StandardHideDesktopIcons", default: false)
        case .desktopWidgets:
            return readBool(domain: "com.apple.WindowManager", key: "StandardHideWidgets", default: false)
        case .dock:
            return readBool(domain: "com.apple.dock", key: "autohide", default: false)
        }
    }

    func setEnabled(_ enabled: Bool, for feature: QuickSwitchFeature) -> String? {
        switch feature {
        case .desktopIcons:
            writeBool(enabled, domain: "com.apple.WindowManager", key: "StandardHideDesktopIcons")
            postPreferenceReload("com.apple.ec.WindowManager.preferences")
            return nil
        case .desktopWidgets:
            writeBool(enabled, domain: "com.apple.WindowManager", key: "StandardHideWidgets")
            postPreferenceReload("com.apple.ec.WindowManager.preferences")
            return nil
        case .dock:
            return DockControl.shared.apply(enabled)
        }
    }

    private func readBool(domain: String, key: String, default fallback: Bool) -> Bool {
        guard let value = UserDefaults(suiteName: domain)?.object(forKey: key) as? NSNumber else {
            return fallback
        }
        return value.boolValue
    }

    private func writeBool(_ value: Bool, domain: String, key: String) {
        let defaults = UserDefaults(suiteName: domain)
        defaults?.set(value, forKey: key)
        defaults?.synchronize()
    }

    private func postPreferenceReload(_ notification: String) {
        // The owning macOS component reloads its preferences in place from this notification.
        // Avoid restarting Dock so other apps' window presentation is preserved.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/notifyutil")
        process.arguments = ["-p", notification]
        try? process.run()
    }

}

// Serialize AppleScript access, including preparation and retries.
final class DockControl: @unchecked Sendable {
    static let shared = DockControl()
    private let queue = DispatchQueue(label: "com.quickswitch.dock", qos: .userInitiated)
    private var scripts: [Bool: NSAppleScript] = [:]

    @MainActor
    func prepare() {
        let id = "com.apple.systemevents"
        if NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty,
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.addsToRecentItems = false
            NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in }
        }
        queue.async {
            _ = self.script(true)
            _ = self.script(false)
        }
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

    func apply(_ enabled: Bool) -> String? {
        queue.sync {
            guard let command = script(enabled) else { return "无法建立 Dock 控制指令。" }
            var error: NSDictionary?
            command.executeAndReturnError(&error)
            if let error {
                scripts[enabled] = nil
                let detail = error[NSAppleScript.errorMessage] as? String ?? error.description
                return "Dock 设置未能应用：\(detail)"
            }
            return nil
        }
    }
}
