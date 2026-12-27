import AppKit
import CoreAudio
import Foundation
import ServiceManagement
import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "通用"
    case appearance = "外观"
    case display = "功能显示"

    var id: String { rawValue }

    var symbolName: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .appearance: return "sparkles"
        case .display: return "checklist"
        }
    }
}

enum GlassPreset: String, CaseIterable, Identifiable {
    case ultraClear = "超通透"
    case balanced = "均衡"
    case highVisibility = "高可视"

    var id: String { rawValue }

    var opacity: Double {
        switch self {
        case .ultraClear: return 0.15
        case .balanced: return 0.35
        case .highVisibility: return 0.55
        }
    }
}

enum PanelItem: String, CaseIterable, Identifiable {
    case desktopIcons
    case desktopWidgets
    case dock
    case keepAwake
    case lidSleep
    case soundControl

    var id: String { rawValue }

    var title: String {
        switch self {
        case .desktopIcons: return "隐藏桌面文件图标"
        case .desktopWidgets: return "隐藏桌面小组件"
        case .dock: return "Dock 自动隐藏"
        case .keepAwake: return "保持亮屏唤醒"
        case .lidSleep: return "合盖不休眠"
        case .soundControl: return "声音与分应用音量"
        }
    }

    var group: String {
        switch self {
        case .desktopIcons, .desktopWidgets, .dock: return "桌面与 Dock"
        case .keepAwake, .lidSleep: return "电源与休眠"
        case .soundControl: return "声音控制"
        }
    }
}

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

struct PanelError: Equatable, Sendable {
    let message: String
    let isWarning: Bool
    let needsAutomationPermission: Bool
    let needsAudioCapturePermission: Bool

    init(
        _ message: String,
        isWarning: Bool = false,
        needsAutomationPermission: Bool = false,
        needsAudioCapturePermission: Bool = false
    ) {
        self.message = message
        self.isWarning = isWarning
        self.needsAutomationPermission = needsAutomationPermission
        self.needsAudioCapturePermission = needsAudioCapturePermission
    }
}

struct AppAudioRowState: Identifiable, Equatable {
    let app: AudioAppDescriptor
    var volume: Double
    var isMuted: Bool
    var lastNonZeroVolume: Double

    var id: String { app.id }
    var isAdjusted: Bool { isMuted || volume < 0.995 }
}

protocol LoginItemControlling: Sendable {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

struct LiveLoginItemControl: LoginItemControlling {
    var status: SMAppService.Status { SMAppService.mainApp.status }
    func register() throws { try SMAppService.mainApp.register() }
    func unregister() throws { try SMAppService.mainApp.unregister() }
}

@MainActor
final class QuickSwitchModel: ObservableObject {
    private static let hiddenItemsDefaultsKey = "QuickSwitch.hiddenPanelItems"
    private static let glassOpacityDefaultsKey = "QuickSwitch.glassTintOpacity"
    static let defaultGlassOpacity: Double = 0.55

    @Published var showingSettings = false
    @Published var selectedSettingsTab: SettingsTab = .general
    @Published var showingOutputDevices = false
    @Published private(set) var hiddenItems: Set<PanelItem> = []
    @Published var glassTintOpacity: Double = defaultGlassOpacity {
        didSet {
            let clamped = AudioThresholds.clampUnit(glassTintOpacity, fallback: Self.defaultGlassOpacity)
            if !glassTintOpacity.isFinite || clamped != glassTintOpacity {
                glassTintOpacity = clamped
                return
            }
            scheduleGlassOpacitySave(clamped)
        }
    }

    var isDefaultGlassOpacity: Bool {
        abs(glassTintOpacity - Self.defaultGlassOpacity) < 0.005
    }

    @Published private var states: [QuickSwitchFeature: Bool] = [:]
    @Published private var inFlightFeatures: Set<QuickSwitchFeature> = []

    @Published private(set) var launchAtLogin: Bool = false
    @Published private(set) var launchAtLoginRequiresApproval: Bool = false

    @Published private(set) var featureError: PanelError?
    @Published private(set) var sleepError: PanelError?
    @Published private(set) var loginItemError: PanelError?
    @Published private(set) var audioError: PanelError?

    @Published private(set) var sleepDisabled: Bool?
    @Published private(set) var changingSleep = false
    @Published private(set) var hasSleepRule: Bool = false

    @Published private(set) var keepAwakeEnabled = false
    @Published var keepAwakeDuration: KeepAwakeDuration = .indefinite
    @Published private(set) var keepAwakeEndDate: Date?
    @Published private(set) var keepAwakeRemainingMinutes: Int?

    // MARK: - Sound Control State (Plan A + C)

    @Published private(set) var outputDevices: [AudioOutputDevice] = []
    @Published private(set) var defaultOutputDeviceID: AudioDeviceID?
    @Published private(set) var outputVolume: Double = 1.0
    @Published private(set) var outputMuted: Bool = false
    @Published private(set) var canControlOutputVolume: Bool = true

    @Published private(set) var alertVolume: Double = 1.0
    @Published private(set) var hasInputDevice: Bool = false
    @Published private(set) var inputDeviceName: String?
    @Published private(set) var inputMutePending = false
    @Published private(set) var inputMuted: Bool = false
    @Published private(set) var canMuteInput: Bool = false
    @Published private(set) var inputMuteUsesSoftwareGain: Bool = false

    @Published private(set) var audioAppRows: [AppAudioRowState] = []
    @Published private(set) var supportsPerAppVolume: Bool = false

    private let controller: any FeatureControlling
    private let sleepControl: any SleepControlling
    private let loginItem: any LoginItemControlling
    private let keepAwakeController: any KeepAwakeControlling
    private let audioControl: any AudioControlling
    private let userDefaults: UserDefaults

    private var desiredFeatureStates: [QuickSwitchFeature: Bool] = [:]
    private var keepAwakeTask: Task<Void, Never>?
    private var keepAwakeTimerID: UUID?
    private var opacitySaveTask: Task<Void, Never>?
    private var pendingOpacityToSave: Double?
    private var refreshTaskInFlight: Task<Void, Never>?

    // Audio coalescing & anti-bounce state
    private var isShutDown = false
    private var needsFollowUpRefresh = false
    private var inputGeneration = 0
    private var inputDeviceKey: String?
    private var lastOutputByDevice: [String: Double] = [:]
    private var outputKey: String {
        currentOutputDevice?.uid ?? "id:\(defaultOutputDeviceID ?? 0)"
    }
    private struct PendingOutputIntent: Sendable {
        var volume: Float?
        var muted: Bool?
    }
    private var outputDragAnchorByDevice: [String: Double] = [:]
    private var lastOutputSetTimestamp: TimeInterval = 0
    private var isDraggingOutputSlider = false

    private var lastAlertNonZeroVolume: Double = 0.75
    private var alertDragAnchorVolume: Double?
    private var lastAlertSetTimestamp: TimeInterval = 0
    private var isDraggingAlertSlider = false

    private var pendingOutputIntent: PendingOutputIntent?
    private var outputVolumeInFlight = false
    private var outputVolumeHoldUntil: TimeInterval = 0

    private var pendingAlertVolume: Float?
    private var alertVolumeInFlight = false
    private var alertVolumeHoldUntil: TimeInterval = 0

    private var appSettingsByID: [String: (volume: Double, muted: Bool, lastNonZero: Double)] = [:]
    private var appDragAnchorByID: [String: Double] = [:]
    private var lastAppSetTimestampByID: [String: TimeInterval] = [:]
    private var draggingAppSliderIDs: Set<String> = []
    private var pendingAppAudioWrites: [String: (app: AudioAppDescriptor, volume: Float, muted: Bool)] = [:]
    private var inFlightAppAudioIDs: Set<String> = []
    private var appIconCache: [String: NSImage] = [:]
    private var audioChangeDebounceTask: Task<Void, Never>?

    private var isPanelOpen = false
    private var featureErrorPresented = false
    private var sleepErrorPresented = false
    private var loginItemErrorPresented = false
    private var audioErrorPresented = false

    init(
        controller: any FeatureControlling = SystemFeatureController(),
        sleepControl: any SleepControlling = LiveSleepControl(),
        loginItem: any LoginItemControlling = LiveLoginItemControl(),
        keepAwakeController: any KeepAwakeControlling = KeepAwakeController(),
        audioControl: any AudioControlling = SystemAudioController(),
        userDefaults: UserDefaults = .standard
    ) {
        self.controller = controller
        self.sleepControl = sleepControl
        self.loginItem = loginItem
        self.keepAwakeController = keepAwakeController
        self.audioControl = audioControl
        self.userDefaults = userDefaults

        let saved = userDefaults.stringArray(forKey: Self.hiddenItemsDefaultsKey) ?? []
        var loadedHidden = Set(saved.compactMap(PanelItem.init(rawValue:)))
        if loadedHidden.count >= PanelItem.allCases.count {
            loadedHidden.removeAll()
            userDefaults.removeObject(forKey: Self.hiddenItemsDefaultsKey)
        }
        hiddenItems = loadedHidden

        if userDefaults.object(forKey: Self.glassOpacityDefaultsKey) != nil {
            let savedOpacity = userDefaults.double(forKey: Self.glassOpacityDefaultsKey)
            glassTintOpacity = AudioThresholds.clampUnit(savedOpacity, fallback: Self.defaultGlassOpacity)
            opacitySaveTask?.cancel()
            opacitySaveTask = nil
            pendingOpacityToSave = nil
        }

        hasSleepRule = sleepControl.installed
        audioControl.onSystemAudioChanged = { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleAudioRefreshFromHardwareEvent()
            }
        }
        refresh()
    }

    private func scheduleAudioRefreshFromHardwareEvent() {
        guard isPanelOpen else { return }
        audioChangeDebounceTask?.cancel()
        audioChangeDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(140))
            guard !Task.isCancelled, let self, self.isPanelOpen else { return }
            self.refreshAsync()
        }
    }

    private func scheduleGlassOpacitySave(_ value: Double) {
        pendingOpacityToSave = value
        opacitySaveTask?.cancel()
        opacitySaveTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled, let self else { return }
            self.flushPendingPreferences()
        }
    }

    func flushPendingPreferences() {
        opacitySaveTask?.cancel()
        opacitySaveTask = nil
        if let value = pendingOpacityToSave {
            pendingOpacityToSave = nil
            userDefaults.set(value, forKey: Self.glassOpacityDefaultsKey)
        }
    }

    func resetGlassOpacity() {
        glassTintOpacity = Self.defaultGlassOpacity
    }

    var isAnySleepPreventionActive: Bool {
        sleepDisabled == true || keepAwakeEnabled
    }

    func onPanelOpen() {
        isPanelOpen = true
        showingSettings = false
        showingOutputDevices = false

        if featureError != nil {
            if featureErrorPresented && inFlightFeatures.isEmpty {
                featureError = nil
                featureErrorPresented = false
            } else {
                featureErrorPresented = true
            }
        }
        if sleepError != nil {
            if sleepErrorPresented && !changingSleep {
                sleepError = nil
                sleepErrorPresented = false
            } else {
                sleepErrorPresented = true
            }
        }
        if loginItemError != nil {
            if loginItemErrorPresented {
                loginItemError = nil
                loginItemErrorPresented = false
            } else {
                loginItemErrorPresented = true
            }
        }
        if audioError != nil {
            if audioErrorPresented && inFlightAppAudioIDs.isEmpty && !inputMutePending && !outputVolumeInFlight && !alertVolumeInFlight {
                audioError = nil
                audioErrorPresented = false
            } else {
                audioErrorPresented = true
            }
        }

        updateKeepAwakeRemainingMinutes()
        refreshAsync()
    }

    func onPanelClose() {
        isPanelOpen = false
        showingOutputDevices = false
        audioChangeDebounceTask?.cancel()
        audioChangeDebounceTask = nil
        flushPendingPreferences()
    }

    func shutdown() {
        isShutDown = true
        desiredFeatureStates.removeAll()
        pendingAppAudioWrites.removeAll()
        pendingOutputIntent = nil
        pendingAlertVolume = nil
        needsFollowUpRefresh = false
        flushPendingPreferences()
        audioChangeDebounceTask?.cancel()
        audioChangeDebounceTask = nil
        refreshTaskInFlight?.cancel()
        refreshTaskInFlight = nil
        keepAwakeTask?.cancel()
        keepAwakeTask = nil
        keepAwakeTimerID = nil
        keepAwakeEndDate = nil
        keepAwakeRemainingMinutes = nil
        keepAwakeController.stop()
        keepAwakeEnabled = false
        audioControl.onSystemAudioChanged = nil
        audioControl.shutdownAudio()
        appSettingsByID.removeAll()
        appDragAnchorByID.removeAll()
        lastAppSetTimestampByID.removeAll()
        draggingAppSliderIDs.removeAll()
    }

    func dismissFeatureError() {
        featureError = nil
        featureErrorPresented = false
    }

    func dismissSleepError() {
        sleepError = nil
        sleepErrorPresented = false
    }

    func dismissLoginItemError() {
        loginItemError = nil
        loginItemErrorPresented = false
    }

    func dismissAudioError() {
        audioError = nil
        audioErrorPresented = false
    }

    private func recordFeatureError(_ error: PanelError?) {
        featureError = error
        featureErrorPresented = (error != nil) && isPanelOpen
    }

    private func recordSleepError(_ message: String?) {
        guard let message else {
            sleepError = nil
            sleepErrorPresented = false
            return
        }
        sleepError = PanelError(message, isWarning: message == "已取消授权。")
        sleepErrorPresented = isPanelOpen
    }

    private func recordLoginItemError(_ message: String?) {
        guard let message else {
            loginItemError = nil
            loginItemErrorPresented = false
            return
        }
        loginItemError = PanelError(message)
        loginItemErrorPresented = isPanelOpen
    }

    private func recordAudioError(_ error: AudioControlError?) {
        guard let error else {
            audioError = nil
            audioErrorPresented = false
            return
        }
        audioError = PanelError(
            error.message,
            isWarning: false,
            needsAutomationPermission: false,
            needsAudioCapturePermission: error.needsAudioCapturePermission
        )
        audioErrorPresented = isPanelOpen
    }

    // MARK: - Panel Visibility Settings

    func isVisible(_ item: PanelItem) -> Bool {
        !hiddenItems.contains(item)
    }

    var hasVisibleDesktopSection: Bool {
        isVisible(.desktopIcons) || isVisible(.desktopWidgets) || isVisible(.dock)
    }

    var hasVisiblePowerSection: Bool {
        isVisible(.keepAwake) || isVisible(.lidSleep)
    }

    var hasVisibleSoundSection: Bool {
        isVisible(.soundControl)
    }

    var visibleItemCount: Int {
        PanelItem.allCases.count - hiddenItems.count
    }

    func visibilityBinding(for item: PanelItem) -> Binding<Bool> {
        Binding(
            get: { !self.hiddenItems.contains(item) },
            set: { visible in
                self.setItemVisible(visible, for: item)
            }
        )
    }

    func setItemVisible(_ visible: Bool, for item: PanelItem) {
        if visible {
            hiddenItems.remove(item)
        } else {
            guard visibleItemCount > 1 else { return }
            hiddenItems.insert(item)
        }
        userDefaults.set(hiddenItems.map(\.rawValue), forKey: Self.hiddenItemsDefaultsKey)
    }

    func resetVisibleItems() {
        hiddenItems.removeAll()
        userDefaults.removeObject(forKey: Self.hiddenItemsDefaultsKey)
    }

    func isItemCurrentlyActive(_ item: PanelItem) -> Bool {
        switch item {
        case .desktopIcons: return states[.desktopIcons] == true
        case .desktopWidgets: return states[.desktopWidgets] == true
        case .dock: return states[.dock] == true
        case .keepAwake: return keepAwakeEnabled
        case .lidSleep: return sleepDisabled == true
        case .soundControl: return outputMuted || inputMuted || hasAdjustedApps
        }
    }

    // MARK: - Sound Control Actions (Plan A + C)

    var currentOutputDevice: AudioOutputDevice? {
        outputDevices.first(where: { $0.id == defaultOutputDeviceID }) ?? outputDevices.first(where: { $0.isDefault })
    }

    var hasAdjustedApps: Bool {
        audioAppRows.contains(where: { $0.isAdjusted })
    }

    var outputVolumeBinding: Binding<Double> {
        Binding(
            get: { self.outputMuted ? 0.0 : self.outputVolume },
            set: { self.setOutputVolume($0) }
        )
    }

    var alertVolumeBinding: Binding<Double> {
        Binding(
            get: { self.alertVolume },
            set: { self.setAlertVolume($0) }
        )
    }

    func setOutputSliderEditing(_ editing: Bool) {
        guard !isShutDown else { return }
        let key = outputKey
        let cutoff = AudioThresholds.outputMuteCutoffDouble
        isDraggingOutputSlider = editing
        if editing {
            if !outputMuted && outputVolume >= cutoff {
                outputDragAnchorByDevice[key] = outputVolume
            } else if let remembered = lastOutputByDevice[key], remembered >= cutoff {
                outputDragAnchorByDevice[key] = remembered
            }
        } else {
            if outputVolume >= cutoff {
                lastOutputByDevice[key] = outputVolume
            } else if let anchor = outputDragAnchorByDevice[key], anchor >= cutoff {
                lastOutputByDevice[key] = anchor
            }
            outputDragAnchorByDevice.removeValue(forKey: key)
        }
    }

    func setAlertSliderEditing(_ editing: Bool) {
        guard !isShutDown else { return }
        let cutoff = AudioThresholds.outputMuteCutoffDouble
        isDraggingAlertSlider = editing
        if editing {
            if alertVolume >= cutoff {
                alertDragAnchorVolume = alertVolume
            } else if lastAlertNonZeroVolume >= cutoff {
                alertDragAnchorVolume = lastAlertNonZeroVolume
            }
        } else {
            if alertVolume >= cutoff {
                lastAlertNonZeroVolume = alertVolume
            } else if let anchor = alertDragAnchorVolume, anchor >= cutoff {
                lastAlertNonZeroVolume = anchor
            }
            alertDragAnchorVolume = nil
        }
    }

    func setOutputVolume(_ volume: Double) {
        guard !isShutDown else { return }
        let clamped = AudioThresholds.clampUnit(volume, fallback: outputVolume)
        let cutoff = AudioThresholds.outputMuteCutoffDouble
        let effective = clamped < cutoff ? 0.0 : clamped
        let now = CACurrentMediaTime()
        let key = outputKey
        let previousVolume = outputVolume
        let rapidStep = (now - lastOutputSetTimestamp) < 0.25
        lastOutputSetTimestamp = now

        if isDraggingOutputSlider {
            if effective >= cutoff {
                if outputDragAnchorByDevice[key] == nil {
                    outputDragAnchorByDevice[key] = previousVolume >= cutoff ? previousVolume : effective
                }
                lastOutputByDevice[key] = effective
            } else if let anchor = outputDragAnchorByDevice[key], anchor >= cutoff {
                lastOutputByDevice[key] = anchor
            }
        } else {
            if effective >= cutoff {
                if !rapidStep || effective > previousVolume {
                    outputDragAnchorByDevice[key] = effective
                    lastOutputByDevice[key] = effective
                } else {
                    if outputDragAnchorByDevice[key] == nil, previousVolume >= cutoff {
                        outputDragAnchorByDevice[key] = previousVolume
                    }
                    lastOutputByDevice[key] = effective
                }
            } else {
                if rapidStep, let anchor = outputDragAnchorByDevice[key], anchor >= cutoff {
                    lastOutputByDevice[key] = anchor
                } else if previousVolume >= cutoff {
                    lastOutputByDevice[key] = previousVolume
                }
                outputDragAnchorByDevice.removeValue(forKey: key)
            }
        }

        outputVolume = effective
        if effective >= cutoff {
            let needsExplicitUnmute = outputMuted || pendingOutputIntent?.muted == true
            outputMuted = false
            enqueueOutputIntent(volume: Float(effective), muted: needsExplicitUnmute ? false : nil)
        } else {
            // Clear any stale pending unmute when dragging down to 0, while preserving an explicit pending mute.
            if pendingOutputIntent?.muted == false {
                pendingOutputIntent?.muted = nil
            }
            enqueueOutputIntent(volume: 0, muted: nil)
        }
    }

    func toggleOutputMute() {
        guard !isShutDown else { return }
        let cutoff = AudioThresholds.outputMuteCutoffDouble
        if outputVolume < cutoff {
            // Set the destination level before unmuting to avoid an audible jump.
            let restore = lastOutputByDevice[outputKey] ?? 0.5
            let target = restore >= cutoff ? restore : 0.5
            outputDragAnchorByDevice.removeValue(forKey: outputKey)
            outputVolume = target
            outputMuted = false
            lastOutputByDevice[outputKey] = target
            enqueueOutputIntent(volume: Float(target), muted: false)
            return
        }
        lastOutputByDevice[outputKey] = outputVolume
        outputMuted.toggle()
        enqueueOutputIntent(volume: nil, muted: outputMuted)
    }

    private func enqueueOutputIntent(volume: Float?, muted: Bool?) {
        guard !isShutDown else { return }
        var merged = pendingOutputIntent ?? PendingOutputIntent()
        if let volume {
            merged.volume = volume
        }
        if let muted {
            merged.muted = muted
        }
        pendingOutputIntent = merged
        outputVolumeHoldUntil = CACurrentMediaTime() + 0.35
        recordAudioError(nil)
        guard !outputVolumeInFlight else { return }
        outputVolumeInFlight = true
        let service = audioControl
        Task { [weak self] in
            guard let self else { return }
            while !self.isShutDown, let intent = self.pendingOutputIntent {
                self.pendingOutputIntent = nil
                let error = await Task.detached(priority: .userInitiated) { () -> AudioControlError? in
                    if let targetVolume = intent.volume {
                        if let volErr = service.setOutputVolume(targetVolume) {
                            return volErr
                        }
                    }
                    if let targetMuted = intent.muted {
                        // Always honor explicit unmute/mute after setting targetVolume so both
                        // hardware-mute and soft-only backends stay consistent (for soft-only,
                        // setOutputVolume(>= cutoff) already saved targetVolume before setOutputMuted(false)).
                        if let muteErr = service.setOutputMuted(targetMuted) {
                            return muteErr
                        }
                    }
                    return nil
                }.value
                if let error, self.pendingOutputIntent == nil {
                    self.outputVolumeHoldUntil = 0
                    self.recordAudioError(error)
                    self.outputVolumeInFlight = false
                    self.refreshAsync()
                    return
                }
            }
            self.outputVolumeInFlight = false
        }
    }

    func selectOutputDevice(_ device: AudioOutputDevice) {
        guard !isShutDown else { return }
        guard device.id != defaultOutputDeviceID else {
            showingOutputDevices = false
            return
        }
        outputVolumeHoldUntil = 0
        defaultOutputDeviceID = device.id
        showingOutputDevices = false
        recordAudioError(nil)
        let service = audioControl
        Task { [weak self] in
            let err = await Task.detached(priority: .userInitiated) {
                service.setDefaultOutputDevice(device.id)
            }.value
            guard let self, !self.isShutDown else { return }
            if let err {
                self.recordAudioError(err)
            }
            self.refreshAsync()
        }
    }

    func setAlertVolume(_ volume: Double) {
        guard !isShutDown else { return }
        let clamped = AudioThresholds.clampUnit(volume, fallback: alertVolume)
        let cutoff = AudioThresholds.outputMuteCutoffDouble
        let effective = clamped < cutoff ? 0.0 : clamped
        let now = CACurrentMediaTime()
        let previousAlert = alertVolume
        let rapidStep = (now - lastAlertSetTimestamp) < 0.25
        lastAlertSetTimestamp = now

        if isDraggingAlertSlider {
            if effective >= cutoff {
                if alertDragAnchorVolume == nil {
                    alertDragAnchorVolume = previousAlert >= cutoff ? previousAlert : effective
                }
                lastAlertNonZeroVolume = effective
            } else if let anchor = alertDragAnchorVolume, anchor >= cutoff {
                lastAlertNonZeroVolume = anchor
            }
        } else {
            if effective >= cutoff {
                if !rapidStep || effective > previousAlert {
                    alertDragAnchorVolume = effective
                    lastAlertNonZeroVolume = effective
                } else {
                    if alertDragAnchorVolume == nil, previousAlert >= cutoff {
                        alertDragAnchorVolume = previousAlert
                    }
                    lastAlertNonZeroVolume = effective
                }
            } else {
                if rapidStep, let anchor = alertDragAnchorVolume, anchor >= cutoff {
                    lastAlertNonZeroVolume = anchor
                } else if previousAlert >= cutoff {
                    lastAlertNonZeroVolume = previousAlert
                }
                alertDragAnchorVolume = nil
            }
        }

        alertVolume = effective
        alertVolumeHoldUntil = CACurrentMediaTime() + 0.35
        pendingAlertVolume = Float(effective)
        recordAudioError(nil)

        guard !alertVolumeInFlight else { return }
        alertVolumeInFlight = true
        let service = audioControl
        Task { [weak self] in
            guard let self else { return }
            while !self.isShutDown, let target = self.pendingAlertVolume {
                self.pendingAlertVolume = nil
                let err = await Task.detached(priority: .userInitiated) {
                    service.setAlertVolume(target)
                }.value
                if let err, self.pendingAlertVolume == nil {
                    self.alertVolumeHoldUntil = 0
                    self.recordAudioError(err)
                    self.alertVolumeInFlight = false
                    self.refreshAsync()
                    return
                }
            }
            self.alertVolumeInFlight = false
        }
    }

    func toggleAlertMute() {
        guard !isShutDown else { return }
        let cutoff = AudioThresholds.outputMuteCutoffDouble
        if alertVolume >= cutoff {
            lastAlertNonZeroVolume = alertVolume
            alertDragAnchorVolume = nil
            setAlertVolume(0.0)
        } else {
            let restore = lastAlertNonZeroVolume >= cutoff ? lastAlertNonZeroVolume : 0.75
            alertDragAnchorVolume = nil
            setAlertVolume(restore)
        }
    }

    func toggleInputMute() {
        guard canMuteInput, !inputMutePending, !isShutDown else { return }
        let target = !inputMuted
        let expectedDevice = inputDeviceKey
        inputMutePending = true
        inputGeneration += 1
        recordAudioError(nil)
        let service = audioControl
        Task { [weak self] in
            guard let self, !self.isShutDown else { return }
            let (error, snapshot) = await Task.detached(priority: .userInitiated) {
                let error = service.setInputMuted(target, expectedDevice: expectedDevice)
                return (error, service.readSnapshot())
            }.value
            guard !self.isShutDown else { return }
            self.inputGeneration += 1
            self.applyAudioSnapshot(snapshot)
            self.inputMutePending = false

            let inputErr: AudioControlError?
            if let error {
                inputErr = error
            } else if !snapshot.canMuteInput || snapshot.inputMuted != target || snapshot.inputDeviceKey != expectedDevice {
                inputErr = AudioControlError("默认输入设备已变化或增益未生效，请检查麦克风。")
            } else {
                inputErr = nil
            }
            if let inputErr {
                if let reconcileErr = snapshot.lastTapReconcileError {
                    self.recordAudioError(AudioControlError(
                        inputErr.message + "\n" + reconcileErr.message,
                        needsAudioCapturePermission: inputErr.needsAudioCapturePermission || reconcileErr.needsAudioCapturePermission
                    ))
                } else {
                    self.recordAudioError(inputErr)
                }
            }
            if self.needsFollowUpRefresh {
                self.needsFollowUpRefresh = false
                self.refreshAsync()
            }
        }
    }

    func appVolumeBinding(for row: AppAudioRowState) -> Binding<Double> {
        Binding(
            get: {
                if let live = self.audioAppRows.first(where: { $0.id == row.id }) {
                    return live.isMuted ? 0.0 : live.volume
                }
                return row.isMuted ? 0.0 : row.volume
            },
            set: { newValue in
                self.setAppVolume(newValue, for: row.app)
            }
        )
    }

    func setAppSliderEditing(_ editing: Bool, for appID: String) {
        guard !isShutDown else { return }
        let cutoff = AudioThresholds.outputMuteCutoffDouble
        if editing {
            draggingAppSliderIDs.insert(appID)
            if let existing = appSettingsByID[appID] {
                if !existing.muted && existing.volume > cutoff {
                    appDragAnchorByID[appID] = existing.volume
                } else if existing.lastNonZero > cutoff {
                    appDragAnchorByID[appID] = existing.lastNonZero
                }
            } else {
                appDragAnchorByID[appID] = 1.0
            }
        } else {
            draggingAppSliderIDs.remove(appID)
            if var existing = appSettingsByID[appID] {
                if !existing.muted && existing.volume > cutoff {
                    existing.lastNonZero = existing.volume
                    appSettingsByID[appID] = existing
                } else if let anchor = appDragAnchorByID[appID], anchor > cutoff {
                    existing.lastNonZero = anchor
                    appSettingsByID[appID] = existing
                    updateRowInMemory(appID: appID, volume: existing.volume, muted: existing.muted, lastNonZero: anchor)
                }
            }
            appDragAnchorByID.removeValue(forKey: appID)
        }
    }

    func setAppVolume(_ volume: Double, for app: AudioAppDescriptor) {
        guard !isShutDown else { return }
        let existing = appSettingsByID[app.id]
        let previousVol = existing?.volume ?? 1.0
        let clamped = AudioThresholds.clampUnit(volume, fallback: previousVol)
        let isMuted = clamped <= 0.005
        let now = CACurrentMediaTime()
        let rapidStep = (now - (lastAppSetTimestampByID[app.id] ?? 0)) < 0.25
        lastAppSetTimestampByID[app.id] = now

        let lastNonZero: Double
        if draggingAppSliderIDs.contains(app.id) {
            if !isMuted {
                if appDragAnchorByID[app.id] == nil {
                    appDragAnchorByID[app.id] = previousVol > 0.005 ? previousVol : clamped
                }
                lastNonZero = clamped
            } else {
                lastNonZero = appDragAnchorByID[app.id] ?? existing?.lastNonZero ?? 1.0
            }
        } else {
            if !isMuted {
                if !rapidStep || clamped > previousVol {
                    appDragAnchorByID[app.id] = clamped
                } else if appDragAnchorByID[app.id] == nil, previousVol > 0.005 {
                    appDragAnchorByID[app.id] = previousVol
                }
                lastNonZero = clamped
            } else {
                if rapidStep, let anchor = appDragAnchorByID[app.id], anchor > 0.005 {
                    lastNonZero = anchor
                } else if previousVol > 0.005 {
                    lastNonZero = previousVol
                } else {
                    lastNonZero = existing?.lastNonZero ?? 1.0
                }
                appDragAnchorByID.removeValue(forKey: app.id)
            }
        }

        if !isMuted && clamped >= 0.995 {
            appSettingsByID.removeValue(forKey: app.id)
        } else {
            appSettingsByID[app.id] = (volume: clamped, muted: isMuted, lastNonZero: lastNonZero)
        }
        updateRowInMemory(appID: app.id, volume: clamped, muted: isMuted, lastNonZero: lastNonZero)
        recordAudioError(nil)
        enqueueAppAudioWrite(app: app, volume: Float(clamped), muted: isMuted)
    }

    func toggleAppMute(for app: AudioAppDescriptor) {
        guard !isShutDown else { return }
        let existing = appSettingsByID[app.id]
        let currentlyMuted = existing?.muted ?? false
        let currentVol = existing?.volume ?? 1.0
        let lastNonZero = existing?.lastNonZero ?? (currentVol > 0.005 ? currentVol : 1.0)

        if currentlyMuted {
            let restored = lastNonZero
            if restored >= 0.995 {
                appSettingsByID.removeValue(forKey: app.id)
            } else {
                appSettingsByID[app.id] = (volume: restored, muted: false, lastNonZero: restored)
            }
            updateRowInMemory(appID: app.id, volume: restored, muted: false, lastNonZero: restored)
            recordAudioError(nil)
            enqueueAppAudioWrite(app: app, volume: Float(restored), muted: false)
        } else {
            let saved = currentVol > 0.005 ? currentVol : 1.0
            appSettingsByID[app.id] = (volume: saved, muted: true, lastNonZero: saved)
            updateRowInMemory(appID: app.id, volume: saved, muted: true, lastNonZero: saved)
            recordAudioError(nil)
            enqueueAppAudioWrite(app: app, volume: Float(saved), muted: true)
        }
    }

    func resetAllAppVolumes() {
        guard !isShutDown else { return }
        appSettingsByID.removeAll()
        pendingAppAudioWrites.removeAll()
        for idx in audioAppRows.indices {
            audioAppRows[idx].volume = 1.0
            audioAppRows[idx].isMuted = false
            audioAppRows[idx].lastNonZeroVolume = 1.0
        }
        recordAudioError(nil)
        let service = audioControl
        Task { [weak self] in
            await Task.detached(priority: .userInitiated) {
                service.releaseAllAppTaps()
            }.value
            guard let self, !self.isShutDown else { return }
            self.refreshAsync()
        }
    }

    func appIcon(for app: AudioAppDescriptor) -> NSImage {
        if let cached = appIconCache[app.id] {
            return cached
        }
        let icon: NSImage
        if let running = NSRunningApplication(processIdentifier: app.primaryPID), let img = running.icon {
            icon = img
        } else if let bid = app.bundleID,
                  let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
            icon = NSWorkspace.shared.icon(forFile: url.path)
        } else {
            icon = NSImage(systemSymbolName: "app.fill", accessibilityDescription: app.name) ?? NSImage()
        }
        appIconCache[app.id] = icon
        return icon
    }

    private func updateRowInMemory(appID: String, volume: Double, muted: Bool, lastNonZero: Double) {
        if let idx = audioAppRows.firstIndex(where: { $0.id == appID }) {
            audioAppRows[idx].volume = volume
            audioAppRows[idx].isMuted = muted
            audioAppRows[idx].lastNonZeroVolume = lastNonZero
        }
    }

    private func enqueueAppAudioWrite(app: AudioAppDescriptor, volume: Float, muted: Bool) {
        guard !isShutDown else { return }
        pendingAppAudioWrites[app.id] = (app: app, volume: volume, muted: muted)
        guard !inFlightAppAudioIDs.contains(app.id) else { return }
        inFlightAppAudioIDs.insert(app.id)
        let appID = app.id
        let service = audioControl

        Task { [weak self] in
            guard let self else { return }
            while !self.isShutDown, let pending = self.pendingAppAudioWrites.removeValue(forKey: appID) {
                let err = await Task.detached(priority: .userInitiated) {
                    service.setAppVolume(pending.volume, muted: pending.muted, for: pending.app)
                }.value
                if let err {
                    // Roll back UI for this app so it never lies about an un-tapped volume.
                    self.pendingAppAudioWrites.removeValue(forKey: appID)
                    self.appSettingsByID.removeValue(forKey: appID)
                    self.updateRowInMemory(appID: appID, volume: 1.0, muted: false, lastNonZero: 1.0)
                    self.recordAudioError(err)
                    break
                }
            }
            self.inFlightAppAudioIDs.remove(appID)
        }
    }

    private func applyAudioSnapshot(_ audio: SystemAudioSnapshot) {
        let now = CACurrentMediaTime()

        if outputDevices != audio.outputDevices {
            outputDevices = audio.outputDevices
        }
        if defaultOutputDeviceID != audio.defaultOutputDeviceID {
            outputVolumeHoldUntil = 0
            defaultOutputDeviceID = audio.defaultOutputDeviceID
        }
        if canControlOutputVolume != audio.canControlOutputVolume {
            canControlOutputVolume = audio.canControlOutputVolume
        }
        let cutoff = AudioThresholds.outputMuteCutoffDouble
        if !outputVolumeInFlight && now >= outputVolumeHoldUntil {
            let rawVol = Double(audio.outputVolume)
            let newVol = rawVol < cutoff ? 0.0 : rawVol
            if outputVolume != newVol {
                outputVolume = newVol
            }
            if newVol >= cutoff {
                lastOutputByDevice[outputKey] = newVol
            }
            if outputMuted != audio.outputMuted {
                outputMuted = audio.outputMuted
            }
        }
        if !alertVolumeInFlight && now >= alertVolumeHoldUntil {
            let rawAlert = Double(audio.alertVolume)
            let newAlert = rawAlert < cutoff ? 0.0 : rawAlert
            if alertVolume != newAlert {
                alertVolume = newAlert
            }
            if newAlert >= cutoff {
                lastAlertNonZeroVolume = newAlert
            }
        }
        inputDeviceKey = audio.inputDeviceKey
        if hasInputDevice != audio.hasInputDevice {
            hasInputDevice = audio.hasInputDevice
        }
        if inputDeviceName != audio.inputDeviceName {
            inputDeviceName = audio.inputDeviceName
        }
        if canMuteInput != audio.canMuteInput {
            canMuteInput = audio.canMuteInput
        }
        if inputMuteUsesSoftwareGain != audio.inputMuteUsesSoftwareGain {
            inputMuteUsesSoftwareGain = audio.inputMuteUsesSoftwareGain
        }
        if inputMuted != audio.inputMuted {
            inputMuted = audio.inputMuted
        }
        if supportsPerAppVolume != audio.supportsPerAppVolume {
            supportsPerAppVolume = audio.supportsPerAppVolume
        }
        if let reconcileErr = audio.lastTapReconcileError {
            recordAudioError(reconcileErr)
        }

        // Reconcile UI app settings with backend ground truth (for any app not currently in flight),
        // so failed device-switch rebuilds immediately roll back UI to 100% without desync.
        let liveIDs = Set(audio.activeApps.map(\.id))
        for storedID in Array(appSettingsByID.keys)
        where !inFlightAppAudioIDs.contains(storedID) && pendingAppAudioWrites[storedID] == nil {
            if !liveIDs.contains(storedID) {
                appSettingsByID.removeValue(forKey: storedID)
            } else if let applied = audio.appliedAppStates[storedID] {
                let prevLastNonZero = appSettingsByID[storedID]?.lastNonZero ?? 0.75
                let vol = Double(applied.volume)
                appSettingsByID[storedID] = (
                    volume: vol,
                    muted: applied.muted,
                    lastNonZero: vol > 0.005 ? vol : prevLastNonZero
                )
            } else {
                appSettingsByID.removeValue(forKey: storedID)
            }
        }
        for (appliedID, applied) in audio.appliedAppStates
        where liveIDs.contains(appliedID)
            && !inFlightAppAudioIDs.contains(appliedID)
            && pendingAppAudioWrites[appliedID] == nil
            && appSettingsByID[appliedID] == nil {
            let vol = Double(applied.volume)
            appSettingsByID[appliedID] = (volume: vol, muted: applied.muted, lastNonZero: vol > 0.005 ? vol : 0.75)
        }
        for cachedID in Array(appIconCache.keys) where !liveIDs.contains(cachedID) {
            appIconCache.removeValue(forKey: cachedID)
        }

        let nextRows: [AppAudioRowState] = audio.activeApps.map { app in
            if let saved = appSettingsByID[app.id] {
                return AppAudioRowState(
                    app: app,
                    volume: saved.volume,
                    isMuted: saved.muted,
                    lastNonZeroVolume: saved.lastNonZero
                )
            }
            return AppAudioRowState(
                app: app,
                volume: 1.0,
                isMuted: false,
                lastNonZeroVolume: 1.0
            )
        }
        if audioAppRows != nextRows {
            audioAppRows = nextRows
        }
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
                recordFeatureError(PanelError("无法创建系统防休眠声明。"))
                keepAwakeEnabled = false
                return
            }
            if featureError?.message == "无法创建系统防休眠声明。" {
                recordFeatureError(nil)
            }
            keepAwakeEnabled = true
            scheduleKeepAwakeTimer(for: keepAwakeDuration)
        } else {
            keepAwakeTask?.cancel()
            keepAwakeTask = nil
            keepAwakeTimerID = nil
            keepAwakeEndDate = nil
            keepAwakeRemainingMinutes = nil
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
        if let remaining = keepAwakeRemainingMinutes {
            if remaining <= 1 {
                return "保持亮屏中 · 不足 1 分钟后恢复"
            }
            return "保持亮屏中 · 剩余约 \(remaining) 分钟"
        }
        return "保持亮屏中 · 退出应用自动恢复"
    }

    private func updateKeepAwakeRemainingMinutes() {
        guard keepAwakeEnabled, let endDate = keepAwakeEndDate else {
            if keepAwakeRemainingMinutes != nil {
                keepAwakeRemainingMinutes = nil
            }
            return
        }
        let minutes = max(0, Int(ceil(endDate.timeIntervalSinceNow / 60)))
        if keepAwakeRemainingMinutes != minutes {
            keepAwakeRemainingMinutes = minutes
        }
    }

    private func scheduleKeepAwakeTimer(for duration: KeepAwakeDuration) {
        keepAwakeTask?.cancel()
        keepAwakeTask = nil
        keepAwakeTimerID = nil
        guard let seconds = duration.seconds else {
            keepAwakeEndDate = nil
            keepAwakeRemainingMinutes = nil
            return
        }
        let timerID = UUID()
        keepAwakeTimerID = timerID
        keepAwakeEndDate = Date().addingTimeInterval(seconds)
        updateKeepAwakeRemainingMinutes()
        keepAwakeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self, self.keepAwakeTimerID == timerID else { return }
            self.setKeepAwake(false)
        }
    }

    // MARK: - Lid-Closed No-Sleep (pmset)

    var canRevokeSleepRule: Bool {
        !changingSleep && hasSleepRule && sleepDisabled == false
    }

    var needsSleepRecovery: Bool {
        sleepDisabled == true || (hasSleepRule && sleepDisabled == nil)
    }

    func revokeSleepRule() {
        guard !isShutDown, canRevokeSleepRule else { return }
        changingSleep = true
        recordSleepError(nil)
        let service = sleepControl
        Task { [weak self] in
            let error = await Task.detached(priority: .userInitiated) {
                service.revokeRule()
            }.value
            guard let self, !self.isShutDown else { return }
            self.changingSleep = false
            self.recordSleepError(error)
            self.refresh()
        }
    }

    func restoreSleepWithAdmin() {
        guard !isShutDown, !changingSleep else { return }
        changingSleep = true
        recordSleepError(nil)
        let service = sleepControl
        Task { [weak self] in
            let error = await Task.detached(priority: .userInitiated) {
                service.restoreSleepWithAdmin()
            }.value
            guard let self, !self.isShutDown else { return }
            self.changingSleep = false
            self.recordSleepError(error)
            self.refresh()
        }
    }

    var sleepBinding: Binding<Bool> {
        Binding(get: { self.sleepDisabled == true }, set: { enabled in
            self.setSleepDisabled(enabled)
        })
    }

    func setSleepDisabled(_ enabled: Bool) {
        guard !isShutDown, !changingSleep else { return }
        let current = sleepControl.read()
        if let current, current == enabled {
            refresh()
            return
        }
        if current == nil && enabled {
            refresh()
            return
        }
        changingSleep = true
        recordSleepError(nil)
        let service = sleepControl
        Task { [weak self] in
            let error = await Task.detached(priority: .userInitiated) {
                service.apply(enabled)
            }.value
            guard let self, !self.isShutDown else { return }
            self.changingSleep = false
            self.recordSleepError(error)
            self.refresh()
        }
    }

    var sleepDetail: String {
        if changingSleep { return "正在更新设置…" }
        switch sleepDisabled {
        case true: return "退出后仍生效，装包前请关闭"
        case false: return hasSleepRule ? "同时禁用合盖与闲置睡眠" : "首次开启需管理员授权，之后免密"
        case nil: return "无法读取系统睡眠状态"
        }
    }

    // MARK: - Desktop & Dock Features (Latest-Intent Coalescing)

    func binding(for feature: QuickSwitchFeature) -> Binding<Bool> {
        Binding(
            get: { self.states[feature] ?? false },
            set: { self.set($0, for: feature) }
        )
    }

    func isPending(_ feature: QuickSwitchFeature) -> Bool {
        inFlightFeatures.contains(feature)
    }

    private struct RefreshSnapshot: Sendable {
        let hasSleepRule: Bool
        let sleepDisabled: Bool?
        let features: [QuickSwitchFeature: Bool]
        let audio: SystemAudioSnapshot
        let loginEnabled: Bool
        let loginRequiresApproval: Bool
    }

    private func applySnapshot(_ snapshot: RefreshSnapshot) {
        if !changingSleep {
            if hasSleepRule != snapshot.hasSleepRule {
                hasSleepRule = snapshot.hasSleepRule
            }
            if sleepDisabled != snapshot.sleepDisabled {
                sleepDisabled = snapshot.sleepDisabled
            }
        }
        var updatedStates = states
        var statesChanged = false
        for feature in QuickSwitchFeature.allCases {
            if !inFlightFeatures.contains(feature), let value = snapshot.features[feature] {
                if updatedStates[feature] != value {
                    updatedStates[feature] = value
                    statesChanged = true
                }
            }
        }
        if statesChanged {
            states = updatedStates
        }
        applyAudioSnapshot(snapshot.audio)
        if launchAtLogin != snapshot.loginEnabled {
            launchAtLogin = snapshot.loginEnabled
        }
        if launchAtLoginRequiresApproval != snapshot.loginRequiresApproval {
            launchAtLoginRequiresApproval = snapshot.loginRequiresApproval
        }
        updateKeepAwakeRemainingMinutes()
    }

    func refresh() {
        let loginStatus = loginItem.status
        let snapshot = RefreshSnapshot(
            hasSleepRule: sleepControl.installed,
            sleepDisabled: sleepControl.read(),
            features: controller.readSnapshot(),
            audio: audioControl.readSnapshot(),
            loginEnabled: loginStatus == .enabled,
            loginRequiresApproval: loginStatus == .requiresApproval
        )
        applySnapshot(snapshot)
    }

    func refreshAsync() {
        guard !isShutDown else { return }
        if inputMutePending {
            needsFollowUpRefresh = true
            return
        }
        guard refreshTaskInFlight == nil else {
            needsFollowUpRefresh = true
            return
        }
        let generation = inputGeneration
        let featureController = controller
        let sleepService = sleepControl
        let loginService = loginItem
        let audioService = audioControl
        refreshTaskInFlight = Task { [weak self] in
            let snapshot = await Task.detached(priority: .userInitiated) {
                let loginStatus = loginService.status
                return RefreshSnapshot(
                    hasSleepRule: sleepService.installed,
                    sleepDisabled: sleepService.read(),
                    features: featureController.readSnapshot(),
                    audio: audioService.readSnapshot(),
                    loginEnabled: loginStatus == .enabled,
                    loginRequiresApproval: loginStatus == .requiresApproval
                )
            }.value
            guard let self else { return }
            self.refreshTaskInFlight = nil
            guard !Task.isCancelled, !self.isShutDown else { return }
            if generation == self.inputGeneration {
                self.applySnapshot(snapshot)
            } else if let error = snapshot.audio.lastTapReconcileError {
                self.recordAudioError(error)
            }
            if self.inputMutePending {
                self.needsFollowUpRefresh = true
            } else if self.needsFollowUpRefresh || generation != self.inputGeneration {
                self.needsFollowUpRefresh = false
                self.refreshAsync()
            }
        }
    }

    func set(_ enabled: Bool, for feature: QuickSwitchFeature) {
        guard !isShutDown else { return }
        states[feature] = enabled
        desiredFeatureStates[feature] = enabled
        recordFeatureError(nil)

        guard !inFlightFeatures.contains(feature) else { return }
        inFlightFeatures.insert(feature)
        let featureController = controller

        Task { [weak self] in
            guard let self else { return }
            while !self.isShutDown, let target = self.desiredFeatureStates[feature] {
                self.desiredFeatureStates.removeValue(forKey: feature)
                let outcome: (error: FeatureApplyError?, observed: Bool) = await Task.detached(priority: .userInitiated) {
                    if featureController.isEnabled(feature) == target {
                        return (nil, target)
                    }
                    let err = featureController.setEnabled(target, for: feature)
                    return (err, featureController.isEnabled(feature))
                }.value

                guard !self.isShutDown else {
                    self.inFlightFeatures.remove(feature)
                    return
                }

                if let error = outcome.error {
                    self.desiredFeatureStates.removeValue(forKey: feature)
                    self.inFlightFeatures.remove(feature)
                    self.states[feature] = outcome.observed
                    self.recordFeatureError(PanelError(
                        error.message,
                        isWarning: false,
                        needsAutomationPermission: error.needsAutomationPermission
                    ))
                    return
                }

                // If user queued another intent while this write was running, keep draining.
                if self.desiredFeatureStates[feature] == nil {
                    self.states[feature] = outcome.observed
                }
            }
            self.inFlightFeatures.remove(feature)
            guard !self.isShutDown else { return }
            self.states[feature] = featureController.isEnabled(feature)
        }
    }

    // MARK: - Launch at Login & System Settings Helpers

    func setLaunchAtLogin(_ enabled: Bool) {
        guard !isShutDown else { return }
        do {
            if enabled {
                try loginItem.register()
            } else {
                try loginItem.unregister()
            }
            recordLoginItemError(nil)
        } catch {
            recordLoginItemError("登录启动设置失败：\(error.localizedDescription)")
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

    func openAudioCaptureSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture"),
           NSWorkspace.shared.open(url) {
            return
        }
        if let fallback = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(fallback)
        }
    }
}
