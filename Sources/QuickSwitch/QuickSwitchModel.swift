import Foundation
import ServiceManagement
import SwiftUI

@MainActor
final class QuickSwitchModel: ObservableObject {
    @Published private var states: [QuickSwitchFeature: Bool] = [:]
    @Published private var pendingFeatures: Set<QuickSwitchFeature> = []
    @Published private(set) var launchAtLogin: Bool
    @Published var statusMessage: String?

    @Published private(set) var sleepDisabled: Bool?
    @Published private(set) var changingSleep = false
    @Published private(set) var sleepError: String?

    @Published private(set) var hasSleepRule = SleepControl.installed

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
        case false: return hasSleepRule ? "同时禁用闲置睡眠" : "首次开启需管理员授权，之后免密"
        case nil: return "无法读取系统睡眠状态"
        }
    }

    private let controller = SystemFeatureController()
    private let loginItem = SMAppService.mainApp

    init() {
        launchAtLogin = loginItem.status == .enabled
        refresh()
    }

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
        hasSleepRule = SleepControl.installed
        sleepDisabled = SleepControl.read()
        for feature in QuickSwitchFeature.allCases {
            if !pendingFeatures.contains(feature) {
                states[feature] = controller.isEnabled(feature)
            }
        }
        launchAtLogin = loginItem.status == .enabled
    }

    private func set(_ enabled: Bool, for feature: QuickSwitchFeature) {
        guard !pendingFeatures.contains(feature) else { return }
        guard controller.isEnabled(feature) != enabled else {
            refresh()
            return
        }
        // Update the switch immediately; the system call runs away from the UI thread.
        states[feature] = enabled
        pendingFeatures.insert(feature)
        statusMessage = nil
        let featureController = controller
        Task {
            let error = await Task.detached(priority: .userInitiated) {
                featureController.setEnabled(enabled, for: feature)
            }.value
            pendingFeatures.remove(feature)
            statusMessage = error
            // Re-read the OS value after the operation and roll the switch back on failure.
            states[feature] = controller.isEnabled(feature)
        }
    }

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
}
