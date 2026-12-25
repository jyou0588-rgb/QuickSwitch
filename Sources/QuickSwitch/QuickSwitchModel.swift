import AppKit
import Foundation
import ServiceManagement
import SwiftUI

enum KeepAwakeDuration: String, CaseIterable, Identifiable {
    case indefinite = "不限时"
    case minutes30 = "30 分钟"
    case hour1 = "1 小时"
    case hours2 = "2 小时"

    var id: String { rawValue }

    var seconds: TimeInterval? {
        switch self {
        case .indefinite: return nil
        case .minutes30: return 30 * 60
        case .hour1: return 60 * 60
        case .hours2: return 2 * 60 * 60
        }
    }
}

@MainActor
final class QuickSwitchModel: ObservableObject {
    @Published private var states: [QuickSwitchFeature: Bool] = [:]
    @Published private var pendingFeatures: Set<QuickSwitchFeature> = []

    @Published private(set) var launchAtLogin: Bool = false
    @Published private(set) var launchAtLoginRequiresApproval: Bool = false

    @Published var statusMessage: String?
    @Published var automationNeedsPermission: Bool = false

    @Published private(set) var sleepDisabled: Bool?
    @Published private(set) var changingSleep = false
    @Published private(set) var sleepError: String?
    @Published private(set) var hasSleepRule = SleepControl.installed

    @Published private(set) var keepAwakeEnabled = false
    @Published var keepAwakeDuration: KeepAwakeDuration = .indefinite
    @Published private(set) var keepAwakeEndDate: Date?

    private let controller = SystemFeatureController()
    private let loginItem = SMAppService.mainApp
    private let keepAwakeController = KeepAwakeController()
    private var keepAwakeTask: Task<Void, Never>?

    init() {
        refresh()
    }

    var isAnySleepPreventionActive: Bool {
        sleepDisabled == true || keepAwakeEnabled
    }

    func onPanelOpen() {
        if !changingSleep {
            sleepError = nil
        }
        if pendingFeatures.isEmpty {
            statusMessage = nil
            automationNeedsPermission = false
        }
        refresh()
    }

    // MARK: - Keep Awake (No Admin Required)

    var keepAwakeBinding: Binding<Bool> {
        Binding(
            get: { self.keepAwakeEnabled },
            set: { self.setKeepAwake($0) }
        )
    }

    func setKeepAwake(_ enabled: Bool) {
        if enabled {
            guard keepAwakeController.start() else {
                statusMessage = "无法创建系统防休眠声明。"
                keepAwakeEnabled = false
                return
            }
            keepAwakeEnabled = true
            scheduleKeepAwakeTimer(for: keepAwakeDuration)
        } else {
            keepAwakeTask?.cancel()
            keepAwakeTask = nil
            keepAwakeEndDate = nil
            keepAwakeController.stop()
            keepAwakeEnabled = false
        }
    }

    func selectKeepAwakeDuration(_ duration: KeepAwakeDuration) {
        keepAwakeDuration = duration
        if keepAwakeEnabled {
            scheduleKeepAwakeTimer(for: duration)
        }
    }

    var keepAwakeDetail: String {
        if !keepAwakeEnabled {
            return "无需权限，退出应用自动恢复"
        }
        if let endDate = keepAwakeEndDate {
            let remaining = max(0, Int(ceil(endDate.timeIntervalSinceNow / 60)))
            if remaining <= 1 {
                return "保持亮屏中 · 不足 1 分钟后恢复"
            }
            return "保持亮屏中 · 剩余约 \(remaining) 分钟"
        }
        return "保持亮屏中 · 退出应用自动恢复"
    }

    private func scheduleKeepAwakeTimer(for duration: KeepAwakeDuration) {
        keepAwakeTask?.cancel()
        keepAwakeTask = nil
        guard let seconds = duration.seconds else {
            keepAwakeEndDate = nil
            return
        }
        keepAwakeEndDate = Date().addingTimeInterval(seconds)
        keepAwakeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self?.setKeepAwake(false)
        }
    }

    // MARK: - Lid-Closed No-Sleep (pmset)

    func revokeSleepRule() {
        guard !changingSleep, hasSleepRule else { return }
        changingSleep = true
        sleepError = nil
        Task {
            sleepError = await Task.detached(priority: .userInitiated) {
                SleepControl.authorize(remove: true)
            }.value
            changingSleep = false
            refresh()
        }
    }

    var sleepBinding: Binding<Bool> {
        Binding(get: { self.sleepDisabled == true }, set: { enabled in
            guard !self.changingSleep, let current = SleepControl.read(), current != enabled else {
                self.refresh()
                return
            }
            self.changingSleep = true
            self.sleepError = nil
            Task {
                self.sleepError = await Task.detached(priority: .userInitiated) {
                    SleepControl.apply(enabled)
                }.value
                self.changingSleep = false
                self.refresh()
            }
        })
    }

    var sleepDetail: String {
        if changingSleep { return "正在更新设置…" }
        switch sleepDisabled {
        case true: return "退出后仍生效，装包前请关闭"
        case false: return hasSleepRule ? "同时禁用合盖与闲置睡眠" : "首次开启需管理员授权，之后免密"
        case nil: return "无法读取系统睡眠状态"
        }
    }

    // MARK: - Desktop & Dock Features

    func binding(for feature: QuickSwitchFeature) -> Binding<Bool> {
        Binding(
            get: { self.states[feature] ?? false },
            set: { self.set($0, for: feature) }
        )
    }

    func isPending(_ feature: QuickSwitchFeature) -> Bool {
        pendingFeatures.contains(feature)
    }

    func refresh() {
        if !changingSleep {
            hasSleepRule = SleepControl.installed
            sleepDisabled = SleepControl.read()
        }
        for feature in QuickSwitchFeature.allCases {
            if !pendingFeatures.contains(feature) {
                states[feature] = controller.isEnabled(feature)
            }
        }
        let loginStatus = loginItem.status
        launchAtLogin = loginStatus == .enabled
        launchAtLoginRequiresApproval = loginStatus == .requiresApproval
    }

    private func set(_ enabled: Bool, for feature: QuickSwitchFeature) {
        guard !pendingFeatures.contains(feature) else { return }
        guard controller.isEnabled(feature) != enabled else {
            refresh()
            return
        }
        states[feature] = enabled
        pendingFeatures.insert(feature)
        statusMessage = nil
        automationNeedsPermission = false
        let featureController = controller
        Task {
            let error = await Task.detached(priority: .userInitiated) {
                featureController.setEnabled(enabled, for: feature)
            }.value
            pendingFeatures.remove(feature)
            statusMessage = error?.message
            automationNeedsPermission = error?.needsAutomationPermission ?? false
            states[feature] = controller.isEnabled(feature)
        }
    }

    // MARK: - Launch at Login & System Settings Helpers

    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try loginItem.register()
            } else {
                try loginItem.unregister()
            }
            statusMessage = nil
        } catch {
            statusMessage = "登录启动设置失败：\(error.localizedDescription)"
        }
        refresh()
    }

    var launchAtLoginBinding: Binding<Bool> {
        Binding(get: { self.launchAtLogin }, set: { self.setLaunchAtLogin($0) })
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func openAutomationSettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") else {
            return
        }
        NSWorkspace.shared.open(url)
    }
}
