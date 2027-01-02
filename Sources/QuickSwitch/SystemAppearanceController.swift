import AppKit
import Combine
import CoreServices
import Darwin
import Foundation

enum AppearanceWriteMode: Equatable, Sendable {
    case userInteractive
    case userInteractiveFixedPolicyOnly
    case backgroundScheduled

    var promptForPermission: Bool {
        switch self {
        case .userInteractive, .userInteractiveFixedPolicyOnly:
            return true
        case .backgroundScheduled:
            return false
        }
    }

    var requiresFixedPolicy: Bool {
        switch self {
        case .userInteractive:
            return false
        case .userInteractiveFixedPolicyOnly, .backgroundScheduled:
            return true
        }
    }
}

enum AppearanceControlError: Error, Equatable, Sendable {
    case permissionDenied
    case timeout
    case verificationFailed
    case policyAutomatic
    case policyUnknown
    case failure(String)

    var message: String {
        switch self {
        case .permissionDenied:
            return "未获准控制系统事件，请在系统设置中允许 QuickSwitch。"
        case .timeout:
            return "切换系统外观超时，请稍后重试。"
        case .verificationFailed:
            return "系统外观设置未能生效，请检查系统设置后重试。"
        case .policyAutomatic:
            return "系统已开启自动外观，定时已暂停。"
        case .policyUnknown:
            return "无法确认系统外观策略，已停止自动切换。"
        case .failure(let detail):
            return detail
        }
    }

    var needsAutomationPermission: Bool {
        self == .permissionDenied
    }

    var needsAppearanceSettings: Bool {
        self == .policyAutomatic
    }
}

enum AppearanceObservationEvent: Equatable, Sendable {
    case appearanceChanged
    case systemWake
    case clockOrTimeZoneChanged
    case calendarDayChanged
}

protocol AppearanceControlling: Sendable {
    var usesDirectFastPath: Bool { get }
    func readSnapshot() -> SystemAppearanceSnapshot
    func ensureAutomationPermission(promptIfNeeded: Bool) -> AppearanceControlError?
    func setAppearance(_ target: SystemAppearance, mode: AppearanceWriteMode) -> AppearanceControlError?
    func setAppearance(
        _ target: SystemAppearance,
        mode: AppearanceWriteMode,
        isCancelled: @escaping @Sendable () -> Bool
    ) -> AppearanceControlError?
    @MainActor func observeChanges(_ handler: @escaping @MainActor (AppearanceObservationEvent) -> Void) -> AnyCancellable
}

extension AppearanceControlling {
    var usesDirectFastPath: Bool { false }

    func setAppearance(
        _ target: SystemAppearance,
        mode: AppearanceWriteMode,
        isCancelled: @escaping @Sendable () -> Bool
    ) -> AppearanceControlError? {
        if isCancelled() {
            return nil
        }
        return setAppearance(target, mode: mode)
    }

    @MainActor
    func observeChanges(_ handler: @escaping @MainActor (AppearanceObservationEvent) -> Void) -> AnyCancellable {
        AnyCancellable {}
    }
}

enum AppearanceScriptResult: Equatable, Sendable {
    case success
    case permissionDenied
    case timeout
    case failure(String)
}

enum AutomationPermissionStatus: Equatable, Sendable {
    case granted
    case denied
    case needsPrompt
    case targetNotRunning
    case unknown
}

/// Fast path via SkyLight SPI (direct WindowServer call, instant readback, zero System Events IPC lag),
/// with automatic GlobalPreferences + cached System Events AppleScript fallback and post-write verification.
final class SystemAppearanceController: AppearanceControlling, @unchecked Sendable {
    static let shared = SystemAppearanceController()

    private typealias SLSGetAppearanceThemeLegacyFn = @convention(c) () -> Bool
    private typealias SLSSetAppearanceThemeLegacyFn = @convention(c) (Bool) -> Void
    private typealias SLSGetAppearanceThemeSwitchesAutomaticallyFn = @convention(c) () -> Bool

    private static let systemEventsBundleID = "com.apple.systemevents"
    private static let appearanceThemeChangedNotification = Notification.Name("AppleInterfaceThemeChangedNotification")

    private let queue = DispatchQueue(label: "com.quickswitch.appearance", qos: .userInteractive)
    private let lock = NSLock()
    private var cachedAppKitAppearance: SystemAppearance?
    private var hasLocalAppearanceOverride = false
    private var cachedScripts: [String: NSAppleScript] = [:]

    private let getDirectDark: (@Sendable () -> Bool)?
    private let getDirectAutomatic: (@Sendable () -> Bool)?
    private let setDirectDark: (@Sendable (Bool) -> Void)?

    private let readGlobalDomain: @Sendable () -> [String: Any]?
    private let permissionChecker: @Sendable (Bool) -> AutomationPermissionStatus
    private let launchSystemEvents: @Sendable () -> Bool
    private let scriptExecutor: (@Sendable (String) -> AppearanceScriptResult)?
    private let pollAttempts: Int
    private let pollInterval: TimeInterval

    private convenience init() {
        let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
        let directGet: (@Sendable () -> Bool)?
        if let sym = dlsym(handle, "SLSGetAppearanceThemeLegacy") {
            let fn = unsafeBitCast(sym, to: SLSGetAppearanceThemeLegacyFn.self)
            directGet = { fn() }
        } else {
            directGet = nil
        }
        let directAuto: (@Sendable () -> Bool)?
        if let sym = dlsym(handle, "SLSGetAppearanceThemeSwitchesAutomatically") {
            let fn = unsafeBitCast(sym, to: SLSGetAppearanceThemeSwitchesAutomaticallyFn.self)
            directAuto = { fn() }
        } else {
            directAuto = nil
        }
        let directSet: (@Sendable (Bool) -> Void)?
        if let sym = dlsym(handle, "SLSSetAppearanceThemeLegacy") {
            let fn = unsafeBitCast(sym, to: SLSSetAppearanceThemeLegacyFn.self)
            directSet = { fn($0) }
        } else {
            directSet = nil
        }

        self.init(
            getDirectDark: directGet,
            getDirectAutomatic: directAuto,
            setDirectDark: directSet,
            readGlobalDomain: {
                CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
                return UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)
            },
            permissionChecker: { promptIfNeeded in
                Self.checkSystemEventsPermission(promptIfNeeded: promptIfNeeded)
            },
            launchSystemEvents: {
                Self.launchSystemEventsInBackground()
            },
            scriptExecutor: nil,
            pollAttempts: 16,
            pollInterval: 0.03
        )
    }

    init(
        getDirectDark: (@Sendable () -> Bool)? = nil,
        getDirectAutomatic: (@Sendable () -> Bool)? = nil,
        setDirectDark: (@Sendable (Bool) -> Void)? = nil,
        readGlobalDomain: @escaping @Sendable () -> [String: Any]?,
        permissionChecker: @escaping @Sendable (Bool) -> AutomationPermissionStatus,
        launchSystemEvents: @escaping @Sendable () -> Bool = { false },
        scriptExecutor: (@Sendable (String) -> AppearanceScriptResult)? = nil,
        pollAttempts: Int = 16,
        pollInterval: TimeInterval = 0.03
    ) {
        self.getDirectDark = getDirectDark
        self.getDirectAutomatic = getDirectAutomatic
        self.setDirectDark = setDirectDark
        self.readGlobalDomain = readGlobalDomain
        self.permissionChecker = permissionChecker
        self.launchSystemEvents = launchSystemEvents
        self.scriptExecutor = scriptExecutor
        self.pollAttempts = max(1, pollAttempts)
        self.pollInterval = max(0, pollInterval)
    }

    var usesDirectFastPath: Bool {
        hasDirectFastPath
    }

    private var hasDirectFastPath: Bool {
        getDirectDark != nil && setDirectDark != nil
    }

    /// Reads the live AppKit effective appearance on the main actor when NSApp has no local override.
    @MainActor
    func syncAppKitAppearanceCache() {
        guard let app = NSApp else { return }
        let overridden = app.appearance != nil
        let resolved: SystemAppearance?
        if overridden {
            resolved = nil
        } else {
            let match = app.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
            if match == .darkAqua {
                resolved = .dark
            } else if match == .aqua {
                resolved = .light
            } else {
                resolved = nil
            }
        }
        lock.lock()
        hasLocalAppearanceOverride = overridden
        cachedAppKitAppearance = resolved
        lock.unlock()
    }

    func readSnapshot() -> SystemAppearanceSnapshot {
        // Fast path: direct SkyLight query (microseconds, zero cfprefsd XPC allocation).
        if let getDirectDark {
            let appearance: SystemAppearance = getDirectDark() ? .dark : .light
            let policy: SystemAppearancePolicy
            if let getDirectAutomatic {
                policy = getDirectAutomatic() ? .automatic : .fixed
            } else {
                policy = readGlobalPreferences().0
            }
            return SystemAppearanceSnapshot(appearance: appearance, policy: policy)
        }

        // Fallback path: GlobalPreferences + AppKit effective appearance cache.
        let (policy, prefsAppearance) = readGlobalPreferences()
        if Thread.isMainThread {
            MainActor.assumeIsolated {
                self.syncAppKitAppearanceCache()
            }
        }

        lock.lock()
        let appKitAppearance = hasLocalAppearanceOverride ? nil : cachedAppKitAppearance
        lock.unlock()

        let resolvedAppearance = prefsAppearance ?? appKitAppearance
        return SystemAppearanceSnapshot(appearance: resolvedAppearance, policy: policy)
    }

    func ensureAutomationPermission(promptIfNeeded: Bool) -> AppearanceControlError? {
        // When direct SkyLight fast path is available, System Events automation is unnecessary.
        if hasDirectFastPath {
            return nil
        }
        return queue.sync {
            ensureAutomationPermissionOnQueue(promptIfNeeded: promptIfNeeded)
        }
    }

    func setAppearance(_ target: SystemAppearance, mode: AppearanceWriteMode) -> AppearanceControlError? {
        setAppearance(target, mode: mode, isCancelled: { false })
    }

    func setAppearance(
        _ target: SystemAppearance,
        mode: AppearanceWriteMode,
        isCancelled: @escaping @Sendable () -> Bool
    ) -> AppearanceControlError? {
        queue.sync {
            if isCancelled() {
                return nil
            }

            func checkBeforeWrite(allowShortCircuit: Bool) -> (alreadyMatched: Bool, error: AppearanceControlError?) {
                let current = readSnapshot()
                if mode.requiresFixedPolicy {
                    switch current.policy {
                    case .automatic:
                        return (false, .policyAutomatic)
                    case .unknown:
                        return (false, .policyUnknown)
                    case .fixed:
                        if allowShortCircuit && current.appearance == target {
                            return (true, nil)
                        }
                    }
                } else if allowShortCircuit, current.policy != .automatic, current.appearance == target {
                    return (true, nil)
                }
                return (false, nil)
            }

            // 1. Re-verify policy right before executing any write that forbids overriding Automatic.
            let initialCheck = checkBeforeWrite(allowShortCircuit: mode.requiresFixedPolicy)
            if let error = initialCheck.error {
                return error
            }
            if initialCheck.alreadyMatched {
                return nil
            }

            if isCancelled() {
                return nil
            }

            // 2. Fast path: direct SkyLight SPI only when BOTH direct read and direct write symbols exist.
            if hasDirectFastPath, let setDirectDark {
                setDirectDark(target == .dark)
                if waitUntilObservedAppearance(target, maxAttempts: 4, interval: 0.015) {
                    return nil
                }
                if isCancelled() {
                    return nil
                }
                // Re-check once more before falling back to System Events in case the system just settled
                // or switched into Automatic policy during the brief wait.
                let postDirectCheck = checkBeforeWrite(allowShortCircuit: true)
                if let error = postDirectCheck.error {
                    return error
                }
                if postDirectCheck.alreadyMatched {
                    return nil
                }
            }

            if isCancelled() {
                return nil
            }

            // 3. Automatic fallback: System Events AppleScript with TCC check and bounded verification.
            if let permErr = ensureAutomationPermissionOnQueue(
                promptIfNeeded: mode.promptForPermission,
                isCancelled: isCancelled
            ) {
                return permErr
            }

            if isCancelled() {
                return nil
            }

            // 4. Re-verify policy and current appearance AFTER waiting for Automation permission and
            // immediately BEFORE executing System Events AppleScript.
            let preScriptCheck = checkBeforeWrite(allowShortCircuit: true)
            if let error = preScriptCheck.error {
                return error
            }
            if preScriptCheck.alreadyMatched {
                return nil
            }

            if isCancelled() {
                return nil
            }

            let boolLiteral = target == .dark ? "true" : "false"
            let timeoutSeconds = mode.promptForPermission ? 15 : 6
            let source = """
            with timeout of \(timeoutSeconds) seconds
                tell application "System Events" to set dark mode of appearance preferences to \(boolLiteral)
            end timeout
            """

            let result = scriptExecutor?(source) ?? executeAppleScriptOnQueue(source)
            switch result {
            case .success:
                if waitUntilObservedAppearance(target, maxAttempts: pollAttempts, interval: pollInterval) {
                    return nil
                }
                return .verificationFailed
            case .permissionDenied:
                return .permissionDenied
            case .timeout:
                return .timeout
            case .failure(let detail):
                return .failure(detail)
            }
        }
    }

    @MainActor
    func observeChanges(_ handler: @escaping @MainActor (AppearanceObservationEvent) -> Void) -> AnyCancellable {
        syncAppKitAppearanceCache()
        var tokens = Set<AnyCancellable>()

        if let app = NSApp {
            app.publisher(for: \.effectiveAppearance, options: [.new])
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in
                    self?.syncAppKitAppearanceCache()
                    handler(.appearanceChanged)
                }
                .store(in: &tokens)
        }

        DistributedNotificationCenter.default()
            .publisher(for: Self.appearanceThemeChangedNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.syncAppKitAppearanceCache()
                handler(.appearanceChanged)
            }
            .store(in: &tokens)

        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.syncAppKitAppearanceCache()
                handler(.systemWake)
            }
            .store(in: &tokens)

        NotificationCenter.default
            .publisher(for: .NSSystemClockDidChange)
            .receive(on: DispatchQueue.main)
            .sink { _ in
                handler(.clockOrTimeZoneChanged)
            }
            .store(in: &tokens)

        NotificationCenter.default
            .publisher(for: .NSSystemTimeZoneDidChange)
            .receive(on: DispatchQueue.main)
            .sink { _ in
                handler(.clockOrTimeZoneChanged)
            }
            .store(in: &tokens)

        NotificationCenter.default
            .publisher(for: .NSCalendarDayChanged)
            .receive(on: DispatchQueue.main)
            .sink { _ in
                handler(.calendarDayChanged)
            }
            .store(in: &tokens)

        return AnyCancellable {
            tokens.removeAll()
        }
    }

    // MARK: - Private Helpers

    private func readGlobalPreferences() -> (SystemAppearancePolicy, SystemAppearance?) {
        guard let global = readGlobalDomain(), !global.isEmpty else {
            return (.unknown, nil)
        }
        let isAutomatic = (global["AppleInterfaceStyleSwitchesAutomatically"] as? NSNumber)?.boolValue == true
        let policy: SystemAppearancePolicy = isAutomatic ? .automatic : .fixed
        let style = global["AppleInterfaceStyle"] as? String
        let appearance: SystemAppearance = (style?.caseInsensitiveCompare("Dark") == .orderedSame) ? .dark : .light
        return (policy, appearance)
    }

    private func ensureAutomationPermissionOnQueue(
        promptIfNeeded: Bool,
        isCancelled: @Sendable () -> Bool = { false }
    ) -> AppearanceControlError? {
        dispatchPrecondition(condition: .onQueue(queue))

        if isCancelled() {
            return nil
        }

        var status = permissionChecker(false)

        if status == .targetNotRunning {
            if isCancelled() {
                return nil
            }
            if launchSystemEvents() {
                for _ in 0..<15 {
                    if isCancelled() {
                        return nil
                    }
                    Thread.sleep(forTimeInterval: 0.1)
                    status = permissionChecker(false)
                    if status != .targetNotRunning {
                        break
                    }
                }
            }
        }

        if isCancelled() {
            return nil
        }

        switch status {
        case .granted:
            return nil
        case .denied:
            return .permissionDenied
        case .needsPrompt:
            guard promptIfNeeded else {
                return .permissionDenied
            }
            if isCancelled() {
                return nil
            }
            let prompted = permissionChecker(true)
            if isCancelled() {
                return nil
            }
            switch prompted {
            case .granted:
                return nil
            case .denied, .needsPrompt:
                return .permissionDenied
            case .targetNotRunning, .unknown:
                return runReadOnlyPermissionProbeOnQueue()
            }
        case .targetNotRunning, .unknown:
            guard promptIfNeeded else {
                return .permissionDenied
            }
            if isCancelled() {
                return nil
            }
            return runReadOnlyPermissionProbeOnQueue()
        }
    }

    private func runReadOnlyPermissionProbeOnQueue() -> AppearanceControlError? {
        dispatchPrecondition(condition: .onQueue(queue))
        let probeSource = """
        with timeout of 15 seconds
            tell application "System Events" to get dark mode of appearance preferences
        end timeout
        """
        let result = scriptExecutor?(probeSource) ?? executeAppleScriptOnQueue(probeSource)
        switch result {
        case .success:
            return nil
        case .permissionDenied:
            return .permissionDenied
        case .timeout:
            return .timeout
        case .failure(let detail):
            return .failure(detail)
        }
    }

    private func compiledScriptOnQueue(_ source: String) -> NSAppleScript? {
        dispatchPrecondition(condition: .onQueue(queue))
        if let cached = cachedScripts[source] {
            return cached
        }
        guard let script = NSAppleScript(source: source),
              script.compileAndReturnError(nil) else {
            return nil
        }
        cachedScripts[source] = script
        return script
    }

    private func executeAppleScriptOnQueue(_ source: String) -> AppearanceScriptResult {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let script = compiledScriptOnQueue(source) else {
            return .failure("无法建立系统外观控制指令。")
        }
        var error: NSDictionary?
        _ = script.executeAndReturnError(&error)
        if let error {
            cachedScripts.removeValue(forKey: source)
            let code = error[NSAppleScript.errorNumber] as? Int
            if code == -1743 {
                return .permissionDenied
            }
            if code == -1712 {
                return .timeout
            }
            let detail = error[NSAppleScript.errorMessage] as? String ?? error.description
            return .failure("系统外观未能应用：\(detail)")
        }
        return .success
    }

    private func waitUntilObservedAppearance(
        _ expected: SystemAppearance,
        maxAttempts: Int,
        interval: TimeInterval
    ) -> Bool {
        let attempts = max(1, maxAttempts)
        for attempt in 0..<attempts {
            if readSnapshot().appearance == expected {
                return true
            }
            if attempt + 1 < attempts && interval > 0 {
                Thread.sleep(forTimeInterval: interval)
            }
        }
        return readSnapshot().appearance == expected
    }

    private static func checkSystemEventsPermission(promptIfNeeded: Bool) -> AutomationPermissionStatus {
        guard let data = systemEventsBundleID.data(using: .utf8) else { return .unknown }
        var desc = AEAddressDesc()
        let createStatus = data.withUnsafeBytes { raw in
            AECreateDesc(typeApplicationBundleID, raw.baseAddress, raw.count, &desc)
        }
        guard createStatus == noErr else { return .unknown }
        defer { AEDisposeDesc(&desc) }

        let status = AEDeterminePermissionToAutomateTarget(
            &desc,
            typeWildCard,
            typeWildCard,
            promptIfNeeded
        )
        switch status {
        case noErr:
            return .granted
        case OSStatus(errAEEventNotPermitted): // -1743
            return .denied
        case OSStatus(errAEEventWouldRequireUserConsent): // -1744
            return .needsPrompt
        case OSStatus(procNotFound): // -600
            return .targetNotRunning
        default:
            return .unknown
        }
    }

    private static func launchSystemEventsInBackground() -> Bool {
        let appURL = URL(fileURLWithPath: "/System/Library/CoreServices/System Events.app")
        guard FileManager.default.fileExists(atPath: appURL.path) else { return false }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        config.hides = true
        config.addsToRecentItems = false

        let semaphore = DispatchSemaphore(value: 0)
        final class LaunchBox: @unchecked Sendable {
            var succeeded = false
        }
        let box = LaunchBox()
        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { app, error in
            box.succeeded = (app != nil && error == nil)
            semaphore.signal()
        }
        _ = semaphore.wait(timeout: .now() + 2.0)
        return box.succeeded
    }
}
