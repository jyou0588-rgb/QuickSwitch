import AppKit
import Combine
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
    case darkMode
    case keepAwake
    case lidSleep
    case soundControl

    var id: String { rawValue }

    var title: String {
        switch self {
        case .desktopIcons: return "隐藏桌面文件图标"
        case .desktopWidgets: return "隐藏桌面小组件"
        case .dock: return "Dock 自动隐藏"
        case .darkMode: return "深色模式"
        case .keepAwake: return "保持亮屏唤醒"
        case .lidSleep: return "合盖不休眠"
        case .soundControl: return "声音与分应用音量"
        }
    }

    var group: String {
        switch self {
        case .desktopIcons, .desktopWidgets, .dock, .darkMode: return "桌面与 Dock"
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

enum PanelErrorTag: Equatable, Sendable {
    case appearanceSchedulePaused
    case appearancePolicyConflict
    case appearanceCorrupted
}

struct PanelError: Equatable, Sendable {
    let message: String
    let isWarning: Bool
    let needsAutomationPermission: Bool
    let needsAudioCapturePermission: Bool
    let needsAppearanceSettings: Bool
    let tag: PanelErrorTag?

    init(
        _ message: String,
        isWarning: Bool = false,
        needsAutomationPermission: Bool = false,
        needsAudioCapturePermission: Bool = false,
        needsAppearanceSettings: Bool = false,
        tag: PanelErrorTag? = nil
    ) {
        self.message = message
        self.isWarning = isWarning
        self.needsAutomationPermission = needsAutomationPermission
        self.needsAudioCapturePermission = needsAudioCapturePermission
        self.needsAppearanceSettings = needsAppearanceSettings
        self.tag = tag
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
    private static let lidAutoDisplaySleepDefaultsKey = "QuickSwitch.lidAutoDisplaySleep"
    static let defaultGlassOpacity: Double = 0.55

    @Published var showingSettings = false {
        didSet {
            if showingSettings {
                collapseAudioPickers()
            }
        }
    }
    @Published var selectedSettingsTab: SettingsTab = .general
    @Published var showingOutputDevices = false {
        didSet {
            if showingOutputDevices && showingInputDevices {
                showingInputDevices = false
            }
        }
    }
    @Published var showingInputDevices = false {
        didSet {
            if showingInputDevices {
                if showingOutputDevices {
                    showingOutputDevices = false
                }
            } else if pendingMutedInputSwitchTarget != nil {
                pendingMutedInputSwitchTarget = nil
            }
        }
    }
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
    private var inFlightFeatures: Set<QuickSwitchFeature> = []

    @Published private(set) var launchAtLogin: Bool = false
    @Published private(set) var launchAtLoginRequiresApproval: Bool = false

    @Published private(set) var featureError: PanelError?
    @Published private(set) var sleepError: PanelError?
    @Published private(set) var loginItemError: PanelError?
    @Published private(set) var audioError: PanelError?
    @Published private(set) var appearanceError: PanelError?

    // MARK: - Dark Mode & Custom Schedule State

    @Published private(set) var currentAppearance: SystemAppearance?
    @Published private(set) var appearancePolicy: SystemAppearancePolicy = .unknown
    @Published private(set) var pendingAppearanceTarget: SystemAppearance?
    @Published private(set) var isSwitchingAppearance = false
    @Published private(set) var showSwitchingAppearanceIndicator = false
    @Published private(set) var isRequestingAppearancePermission = false
    @Published private(set) var pendingAutomaticSwitchTarget: SystemAppearance?

    @Published private(set) var appearanceSchedule: AppearanceScheduleConfig = .default
    @Published private(set) var appearanceSchedulePauseReason: AppearanceSchedulePauseReason?
    @Published private(set) var appearanceManualOverride: AppearanceManualOverride?
    @Published private(set) var isEditingAppearanceScheduleDraft = false
    @Published var isMainAppearanceScheduleExpanded = false
    @Published var draftLightTimeMinutes: Int = AppearanceScheduleConfig.defaultLightMinutes
    @Published var draftDarkTimeMinutes: Int = AppearanceScheduleConfig.defaultDarkMinutes
    @Published private(set) var isSavingAppearanceSchedule = false
    @Published private(set) var appearanceScheduleRevision: Int = 0
    @Published private(set) var appearanceScheduleRecentlyDisabled = false
    @Published private(set) var appearanceClockTick: Int = 0

    @Published private(set) var sleepDisabled: Bool?
    @Published private(set) var changingSleep = false {
        didSet {
            // Reject snapshots taken before or during an authorization prompt.
            sleepRevision &+= 1
            if changingSleep { syncLidDisplaySleep() }
        }
    }
    @Published private(set) var hasSleepRule: Bool = false
    @Published private(set) var lidAutoDisplaySleep: Bool = false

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
    @Published private(set) var inputDevices: [AudioInputDevice] = []
    @Published private(set) var defaultInputDeviceID: AudioDeviceID?
    @Published private(set) var defaultInputDeviceUID: String?
    @Published private(set) var inputDeviceEnumerationFailed: Bool = false
    @Published private(set) var defaultInputMissingFromList: Bool = false
    @Published private(set) var hasInputDevice: Bool = false
    @Published private(set) var inputDeviceName: String?
    @Published private(set) var inputMutePending = false
    @Published private(set) var inputSwitchPending = false
    @Published private(set) var pendingInputSwitchTargetUID: String?
    @Published private(set) var pendingMutedInputSwitchTarget: AudioInputDevice?
    @Published private(set) var inputMuted: Bool = false
    @Published private(set) var canMuteInput: Bool = false
    @Published private(set) var inputMuteUsesSoftwareGain: Bool = false

    @Published private(set) var audioAppRows: [AppAudioRowState] = []
    @Published private(set) var supportsPerAppVolume: Bool = false

    private static let lidDisplaySleepFailureMessage = "合盖后未能确认屏幕已熄灭，系统仍保持唤醒。"
    private let controller: any FeatureControlling
    private let sleepControl: any SleepControlling
    private let lidDisplaySleep: LidDisplaySleep?
    private var sleepRevision = 0
    private let loginItem: any LoginItemControlling
    private let keepAwakeController: any KeepAwakeControlling
    private let audioControl: any AudioControlling
    private let appearanceControl: any AppearanceControlling
    private let appearanceTimerScheduler: any AppearanceScheduleTimerScheduling
    private let nowProvider: @Sendable () -> Date
    private let calendarProvider: @Sendable () -> Calendar
    private let localeProvider: @Sendable () -> Locale
    private let userDefaults: UserDefaults

    private enum AppearanceWriteSource: Equatable {
        case manual(allowAutomaticOverride: Bool)
        case scheduleRestore(scheduleVersion: UInt64)
        case scheduleTimer(scheduledFor: Date, scheduleVersion: UInt64)

        var isManual: Bool {
            if case .manual = self { return true }
            return false
        }

        var isScheduledAction: Bool {
            !isManual
        }

        var scheduleVersion: UInt64? {
            switch self {
            case .manual: return nil
            case .scheduleRestore(let version): return version
            case .scheduleTimer(_, let version): return version
            }
        }
    }

    private struct PendingAppearanceIntent {
        let target: SystemAppearance
        let source: AppearanceWriteSource
        let requestID: UInt64
    }

    private final class AppearanceCancelState: @unchecked Sendable {
        private let lock = NSLock()
        private var shutDown = false
        private var scheduleConfigVersion: UInt64 = 0
        private var saveGeneration: UInt64 = 0

        func markShutDown() {
            lock.lock()
            shutDown = true
            scheduleConfigVersion &+= 1
            saveGeneration &+= 1
            lock.unlock()
        }

        func updateScheduleConfigVersion(_ version: UInt64) {
            lock.lock()
            scheduleConfigVersion = version
            lock.unlock()
        }

        func updateSaveGeneration(_ generation: UInt64) {
            lock.lock()
            saveGeneration = generation
            lock.unlock()
        }

        func isShutDown() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return shutDown
        }

        func isSaveCancelled(generation: UInt64) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return shutDown || saveGeneration != generation
        }

        func isScheduledWriteCancelled(version: UInt64) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            return shutDown || scheduleConfigVersion != version
        }
    }

    private let appearanceCancelState = AppearanceCancelState()
    private var appearanceObservation: AnyCancellable?
    private var switchingIndicatorTask: Task<Void, Never>?
    private var appearanceRevision: UInt64 = 0
    private var appearanceRequestID: UInt64 = 0
    private var appearanceScheduleGeneration: UInt64 = 0
    private var appearanceScheduleConfigVersion: UInt64 = 0
    private var appearanceSaveGeneration: UInt64 = 0
    private var pendingAppearanceIntent: PendingAppearanceIntent?
    private var activeAppearanceIntentSource: AppearanceWriteSource?
    private var activeAppearanceIntentTarget: SystemAppearance?
    private var selfWriteSuppression: (target: SystemAppearance, untilUptime: TimeInterval)?
    private var isBootstrappingAppearance = false
    private var appearanceErrorPresented = false

    private var desiredFeatureStates: [QuickSwitchFeature: Bool] = [:]
    private var featureSettleTasks: [QuickSwitchFeature: Task<Void, Never>] = [:]
    private var featureGenerations: [QuickSwitchFeature: UInt64] = [:]
    private var outputAudioGeneration: UInt64 = 0
    private var alertAudioGeneration: UInt64 = 0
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
    private var hasObservedInitialAudioSnapshot = false
    private static let inputEnumerationFailureMessage = "无法读取麦克风列表，请在系统声音设置中检查。"
    private static let externalInputSwitchWarningMessage = "系统已切换输入，请确认静音状态"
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
    private var pendingOutputDeviceSwitch: AudioOutputDevice?
    private var outputSwitchInFlight = false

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
        lidDisplaySystem: LidDisplaySystem? = nil,
        loginItem: any LoginItemControlling = LiveLoginItemControl(),
        keepAwakeController: any KeepAwakeControlling = KeepAwakeController(),
        audioControl: any AudioControlling = SystemAudioController(),
        appearanceControl: any AppearanceControlling = SystemAppearanceController.shared,
        appearanceTimerScheduler: (any AppearanceScheduleTimerScheduling)? = nil,
        nowProvider: @escaping @Sendable () -> Date = { Date() },
        calendarProvider: @escaping @Sendable () -> Calendar = { .autoupdatingCurrent },
        localeProvider: @escaping @Sendable () -> Locale = { .autoupdatingCurrent },
        userDefaults: UserDefaults = .standard
    ) {
        self.controller = controller
        self.sleepControl = sleepControl
        self.lidDisplaySleep = lidDisplaySystem.map { LidDisplaySleep(system: $0, sleepControl: sleepControl) }
        self.loginItem = loginItem
        self.keepAwakeController = keepAwakeController
        self.audioControl = audioControl
        self.appearanceControl = appearanceControl
        self.appearanceTimerScheduler = appearanceTimerScheduler ?? RunLoopAppearanceTimerScheduler()
        self.nowProvider = nowProvider
        self.calendarProvider = calendarProvider
        self.localeProvider = localeProvider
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

        // Default off so closed-lid remote desktop tools are never interrupted unexpectedly.
        lidAutoDisplaySleep = userDefaults.bool(forKey: Self.lidAutoDisplaySleepDefaultsKey)

        let loadedAppearance = AppearanceSchedulePersistence.load(from: userDefaults)
        appearanceSchedule = loadedAppearance.config
        appearanceSchedulePauseReason = loadedAppearance.pauseReason
        appearanceManualOverride = loadedAppearance.override
        appearanceScheduleRevision = loadedAppearance.revision
        draftLightTimeMinutes = loadedAppearance.config.lightTimeMinutes
        draftDarkTimeMinutes = loadedAppearance.config.darkTimeMinutes
        if loadedAppearance.wasCorrupted {
            recordAppearanceError(PanelError(
                "检测到深色模式定时配置损坏，已停用定时计划，请重新设置。",
                tag: .appearanceCorrupted
            ))
        }

        hasSleepRule = sleepControl.installed
        lidDisplaySleep?.onFailure = { [weak self] in
            guard let self, !self.isShutDown, self.sleepError == nil else { return }
            self.recordSleepError(Self.lidDisplaySleepFailureMessage)
        }
        lidDisplaySleep?.onConfirmed = { [weak self] in
            guard let self, !self.isShutDown,
                  self.sleepError?.message == Self.lidDisplaySleepFailureMessage else { return }
            self.recordSleepError(nil)
        }
        lidDisplaySleep?.onExternalSleepRestored = { [weak self] in
            guard let self, !self.isShutDown, !self.changingSleep else { return }
            self.refreshAsync()
        }
        audioControl.onSystemAudioChanged = { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleAudioRefreshFromHardwareEvent()
            }
        }
        let initialAppearance = appearanceControl.readSnapshot()
        currentAppearance = initialAppearance.appearance
        appearancePolicy = initialAppearance.policy
        appearanceObservation = appearanceControl.observeChanges { [weak self] event in
            self?.handleAppearanceObservationEvent(event)
        }
        isBootstrappingAppearance = true
        refresh()
        isBootstrappingAppearance = false
        if appearanceSchedule.isEnabled {
            reconcileAppearanceSchedule(reason: .startup)
        }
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
        collapseAudioPickers()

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
            if audioErrorPresented && inFlightAppAudioIDs.isEmpty && !inputMutePending && !inputSwitchPending && !outputVolumeInFlight && !outputSwitchInFlight && !alertVolumeInFlight {
                audioError = nil
                audioErrorPresented = false
            } else {
                audioErrorPresented = true
            }
        }
        if appearanceError != nil {
            if appearanceErrorPresented && !isSwitchingAppearance && !isSavingAppearanceSchedule {
                appearanceError = nil
                appearanceErrorPresented = false
            } else {
                appearanceErrorPresented = true
            }
        }

        cancelAppearanceScheduleDraft()
        if !isSavingAppearanceSchedule && isMainAppearanceScheduleExpanded {
            isMainAppearanceScheduleExpanded = false
        }
        if pendingAutomaticSwitchTarget != nil {
            pendingAutomaticSwitchTarget = nil
        }
        if appearanceScheduleRecentlyDisabled {
            appearanceScheduleRecentlyDisabled = false
        }
        if appearanceSchedule.isEnabled {
            appearanceClockTick &+= 1
        }
        updateKeepAwakeRemainingMinutes()
        refreshAsync()
    }

    func onPanelClose() {
        isPanelOpen = false
        collapseAudioPickers()
        cancelAppearanceScheduleDraft()
        if !isSavingAppearanceSchedule && isMainAppearanceScheduleExpanded {
            isMainAppearanceScheduleExpanded = false
        }
        if pendingAutomaticSwitchTarget != nil {
            pendingAutomaticSwitchTarget = nil
        }
        if appearanceScheduleRecentlyDisabled {
            appearanceScheduleRecentlyDisabled = false
        }
        audioChangeDebounceTask?.cancel()
        audioChangeDebounceTask = nil
        flushPendingPreferences()
    }

    func shutdown() {
        isShutDown = true
        appearanceCancelState.markShutDown()
        syncLidDisplaySleep()
        appearanceScheduleGeneration &+= 1
        appearanceScheduleConfigVersion &+= 1
        appearanceRequestID &+= 1
        appearanceSaveGeneration &+= 1
        appearanceTimerScheduler.cancel()
        appearanceObservation = nil
        switchingIndicatorTask?.cancel()
        switchingIndicatorTask = nil
        pendingAppearanceIntent = nil
        activeAppearanceIntentSource = nil
        activeAppearanceIntentTarget = nil
        pendingAppearanceTarget = nil
        pendingAutomaticSwitchTarget = nil
        isSwitchingAppearance = false
        showSwitchingAppearanceIndicator = false
        isSavingAppearanceSchedule = false
        isRequestingAppearancePermission = false
        desiredFeatureStates.removeAll()
        for task in featureSettleTasks.values {
            task.cancel()
        }
        featureSettleTasks.removeAll()
        pendingAppAudioWrites.removeAll()
        pendingOutputIntent = nil
        pendingOutputDeviceSwitch = nil
        outputSwitchInFlight = false
        pendingAlertVolume = nil
        needsFollowUpRefresh = false
        collapseAudioPickers()
        inputMutePending = false
        inputSwitchPending = false
        pendingInputSwitchTargetUID = nil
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

    func dismissAppearanceError() {
        appearanceError = nil
        appearanceErrorPresented = false
    }

    private func recordAppearanceError(_ error: PanelError?) {
        if appearanceError != error {
            appearanceError = error
        }
        appearanceErrorPresented = (error != nil) && isPanelOpen
    }

    private func recordAppearanceControlError(_ error: AppearanceControlError) {
        let tag: PanelErrorTag?
        switch error {
        case .policyAutomatic:
            tag = .appearanceSchedulePaused
        case .policyUnknown:
            tag = .appearancePolicyConflict
        default:
            tag = nil
        }
        recordAppearanceError(PanelError(
            error.message,
            isWarning: false,
            needsAutomationPermission: error.needsAutomationPermission,
            needsAudioCapturePermission: false,
            needsAppearanceSettings: error.needsAppearanceSettings,
            tag: tag
        ))
    }

    private func recordFeatureError(_ error: PanelError?) {
        if featureError != error {
            featureError = error
        }
        featureErrorPresented = (error != nil) && isPanelOpen
    }

    private func recordSleepError(_ message: String?) {
        guard let message else {
            if sleepError != nil {
                sleepError = nil
            }
            sleepErrorPresented = false
            return
        }
        let next = PanelError(message, isWarning: message == "已取消授权。")
        if sleepError != next {
            sleepError = next
        }
        sleepErrorPresented = isPanelOpen
    }

    private func recordLoginItemError(_ message: String?) {
        guard let message else {
            if loginItemError != nil {
                loginItemError = nil
            }
            loginItemErrorPresented = false
            return
        }
        let next = PanelError(message)
        if loginItemError != next {
            loginItemError = next
        }
        loginItemErrorPresented = isPanelOpen
    }

    private func recordAudioPanelError(_ error: PanelError?) {
        guard let error else {
            if audioError != nil {
                audioError = nil
            }
            audioErrorPresented = false
            return
        }
        if audioError != error {
            audioError = error
        }
        audioErrorPresented = isPanelOpen
    }

    private func recordAudioError(_ error: AudioControlError?) {
        guard let error else {
            recordAudioPanelError(nil)
            return
        }
        recordAudioPanelError(PanelError(
            error.message,
            isWarning: false,
            needsAutomationPermission: false,
            needsAudioCapturePermission: error.needsAudioCapturePermission
        ))
    }

    // MARK: - Panel Visibility Settings

    func isVisible(_ item: PanelItem) -> Bool {
        !hiddenItems.contains(item)
    }

    var hasVisibleDesktopSection: Bool {
        isVisible(.desktopIcons) || isVisible(.desktopWidgets) || isVisible(.dock) || isVisible(.darkMode)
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
            if item == .soundControl {
                collapseAudioPickers()
            }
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
        case .darkMode: return currentAppearance == .dark
        case .keepAwake: return keepAwakeEnabled
        case .lidSleep: return sleepDisabled == true
        case .soundControl: return outputMuted || inputMuted || hasAdjustedApps
        }
    }

    // MARK: - Sound Control Actions (Plan A + C)

    var currentOutputDevice: AudioOutputDevice? {
        outputDevices.first(where: { $0.id == defaultOutputDeviceID }) ?? outputDevices.first(where: { $0.isDefault })
    }

    var currentInputDevice: AudioInputDevice? {
        guard !inputDeviceEnumerationFailed, !defaultInputMissingFromList else { return nil }
        if let uid = defaultInputDeviceUID {
            return inputDevices.first(where: { $0.uid == uid })
        }
        if let id = defaultInputDeviceID {
            return inputDevices.first(where: { $0.id == id })
        }
        return nil
    }

    var isInputOperationPending: Bool {
        inputMutePending || inputSwitchPending
    }

    var canSwitchInputDevice: Bool {
        guard !inputDeviceEnumerationFailed else { return false }
        if inputDevices.count > 1 { return true }
        if inputDevices.count == 1 && currentInputDevice == nil { return true }
        return false
    }

    var displayedInputDeviceName: String {
        if inputDeviceEnumerationFailed {
            return "无法读取麦克风"
        }
        if !hasInputDevice && inputDevices.isEmpty {
            return "无可用麦克风"
        }
        if defaultInputMissingFromList {
            if let name = inputDeviceName, !name.isEmpty {
                return name
            }
            return "当前输入未确认"
        }
        if let current = currentInputDevice {
            return current.name
        }
        if let name = inputDeviceName, !name.isEmpty {
            return name
        }
        return "默认麦克风"
    }

    func collapseAudioPickers() {
        if showingOutputDevices {
            showingOutputDevices = false
        }
        if showingInputDevices {
            showingInputDevices = false
        }
        if pendingMutedInputSwitchTarget != nil {
            pendingMutedInputSwitchTarget = nil
        }
    }

    var canSwitchOutputDevice: Bool {
        outputDevices.contains { !$0.isDefault }
    }

    func toggleOutputDevicesPicker() {
        guard !isShutDown, canSwitchOutputDevice else { return }
        showingOutputDevices.toggle()
    }

    func toggleInputDevicesPicker() {
        guard !isShutDown, !isInputOperationPending, canSwitchInputDevice else { return }
        showingInputDevices.toggle()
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

        outputAudioGeneration &+= 1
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
        outputAudioGeneration &+= 1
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
                self.outputAudioGeneration &+= 1
                if let error, self.pendingOutputIntent == nil {
                    self.outputVolumeHoldUntil = 0
                    self.recordAudioError(error)
                    self.outputVolumeInFlight = false
                    self.needsFollowUpRefresh = false
                    self.refreshAsync()
                    return
                }
            }
            self.outputVolumeInFlight = false
            if !self.isShutDown && self.needsFollowUpRefresh {
                self.needsFollowUpRefresh = false
                self.refreshAsync()
            }
        }
    }

    func selectOutputDevice(_ device: AudioOutputDevice) {
        guard !isShutDown else { return }
        guard let target = outputDevices.first(where: { $0.uid == device.uid && $0.id == device.id }),
              (!target.isDefault || outputSwitchInFlight) else {
            showingOutputDevices = false
            return
        }
        outputAudioGeneration &+= 1
        outputVolumeHoldUntil = 0
        showingOutputDevices = false
        recordAudioError(nil)
        pendingOutputDeviceSwitch = target
        guard !outputSwitchInFlight else { return }
        outputSwitchInFlight = true
        let service = audioControl
        Task { [weak self] in
            guard let self else { return }
            while !self.isShutDown, let nextTarget = self.pendingOutputDeviceSwitch {
                self.pendingOutputDeviceSwitch = nil
                let err = await Task.detached(priority: .userInitiated) {
                    service.setDefaultOutputDevice(nextTarget.id, expectedUID: nextTarget.uid)
                }.value
                guard !self.isShutDown else {
                    self.pendingOutputDeviceSwitch = nil
                    self.outputSwitchInFlight = false
                    return
                }
                self.outputAudioGeneration &+= 1
                if let err, self.pendingOutputDeviceSwitch == nil {
                    self.recordAudioError(err)
                }
            }
            self.outputSwitchInFlight = false
            if !self.isShutDown {
                self.needsFollowUpRefresh = false
                self.refreshAsync()
            }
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

        alertAudioGeneration &+= 1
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
                self.alertAudioGeneration &+= 1
                if let err, self.pendingAlertVolume == nil {
                    self.alertVolumeHoldUntil = 0
                    self.recordAudioError(err)
                    self.alertVolumeInFlight = false
                    self.needsFollowUpRefresh = false
                    self.refreshAsync()
                    return
                }
            }
            self.alertVolumeInFlight = false
            if !self.isShutDown && self.needsFollowUpRefresh {
                self.needsFollowUpRefresh = false
                self.refreshAsync()
            }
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
        guard canMuteInput, !inputMutePending, !inputSwitchPending, !isShutDown else { return }
        let target = !inputMuted
        let expectedDevice = inputDeviceKey
        pendingMutedInputSwitchTarget = nil
        inputMutePending = true
        inputGeneration += 1
        let capturedOutputAudioGen = outputAudioGeneration
        let capturedAlertAudioGen = alertAudioGeneration
        recordAudioError(nil)
        let service = audioControl
        Task { [weak self] in
            guard let self, !self.isShutDown else { return }
            let (error, snapshot) = await Task.detached(priority: .userInitiated) {
                let error = service.setInputMuted(target, expectedDevice: expectedDevice)
                return (error, service.readSnapshot())
            }.value
            guard !self.isShutDown else {
                self.inputMutePending = false
                return
            }
            self.inputGeneration += 1
            let includeOutputAudio = (capturedOutputAudioGen == self.outputAudioGeneration) && !self.outputSwitchInFlight
            let includeAlertAudio = (capturedAlertAudioGen == self.alertAudioGeneration)
            if !includeOutputAudio || !includeAlertAudio {
                self.needsFollowUpRefresh = true
            }
            self.applyAudioSnapshot(
                snapshot,
                includeOutputAudio: includeOutputAudio,
                includeAlertAudio: includeAlertAudio,
                treatInputChangeAsExternal: false
            )
            self.inputMutePending = false

            let inputErr: AudioControlError?
            if let error {
                inputErr = error
            } else if snapshot.inputDeviceEnumerationFailed
                || snapshot.defaultInputMissingFromList
                || !snapshot.canMuteInput
                || snapshot.inputMuted != target
                || snapshot.inputDeviceKey != expectedDevice {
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

    func selectInputDevice(_ device: AudioInputDevice) {
        guard !isShutDown, !inputSwitchPending, !inputMutePending else { return }
        if !defaultInputMissingFromList,
           let currentUID = defaultInputDeviceUID,
           device.uid == currentUID,
           device.id == defaultInputDeviceID {
            pendingMutedInputSwitchTarget = nil
            showingInputDevices = false
            return
        }
        if hasInputDevice && inputMuted {
            pendingMutedInputSwitchTarget = device
            return
        }
        pendingMutedInputSwitchTarget = nil
        performInputDeviceSwitch(to: device)
    }

    func confirmPendingInputDeviceSwitch() {
        guard !isShutDown, !inputSwitchPending, !inputMutePending,
              let target = pendingMutedInputSwitchTarget else { return }
        pendingMutedInputSwitchTarget = nil
        performInputDeviceSwitch(to: target)
    }

    func cancelPendingInputDeviceSwitch() {
        pendingMutedInputSwitchTarget = nil
    }

    private func performInputDeviceSwitch(to device: AudioInputDevice) {
        guard !isShutDown, !inputSwitchPending, !inputMutePending else { return }
        inputSwitchPending = true
        pendingInputSwitchTargetUID = device.uid
        pendingMutedInputSwitchTarget = nil
        inputGeneration += 1
        let capturedOutputAudioGen = outputAudioGeneration
        let capturedAlertAudioGen = alertAudioGeneration
        recordAudioError(nil)
        let service = audioControl
        Task { [weak self] in
            guard let self, !self.isShutDown else { return }
            let (error, snapshot) = await Task.detached(priority: .userInitiated) {
                let err = service.setDefaultInputDevice(device.id, expectedUID: device.uid)
                return (err, service.readSnapshot())
            }.value
            guard !self.isShutDown else {
                self.inputSwitchPending = false
                self.pendingInputSwitchTargetUID = nil
                return
            }
            self.inputGeneration += 1
            self.inputSwitchPending = false
            self.pendingInputSwitchTargetUID = nil
            let includeOutputAudio = (capturedOutputAudioGen == self.outputAudioGeneration) && !self.outputSwitchInFlight
            let includeAlertAudio = (capturedAlertAudioGen == self.alertAudioGeneration)
            if !includeOutputAudio || !includeAlertAudio {
                self.needsFollowUpRefresh = true
            }
            self.applyAudioSnapshot(
                snapshot,
                includeOutputAudio: includeOutputAudio,
                includeAlertAudio: includeAlertAudio,
                treatInputChangeAsExternal: false
            )

            let switchedToTarget = (error == nil)
                && !snapshot.inputDeviceEnumerationFailed
                && !snapshot.defaultInputMissingFromList
                && snapshot.defaultInputDeviceUID == device.uid
                && snapshot.inputDevices.contains(where: { $0.uid == device.uid })

            if switchedToTarget {
                self.showingInputDevices = false
            } else {
                let switchErr = error ?? AudioControlError("未能确认系统默认麦克风已切换到「\(device.name)」，当前已显示实际设备。")
                if let reconcileErr = snapshot.lastTapReconcileError {
                    self.recordAudioError(AudioControlError(
                        switchErr.message + "\n" + reconcileErr.message,
                        needsAudioCapturePermission: switchErr.needsAudioCapturePermission || reconcileErr.needsAudioCapturePermission
                    ))
                } else {
                    self.recordAudioError(switchErr)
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

    private func applyAudioSnapshot(
        _ audio: SystemAudioSnapshot,
        includeOutputAudio: Bool = true,
        includeAlertAudio: Bool = true,
        includeInputAudio: Bool = true,
        treatInputChangeAsExternal: Bool = true
    ) {
        let now = CACurrentMediaTime()

        if includeOutputAudio && outputDevices != audio.outputDevices {
            outputDevices = audio.outputDevices
            if !canSwitchOutputDevice { showingOutputDevices = false }
        }
        if includeOutputAudio && defaultOutputDeviceID != audio.defaultOutputDeviceID {
            outputVolumeHoldUntil = 0
            defaultOutputDeviceID = audio.defaultOutputDeviceID
        }
        if includeOutputAudio && canControlOutputVolume != audio.canControlOutputVolume {
            canControlOutputVolume = audio.canControlOutputVolume
        }
        let cutoff = AudioThresholds.outputMuteCutoffDouble
        if includeOutputAudio && !outputVolumeInFlight && now >= outputVolumeHoldUntil {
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
        if includeAlertAudio && !alertVolumeInFlight && now >= alertVolumeHoldUntil {
            let rawAlert = Double(audio.alertVolume)
            let newAlert = rawAlert < cutoff ? 0.0 : rawAlert
            if alertVolume != newAlert {
                alertVolume = newAlert
            }
            if newAlert >= cutoff {
                lastAlertNonZeroVolume = newAlert
            }
        }

        var externalInputWarning: PanelError?
        if includeInputAudio {
            let previousHadInput = hasInputDevice
            let previousInputKey = inputDeviceKey
            let previousInputID = defaultInputDeviceID
            let previousInputMuted = inputMuted
            let wasBootstrapped = hasObservedInitialAudioSnapshot
            hasObservedInitialAudioSnapshot = true

            let inputChanged: Bool = {
                if let prevKey = previousInputKey, let nextKey = audio.inputDeviceKey {
                    return prevKey != nextKey
                }
                if previousInputKey != audio.inputDeviceKey {
                    return true
                }
                return previousInputID != audio.defaultInputDeviceID
            }()

            if treatInputChangeAsExternal && wasBootstrapped && previousHadInput && previousInputMuted && inputChanged {
                let nextMayTransmitAudio = audio.inputDeviceEnumerationFailed
                    || audio.defaultInputMissingFromList
                    || (audio.hasInputDevice && (!audio.inputMuted || !audio.canMuteInput))
                if nextMayTransmitAudio {
                    externalInputWarning = PanelError(Self.externalInputSwitchWarningMessage, isWarning: true)
                }
            }

            if inputDevices != audio.inputDevices {
                inputDevices = audio.inputDevices
            }
            if defaultInputDeviceID != audio.defaultInputDeviceID {
                defaultInputDeviceID = audio.defaultInputDeviceID
            }
            if defaultInputDeviceUID != audio.defaultInputDeviceUID {
                defaultInputDeviceUID = audio.defaultInputDeviceUID
            }
            if inputDeviceEnumerationFailed != audio.inputDeviceEnumerationFailed {
                inputDeviceEnumerationFailed = audio.inputDeviceEnumerationFailed
            }
            if defaultInputMissingFromList != audio.defaultInputMissingFromList {
                defaultInputMissingFromList = audio.defaultInputMissingFromList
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

            if let pendingTarget = pendingMutedInputSwitchTarget {
                let targetStillPresent = inputDevices.contains(where: { $0.uid == pendingTarget.uid })
                let targetIsNowCurrent = !defaultInputMissingFromList && defaultInputDeviceUID == pendingTarget.uid
                if !targetStillPresent || targetIsNowCurrent || !inputMuted {
                    pendingMutedInputSwitchTarget = nil
                }
            }
            if showingInputDevices && !canSwitchInputDevice && !inputSwitchPending {
                showingInputDevices = false
            }
        }
        if supportsPerAppVolume != audio.supportsPerAppVolume {
            supportsPerAppVolume = audio.supportsPerAppVolume
        }
        if let reconcileErr = audio.lastTapReconcileError {
            if let warning = externalInputWarning {
                recordAudioPanelError(PanelError(
                    reconcileErr.message + "\n" + warning.message,
                    isWarning: false,
                    needsAutomationPermission: false,
                    needsAudioCapturePermission: reconcileErr.needsAudioCapturePermission
                ))
            } else {
                recordAudioError(reconcileErr)
            }
        } else if let warning = externalInputWarning {
            recordAudioPanelError(warning)
        } else if includeInputAudio {
            if audio.inputDeviceEnumerationFailed {
                if audioError == nil || audioError?.isWarning == true {
                    recordAudioPanelError(PanelError(Self.inputEnumerationFailureMessage, isWarning: true))
                }
            } else if audioError?.message == Self.inputEnumerationFailureMessage {
                recordAudioPanelError(nil)
            }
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

    var lidAutoDisplaySleepBinding: Binding<Bool> {
        Binding(get: { self.lidAutoDisplaySleep }, set: { enabled in
            self.setLidAutoDisplaySleep(enabled)
        })
    }

    func setLidAutoDisplaySleep(_ enabled: Bool) {
        guard !isShutDown else { return }
        guard lidAutoDisplaySleep != enabled else { return }
        lidAutoDisplaySleep = enabled
        userDefaults.set(enabled, forKey: Self.lidAutoDisplaySleepDefaultsKey)
        if !enabled && sleepError?.message == Self.lidDisplaySleepFailureMessage {
            recordSleepError(nil)
        }
        syncLidDisplaySleep()
    }

    private func syncLidDisplaySleep() {
        let active = !isShutDown && !changingSleep && sleepDisabled == true && lidAutoDisplaySleep
        lidDisplaySleep?.setEnabled(active)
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
        case true:
            return lidAutoDisplaySleep ? "合盖自动熄屏，退出后仍不休眠" : "退出后仍生效，装包前请关闭"
        case false:
            return hasSleepRule ? "同时禁用合盖与闲置睡眠" : "首次开启需管理员授权，之后免密"
        case nil:
            return "无法读取系统睡眠状态"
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
        let appearance: SystemAppearanceSnapshot
        let loginEnabled: Bool
        let loginRequiresApproval: Bool
    }

    private func applySnapshot(
        _ snapshot: RefreshSnapshot,
        includeSleep: Bool = true,
        includeAppearance: Bool = true,
        capturedFeatureGenerations: [QuickSwitchFeature: UInt64]? = nil,
        includeOutputAudio: Bool = true,
        includeAlertAudio: Bool = true,
        includeInputAudio: Bool = true
    ) {
        if includeSleep && !changingSleep && !isShutDown {
            if hasSleepRule != snapshot.hasSleepRule {
                hasSleepRule = snapshot.hasSleepRule
            }
            if sleepDisabled != snapshot.sleepDisabled {
                sleepDisabled = snapshot.sleepDisabled
            }
            if sleepDisabled == false && sleepError?.message == Self.lidDisplaySleepFailureMessage {
                recordSleepError(nil)
            }
            syncLidDisplaySleep()
        }
        var updatedStates = states
        var statesChanged = false
        for feature in QuickSwitchFeature.allCases {
            let featureGenMatches = capturedFeatureGenerations == nil
                || capturedFeatureGenerations?[feature, default: 0] == featureGenerations[feature, default: 0]
            if featureGenMatches,
               !inFlightFeatures.contains(feature),
               featureSettleTasks[feature] == nil,
               let value = snapshot.features[feature] {
                if updatedStates[feature] != value {
                    updatedStates[feature] = value
                    statesChanged = true
                }
            }
        }
        if statesChanged {
            states = updatedStates
        }
        if includeAppearance && !isShutDown {
            reconcileObservedAppearanceSnapshot(snapshot.appearance, treatChangeAsExternal: true)
        }
        applyAudioSnapshot(
            snapshot.audio,
            includeOutputAudio: includeOutputAudio,
            includeAlertAudio: includeAlertAudio,
            includeInputAudio: includeInputAudio
        )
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
            appearance: appearanceControl.readSnapshot(),
            loginEnabled: loginStatus == .enabled,
            loginRequiresApproval: loginStatus == .requiresApproval
        )
        applySnapshot(snapshot)
    }

    func refreshAsync() {
        guard !isShutDown else { return }
        if inputMutePending || inputSwitchPending {
            needsFollowUpRefresh = true
            return
        }
        guard refreshTaskInFlight == nil else {
            needsFollowUpRefresh = true
            return
        }
        let generation = inputGeneration
        let revision = sleepRevision
        let appRev = appearanceRevision
        let capturedFeatureGenerations = featureGenerations
        let capturedOutputAudioGen = outputAudioGeneration
        let capturedAlertAudioGen = alertAudioGeneration
        let featureController = controller
        let sleepService = sleepControl
        let loginService = loginItem
        let audioService = audioControl
        let appearanceService = appearanceControl
        refreshTaskInFlight = Task { [weak self] in
            let snapshot = await Task.detached(priority: .userInitiated) {
                let loginStatus = loginService.status
                return RefreshSnapshot(
                    hasSleepRule: sleepService.installed,
                    sleepDisabled: sleepService.read(),
                    features: featureController.readSnapshot(),
                    audio: audioService.readSnapshot(),
                    appearance: appearanceService.readSnapshot(),
                    loginEnabled: loginStatus == .enabled,
                    loginRequiresApproval: loginStatus == .requiresApproval
                )
            }.value
            guard let self else { return }
            self.refreshTaskInFlight = nil
            guard !Task.isCancelled, !self.isShutDown else { return }
            let inputGenMatches = (generation == self.inputGeneration) && !self.inputMutePending && !self.inputSwitchPending
            let outputGenMatches = (capturedOutputAudioGen == self.outputAudioGeneration) && !self.outputSwitchInFlight
            let alertGenMatches = (capturedAlertAudioGen == self.alertAudioGeneration)
            self.applySnapshot(
                snapshot,
                includeSleep: revision == self.sleepRevision,
                includeAppearance: appRev == self.appearanceRevision,
                capturedFeatureGenerations: capturedFeatureGenerations,
                includeOutputAudio: outputGenMatches,
                includeAlertAudio: alertGenMatches,
                includeInputAudio: inputGenMatches
            )
            let outputSkippedDuringWrite = !outputGenMatches && (self.outputVolumeInFlight || self.outputSwitchInFlight)
            let alertSkippedDuringWrite = !alertGenMatches && self.alertVolumeInFlight
            if self.inputMutePending || self.inputSwitchPending || outputSkippedDuringWrite || alertSkippedDuringWrite {
                self.needsFollowUpRefresh = true
            } else if self.needsFollowUpRefresh || generation != self.inputGeneration || !outputGenMatches || !alertGenMatches {
                self.needsFollowUpRefresh = false
                self.refreshAsync()
            }
        }
    }

    func set(_ enabled: Bool, for feature: QuickSwitchFeature) {
        guard !isShutDown else { return }
        featureGenerations[feature, default: 0] &+= 1
        states[feature] = enabled
        desiredFeatureStates[feature] = enabled
        recordFeatureError(nil)

        guard !inFlightFeatures.contains(feature) else { return }

        let settleDelay = controller.visualSettleDelay(for: feature)
        if settleDelay > 0 {
            featureSettleTasks[feature]?.cancel()
            let delayMs = max(1, Int(round(settleDelay * 1000)))
            featureSettleTasks[feature] = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(delayMs))
                guard !Task.isCancelled, let self, !self.isShutDown else { return }
                self.featureSettleTasks.removeValue(forKey: feature)
                self.drainDesiredFeatureWrites(for: feature)
            }
            return
        }

        drainDesiredFeatureWrites(for: feature)
    }

    private func drainDesiredFeatureWrites(for feature: QuickSwitchFeature) {
        guard !isShutDown, !inFlightFeatures.contains(feature), desiredFeatureStates[feature] != nil else { return }
        inFlightFeatures.insert(feature)
        let featureController = controller

        Task { [weak self] in
            guard let self else { return }
            var lastObserved: Bool?
            while !self.isShutDown, let target = self.desiredFeatureStates[feature] {
                self.desiredFeatureStates.removeValue(forKey: feature)
                let outcome: (error: FeatureApplyError?, observed: Bool) = await Task.detached(priority: .userInitiated) {
                    if featureController.isEnabled(feature) == target {
                        return (nil, target)
                    }
                    let err = featureController.setEnabled(target, for: feature)
                    return (err, featureController.isEnabled(feature))
                }.value

                self.featureGenerations[feature, default: 0] &+= 1

                guard !self.isShutDown else {
                    self.inFlightFeatures.remove(feature)
                    return
                }

                lastObserved = outcome.observed

                if let error = outcome.error {
                    // If the user explicitly queued a newer intent while this write was running,
                    // drain that latest intent instead of discarding it on the stale error.
                    if self.desiredFeatureStates[feature] != nil {
                        continue
                    }
                    self.desiredFeatureStates.removeValue(forKey: feature)
                    self.inFlightFeatures.remove(feature)
                    if self.states[feature] != outcome.observed {
                        self.states[feature] = outcome.observed
                    }
                    self.recordFeatureError(PanelError(
                        error.message,
                        isWarning: false,
                        needsAutomationPermission: error.needsAutomationPermission
                    ))
                    return
                }

                // If user queued another intent while this write was running, keep draining.
                if self.desiredFeatureStates[feature] == nil, self.states[feature] != outcome.observed {
                    self.states[feature] = outcome.observed
                }
            }
            self.inFlightFeatures.remove(feature)
            guard !self.isShutDown else { return }
            if let lastObserved, self.states[feature] != lastObserved {
                self.states[feature] = lastObserved
            }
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

    func openAppearanceSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Appearance-Settings.extension"),
           NSWorkspace.shared.open(url) {
            return
        }
        if let fallback = URL(string: "x-apple.systempreferences:com.apple.preference.general") {
            NSWorkspace.shared.open(fallback)
        }
    }

    // MARK: - Dark Mode & Custom Appearance Schedule

    enum AppearanceReconcileReason {
        case startup
        case systemWake
        case clockOrTimeZoneChanged
        case calendarDayChanged
        case scheduleSaved
        case scheduleResumed
        case scheduleRestored
    }

    var isAppearanceScheduleRunning: Bool {
        appearanceSchedule.isEnabled && appearanceSchedulePauseReason == nil
    }

    var isAppearanceSchedulePaused: Bool {
        appearanceSchedule.isEnabled && appearanceSchedulePauseReason != nil
    }

    var showAppearanceScheduleEditor: Bool {
        appearanceSchedule.isEnabled || isEditingAppearanceScheduleDraft
    }

    var draftTimesConflict: Bool {
        draftLightTimeMinutes == draftDarkTimeMinutes
    }

    var hasUnsavedAppearanceScheduleDraft: Bool {
        if !appearanceSchedule.isEnabled {
            return isEditingAppearanceScheduleDraft
        }
        return draftLightTimeMinutes != appearanceSchedule.lightTimeMinutes
            || draftDarkTimeMinutes != appearanceSchedule.darkTimeMinutes
    }

    var canSaveAppearanceScheduleDraft: Bool {
        hasUnsavedAppearanceScheduleDraft
            && !draftTimesConflict
            && appearancePolicy == .fixed
            && !isSavingAppearanceSchedule
            && !isRequestingAppearancePermission
    }

    var isDarkModeControlDisabled: Bool {
        currentAppearance == nil || isSavingAppearanceSchedule
    }

    var darkModeBinding: Binding<Bool> {
        Binding(
            get: { (self.pendingAppearanceTarget ?? self.currentAppearance) == .dark },
            set: { newValue in
                self.requestManualAppearanceToggle(to: newValue ? .dark : .light)
            }
        )
    }

    var darkModeIconSymbol: String {
        let effective = pendingAppearanceTarget ?? currentAppearance
        return effective == .dark ? "moon.fill" : "sun.max.fill"
    }

    var appearanceScheduleCompactRangeText: String {
        let cal = calendarProvider()
        let loc = localeProvider()
        let ref = nowProvider()
        let lightText = AppearanceTimeFormatter.shortMinutesString(
            appearanceSchedule.lightTimeMinutes,
            calendar: cal,
            locale: loc,
            reference: ref
        )
        let darkText = AppearanceTimeFormatter.shortMinutesString(
            appearanceSchedule.darkTimeMinutes,
            calendar: cal,
            locale: loc,
            reference: ref
        )
        return "\(lightText) 浅 · \(darkText) 深"
    }

    var isMainScheduleDrawerVisible: Bool {
        isEditingAppearanceScheduleDraft
            || isMainAppearanceScheduleExpanded
            || hasUnsavedAppearanceScheduleDraft
    }

    func toggleMainAppearanceScheduleExpanded() {
        guard !isShutDown, !isSavingAppearanceSchedule else { return }
        if !appearanceSchedule.isEnabled {
            setAppearanceScheduleToggle(true)
            return
        }
        if isMainAppearanceScheduleExpanded {
            cancelAppearanceScheduleDraft()
            isMainAppearanceScheduleExpanded = false
        } else {
            let latest = appearanceControl.readSnapshot()
            reconcileObservedAppearanceSnapshot(latest, treatChangeAsExternal: true)
            isMainAppearanceScheduleExpanded = true
        }
    }

    var appearanceScheduleToggleBinding: Binding<Bool> {
        Binding(
            get: { self.showAppearanceScheduleEditor },
            set: { self.setAppearanceScheduleToggle($0) }
        )
    }

    var draftLightTimeDateBinding: Binding<Date> {
        Binding(
            get: {
                AppearanceTimeFormatter.dateForPicker(
                    minutes: self.draftLightTimeMinutes,
                    calendar: self.calendarProvider(),
                    reference: self.nowProvider()
                )
            },
            set: { newDate in
                let minutes = AppearanceTimeFormatter.minutesFromPicker(
                    newDate,
                    calendar: self.calendarProvider()
                )
                if self.draftLightTimeMinutes != minutes {
                    self.draftLightTimeMinutes = minutes
                }
            }
        )
    }

    var draftDarkTimeDateBinding: Binding<Date> {
        Binding(
            get: {
                AppearanceTimeFormatter.dateForPicker(
                    minutes: self.draftDarkTimeMinutes,
                    calendar: self.calendarProvider(),
                    reference: self.nowProvider()
                )
            },
            set: { newDate in
                let minutes = AppearanceTimeFormatter.minutesFromPicker(
                    newDate,
                    calendar: self.calendarProvider()
                )
                if self.draftDarkTimeMinutes != minutes {
                    self.draftDarkTimeMinutes = minutes
                }
            }
        )
    }

    var currentScheduleEvaluation: AppearanceScheduleEvaluation? {
        guard appearanceSchedule.isEnabled else { return nil }
        return AppearanceScheduleEngine.evaluate(
            config: appearanceSchedule,
            at: nowProvider(),
            calendar: calendarProvider(),
            override: appearanceManualOverride
        )
    }

    var darkModeSubtitle: String {
        _ = appearanceClockTick
        if showSwitchingAppearanceIndicator || isSavingAppearanceSchedule {
            return "正在切换…"
        }
        guard let currentAppearance else {
            return "暂时无法读取系统外观"
        }
        if appearanceSchedule.isEnabled, let pause = appearanceSchedulePauseReason {
            return pause.shortStatus
        }
        if isAppearanceScheduleRunning, let eval = currentScheduleEvaluation {
            let now = nowProvider()
            let cal = calendarProvider()
            let loc = localeProvider()
            if let override = eval.effectiveOverride {
                let when = AppearanceTimeFormatter.relativeDateTimeString(
                    for: override.expiresAt,
                    now: now,
                    calendar: cal,
                    locale: loc,
                    includeTodayPrefix: false
                )
                let candidate = "临时\(override.appearance.displayName) · \(when) 恢复计划"
                if candidate.count > 19 {
                    return "临时\(override.appearance.displayName) · \(when) 恢复"
                }
                return candidate
            }
            let when = AppearanceTimeFormatter.relativeDateTimeString(
                for: eval.nextTransition.date,
                now: now,
                calendar: cal,
                locale: loc,
                includeTodayPrefix: false
            )
            return "\(when) 切换为\(eval.nextTransition.target.displayName)"
        }
        return currentAppearance == .dark ? "当前为深色" : "当前为浅色"
    }

    var darkModeAccessibilityDetail: String {
        _ = appearanceClockTick
        if showSwitchingAppearanceIndicator || isSavingAppearanceSchedule {
            return "正在切换系统外观"
        }
        guard let currentAppearance else {
            return "暂时无法读取系统外观"
        }
        if appearanceSchedule.isEnabled, let pause = appearanceSchedulePauseReason {
            return "当前为\(currentAppearance.displayName)，\(pause.detailMessage)"
        }
        if isAppearanceScheduleRunning, let eval = currentScheduleEvaluation {
            let now = nowProvider()
            let cal = calendarProvider()
            let loc = localeProvider()
            if let override = eval.effectiveOverride {
                let when = AppearanceTimeFormatter.relativeDateTimeString(
                    for: override.expiresAt,
                    now: now,
                    calendar: cal,
                    locale: loc,
                    includeTodayPrefix: true
                )
                return "当前为临时\(override.appearance.displayName)，\(when) 恢复定时计划"
            }
            let when = AppearanceTimeFormatter.relativeDateTimeString(
                for: eval.nextTransition.date,
                now: now,
                calendar: cal,
                locale: loc,
                includeTodayPrefix: true
            )
            return "当前为\(currentAppearance.displayName)，\(when) 切换为\(eval.nextTransition.target.displayName)"
        }
        return "当前为\(currentAppearance.displayName)"
    }

    var appearanceScheduleDraftPreviewText: String? {
        _ = appearanceClockTick
        guard hasUnsavedAppearanceScheduleDraft, !draftTimesConflict else { return nil }
        let draftConfig = AppearanceScheduleConfig(
            isEnabled: true,
            lightTimeMinutes: draftLightTimeMinutes,
            darkTimeMinutes: draftDarkTimeMinutes
        )
        let now = nowProvider()
        let cal = calendarProvider()
        let loc = localeProvider()
        guard let eval = AppearanceScheduleEngine.evaluate(
            config: draftConfig,
            at: now,
            calendar: cal,
            override: nil
        ) else { return nil }
        let when = AppearanceTimeFormatter.relativeDateTimeString(
            for: eval.nextTransition.date,
            now: now,
            calendar: cal,
            locale: loc,
            includeTodayPrefix: false
        )
        if currentAppearance == eval.activeTarget {
            return "保存后保持\(eval.activeTarget.displayName)，\(when) 切换为\(eval.nextTransition.target.displayName)"
        }
        return "保存后立即切换为\(eval.activeTarget.displayName)，\(when) 切换为\(eval.nextTransition.target.displayName)"
    }

    var appearanceScheduleRunningSummaryText: String? {
        _ = appearanceClockTick
        guard isAppearanceScheduleRunning, let eval = currentScheduleEvaluation else { return nil }
        let now = nowProvider()
        let cal = calendarProvider()
        let loc = localeProvider()
        let currentName = currentAppearance?.displayName ?? eval.effectiveTarget.displayName
        if let override = eval.effectiveOverride {
            let when = AppearanceTimeFormatter.relativeDateTimeString(
                for: override.expiresAt,
                now: now,
                calendar: cal,
                locale: loc,
                includeTodayPrefix: false
            )
            return "当前为临时\(override.appearance.displayName)，\(when) 恢复计划"
        }
        let when = AppearanceTimeFormatter.relativeDateTimeString(
            for: eval.nextTransition.date,
            now: now,
            calendar: cal,
            locale: loc,
            includeTodayPrefix: false
        )
        return "当前为\(currentName)，\(when) 切换为\(eval.nextTransition.target.displayName)"
    }

    func requestManualAppearanceToggle(to target: SystemAppearance) {
        guard !isShutDown, !isSavingAppearanceSchedule, currentAppearance != nil else { return }

        let latest = appearanceControl.readSnapshot()
        reconcileObservedAppearanceSnapshot(latest, treatChangeAsExternal: true)

        if latest.policy == .automatic {
            if isAppearanceScheduleRunning {
                pauseAppearanceSchedule(.automaticPolicy)
            }
            pendingAutomaticSwitchTarget = target
            return
        }

        if pendingAutomaticSwitchTarget != nil {
            pendingAutomaticSwitchTarget = nil
        }
        enqueueAppearanceWrite(target: target, source: .manual(allowAutomaticOverride: false))
    }

    func confirmManualAppearanceSwitchFromAutomatic() {
        guard !isShutDown, let target = pendingAutomaticSwitchTarget else { return }
        pendingAutomaticSwitchTarget = nil
        enqueueAppearanceWrite(target: target, source: .manual(allowAutomaticOverride: true))
    }

    func cancelManualAppearanceSwitchFromAutomatic() {
        pendingAutomaticSwitchTarget = nil
    }

    func setAppearanceScheduleToggle(_ on: Bool) {
        guard !isShutDown, !isSavingAppearanceSchedule else { return }
        if on {
            if !appearanceSchedule.isEnabled {
                let latest = appearanceControl.readSnapshot()
                reconcileObservedAppearanceSnapshot(latest, treatChangeAsExternal: true)
                draftLightTimeMinutes = appearanceSchedule.lightTimeMinutes
                draftDarkTimeMinutes = appearanceSchedule.darkTimeMinutes
                isEditingAppearanceScheduleDraft = true
                isMainAppearanceScheduleExpanded = true
                appearanceScheduleRecentlyDisabled = false
                recordAppearanceError(nil)
            }
        } else {
            isEditingAppearanceScheduleDraft = false
            isMainAppearanceScheduleExpanded = false
            draftLightTimeMinutes = appearanceSchedule.lightTimeMinutes
            draftDarkTimeMinutes = appearanceSchedule.darkTimeMinutes
            if appearanceSchedule.isEnabled {
                invalidateScheduledAppearanceOperations()
                appearanceSchedule.isEnabled = false
                appearanceSchedulePauseReason = nil
                appearanceManualOverride = nil
                appearanceScheduleRevision = AppearanceSchedulePersistence.nextRevision(after: appearanceScheduleRevision)
                persistAppearanceSchedule()
                appearanceScheduleRecentlyDisabled = true
                if appearanceError?.needsAppearanceSettings == true
                    || appearanceError?.tag == .appearanceSchedulePaused
                    || appearanceError?.tag == .appearancePolicyConflict {
                    recordAppearanceError(nil)
                }
            }
        }
    }

    func cancelAppearanceScheduleDraft() {
        guard !isSavingAppearanceSchedule else { return }
        if isEditingAppearanceScheduleDraft {
            isEditingAppearanceScheduleDraft = false
        }
        if isMainAppearanceScheduleExpanded {
            isMainAppearanceScheduleExpanded = false
        }
        if draftLightTimeMinutes != appearanceSchedule.lightTimeMinutes {
            draftLightTimeMinutes = appearanceSchedule.lightTimeMinutes
        }
        if draftDarkTimeMinutes != appearanceSchedule.darkTimeMinutes {
            draftDarkTimeMinutes = appearanceSchedule.darkTimeMinutes
        }
    }

    func recheckAppearancePolicy() {
        guard !isShutDown else { return }
        let latest = appearanceControl.readSnapshot()
        reconcileObservedAppearanceSnapshot(latest, treatChangeAsExternal: true)
        if latest.policy == .fixed {
            if appearanceError?.needsAppearanceSettings == true
                || appearanceError?.tag == .appearancePolicyConflict
                || appearanceError?.tag == .appearanceSchedulePaused {
                recordAppearanceError(nil)
            }
        }
    }

    func saveAndApplyAppearanceScheduleDraft() {
        guard !isShutDown, !isSavingAppearanceSchedule, hasUnsavedAppearanceScheduleDraft, !draftTimesConflict else {
            return
        }
        let latest = appearanceControl.readSnapshot()
        if latest.appearance != nil, !isSwitchingAppearance {
            currentAppearance = latest.appearance
        }
        appearancePolicy = latest.policy

        switch latest.policy {
        case .automatic:
            recordAppearanceControlError(.policyAutomatic)
            return
        case .unknown:
            recordAppearanceControlError(.policyUnknown)
            return
        case .fixed:
            break
        }

        let candidate = AppearanceScheduleConfig(
            isEnabled: true,
            lightTimeMinutes: draftLightTimeMinutes,
            darkTimeMinutes: draftDarkTimeMinutes
        )
        let wasEnabled = appearanceSchedule.isEnabled
        appearanceSaveGeneration &+= 1
        let saveGen = appearanceSaveGeneration
        appearanceCancelState.updateSaveGeneration(saveGen)
        appearanceRevision &+= 1
        isSavingAppearanceSchedule = true
        isRequestingAppearancePermission = true
        recordAppearanceError(nil)

        let service = appearanceControl
        let cancelState = appearanceCancelState
        let nowFn = nowProvider
        let calFn = calendarProvider

        Task { [weak self] in
            // Execute permission check, policy verification, and immediate target apply (plus boundary
            // catch-up if the clock crosses a transition while awaiting I/O) on one detached task to
            // minimize thread hops and keep state transitions atomic.
            let saveOutcome: (
                permError: AppearanceControlError?,
                applyError: AppearanceControlError?,
                didWriteTarget: SystemAppearance?,
                snapshot: SystemAppearanceSnapshot
            ) = await Task.detached(priority: .userInitiated) {
                if cancelState.isSaveCancelled(generation: saveGen) {
                    return (nil, nil, nil, service.readSnapshot())
                }
                if let permError = service.ensureAutomationPermission(promptIfNeeded: true) {
                    return (permError, nil, nil, service.readSnapshot())
                }
                if cancelState.isSaveCancelled(generation: saveGen) {
                    return (nil, nil, nil, service.readSnapshot())
                }

                var snap = service.readSnapshot()
                guard snap.policy == .fixed else {
                    return (nil, snap.policy == .automatic ? .policyAutomatic : .policyUnknown, nil, snap)
                }

                var lastWrittenTarget: SystemAppearance?
                for _ in 0..<2 {
                    if cancelState.isSaveCancelled(generation: saveGen) {
                        return (nil, nil, nil, snap)
                    }
                    guard let eval = AppearanceScheduleEngine.evaluate(
                        config: candidate,
                        at: nowFn(),
                        calendar: calFn(),
                        override: nil
                    ) else {
                        break
                    }
                    if snap.appearance == eval.activeTarget {
                        break
                    }
                    let err = service.setAppearance(
                        eval.activeTarget,
                        mode: .userInteractiveFixedPolicyOnly,
                        isCancelled: { cancelState.isSaveCancelled(generation: saveGen) }
                    )
                    if cancelState.isSaveCancelled(generation: saveGen) {
                        return (nil, nil, nil, service.readSnapshot())
                    }
                    snap = service.readSnapshot()
                    if let err {
                        return (nil, err, nil, snap)
                    }
                    lastWrittenTarget = eval.activeTarget
                    guard snap.policy == .fixed else {
                        return (nil, snap.policy == .automatic ? .policyAutomatic : .policyUnknown, nil, snap)
                    }
                }
                return (nil, nil, lastWrittenTarget, snap)
            }.value

            guard let self else { return }
            guard !self.isShutDown, self.appearanceSaveGeneration == saveGen else {
                self.isSavingAppearanceSchedule = false
                self.isRequestingAppearancePermission = false
                return
            }

            let finalSnapshot = saveOutcome.snapshot
            self.isSavingAppearanceSchedule = false
            self.isRequestingAppearancePermission = false
            self.appearanceRevision &+= 1
            self.currentAppearance = finalSnapshot.appearance
            self.appearancePolicy = finalSnapshot.policy

            if let permError = saveOutcome.permError {
                if wasEnabled && permError == .permissionDenied {
                    self.pauseAppearanceSchedule(.permissionDenied)
                }
                self.recordAppearanceControlError(permError)
                return
            }

            if let applyError = saveOutcome.applyError {
                if wasEnabled {
                    if applyError == .permissionDenied {
                        self.pauseAppearanceSchedule(.permissionDenied)
                    } else if applyError == .policyAutomatic || finalSnapshot.policy == .automatic {
                        self.pauseAppearanceSchedule(.automaticPolicy)
                    } else if applyError == .policyUnknown || finalSnapshot.policy == .unknown {
                        self.pauseAppearanceSchedule(.unknownPolicy)
                    }
                }
                self.recordAppearanceControlError(applyError)
                return
            }

            if let written = saveOutcome.didWriteTarget {
                self.selfWriteSuppression = (target: written, untilUptime: CACurrentMediaTime() + 1.5)
            }

            self.invalidateScheduledAppearanceOperations()
            self.appearanceSchedule = candidate
            self.appearanceSchedulePauseReason = nil
            self.appearanceManualOverride = nil
            self.isEditingAppearanceScheduleDraft = false
            self.isMainAppearanceScheduleExpanded = false
            self.appearanceScheduleRecentlyDisabled = false
            self.appearanceScheduleRevision = AppearanceSchedulePersistence.nextRevision(after: self.appearanceScheduleRevision)
            self.persistAppearanceSchedule()
            // Re-evaluate against the CURRENT clock so any boundary crossed at the handoff is caught up.
            self.reconcileAppearanceSchedule(reason: .scheduleSaved)
        }
    }

    func restoreAppearanceScheduleNow() {
        guard !isShutDown, isAppearanceScheduleRunning, appearanceManualOverride != nil else { return }

        let latest = appearanceControl.readSnapshot()
        reconcileObservedAppearanceSnapshot(latest, treatChangeAsExternal: true)
        guard isAppearanceScheduleRunning else { return }

        switch latest.policy {
        case .automatic:
            pauseAppearanceSchedule(.automaticPolicy)
            recordAppearanceControlError(.policyAutomatic)
            return
        case .unknown:
            pauseAppearanceSchedule(.unknownPolicy)
            recordAppearanceControlError(.policyUnknown)
            return
        case .fixed:
            break
        }

        guard let eval = AppearanceScheduleEngine.evaluate(
            config: appearanceSchedule,
            at: nowProvider(),
            calendar: calendarProvider(),
            override: nil
        ) else {
            return
        }

        if latest.appearance == eval.activeTarget {
            appearanceManualOverride = nil
            persistAppearanceSchedule()
            scheduleNextAppearanceTransition(using: eval)
            return
        }

        // Preserve appearanceManualOverride until the restore write is confirmed so a failed
        // or timed-out restore keeps the override status and retry entry intact.
        enqueueAppearanceWrite(
            target: eval.activeTarget,
            source: .scheduleRestore(scheduleVersion: appearanceScheduleConfigVersion)
        )
    }

    func resumePausedAppearanceSchedule() {
        guard !isShutDown, !isSavingAppearanceSchedule, appearanceSchedule.isEnabled, appearanceSchedulePauseReason != nil else {
            return
        }
        let latest = appearanceControl.readSnapshot()
        if latest.appearance != nil, !isSwitchingAppearance {
            currentAppearance = latest.appearance
        }
        appearancePolicy = latest.policy

        switch latest.policy {
        case .automatic:
            recordAppearanceControlError(.policyAutomatic)
            return
        case .unknown:
            recordAppearanceControlError(.policyUnknown)
            return
        case .fixed:
            break
        }

        appearanceSaveGeneration &+= 1
        let saveGen = appearanceSaveGeneration
        appearanceCancelState.updateSaveGeneration(saveGen)
        appearanceRevision &+= 1
        isSavingAppearanceSchedule = true
        isRequestingAppearancePermission = true
        recordAppearanceError(nil)

        let service = appearanceControl
        let cancelState = appearanceCancelState
        let config = appearanceSchedule
        let nowFn = nowProvider
        let calFn = calendarProvider

        Task { [weak self] in
            let resumeOutcome: (
                permError: AppearanceControlError?,
                applyError: AppearanceControlError?,
                didWriteTarget: SystemAppearance?,
                snapshot: SystemAppearanceSnapshot
            ) = await Task.detached(priority: .userInitiated) {
                if cancelState.isSaveCancelled(generation: saveGen) {
                    return (nil, nil, nil, service.readSnapshot())
                }
                if let permError = service.ensureAutomationPermission(promptIfNeeded: true) {
                    return (permError, nil, nil, service.readSnapshot())
                }
                if cancelState.isSaveCancelled(generation: saveGen) {
                    return (nil, nil, nil, service.readSnapshot())
                }

                var snap = service.readSnapshot()
                guard snap.policy == .fixed else {
                    return (nil, snap.policy == .automatic ? .policyAutomatic : .policyUnknown, nil, snap)
                }

                var lastWrittenTarget: SystemAppearance?
                for _ in 0..<2 {
                    if cancelState.isSaveCancelled(generation: saveGen) {
                        return (nil, nil, nil, snap)
                    }
                    guard let eval = AppearanceScheduleEngine.evaluate(
                        config: config,
                        at: nowFn(),
                        calendar: calFn(),
                        override: nil
                    ) else {
                        break
                    }
                    if snap.appearance == eval.activeTarget {
                        break
                    }
                    let err = service.setAppearance(
                        eval.activeTarget,
                        mode: .userInteractiveFixedPolicyOnly,
                        isCancelled: { cancelState.isSaveCancelled(generation: saveGen) }
                    )
                    if cancelState.isSaveCancelled(generation: saveGen) {
                        return (nil, nil, nil, service.readSnapshot())
                    }
                    snap = service.readSnapshot()
                    if let err {
                        return (nil, err, nil, snap)
                    }
                    lastWrittenTarget = eval.activeTarget
                    guard snap.policy == .fixed else {
                        return (nil, snap.policy == .automatic ? .policyAutomatic : .policyUnknown, nil, snap)
                    }
                }
                return (nil, nil, lastWrittenTarget, snap)
            }.value

            guard let self else { return }
            guard !self.isShutDown, self.appearanceSaveGeneration == saveGen else {
                self.isSavingAppearanceSchedule = false
                self.isRequestingAppearancePermission = false
                return
            }

            let finalSnapshot = resumeOutcome.snapshot
            self.isSavingAppearanceSchedule = false
            self.isRequestingAppearancePermission = false
            self.appearanceRevision &+= 1
            self.currentAppearance = finalSnapshot.appearance
            self.appearancePolicy = finalSnapshot.policy

            if let permError = resumeOutcome.permError {
                if permError == .permissionDenied {
                    self.pauseAppearanceSchedule(.permissionDenied)
                }
                self.recordAppearanceControlError(permError)
                return
            }

            if let applyError = resumeOutcome.applyError {
                if applyError == .permissionDenied {
                    self.pauseAppearanceSchedule(.permissionDenied)
                } else if applyError == .policyAutomatic || finalSnapshot.policy == .automatic {
                    self.pauseAppearanceSchedule(.automaticPolicy)
                } else if applyError == .policyUnknown || finalSnapshot.policy == .unknown {
                    self.pauseAppearanceSchedule(.unknownPolicy)
                }
                self.recordAppearanceControlError(applyError)
                return
            }

            if let written = resumeOutcome.didWriteTarget {
                self.selfWriteSuppression = (target: written, untilUptime: CACurrentMediaTime() + 1.5)
            }

            self.invalidateScheduledAppearanceOperations()
            self.appearanceSchedulePauseReason = nil
            self.appearanceManualOverride = nil
            self.appearanceScheduleRevision = AppearanceSchedulePersistence.nextRevision(after: self.appearanceScheduleRevision)
            self.persistAppearanceSchedule()
            // Re-evaluate against the CURRENT clock so any boundary crossed at the handoff is caught up.
            self.reconcileAppearanceSchedule(reason: .scheduleResumed)
        }
    }

    func handleAppearanceObservationEvent(_ event: AppearanceObservationEvent) {
        guard !isShutDown else { return }
        switch event {
        case .appearanceChanged:
            guard !isSwitchingAppearance, !isSavingAppearanceSchedule else { return }
            appearanceRevision &+= 1
            let snapshot = appearanceControl.readSnapshot()
            reconcileObservedAppearanceSnapshot(snapshot, treatChangeAsExternal: true)
        case .systemWake:
            reconcileAppearanceSchedule(reason: .systemWake)
        case .clockOrTimeZoneChanged:
            reconcileAppearanceSchedule(reason: .clockOrTimeZoneChanged)
        case .calendarDayChanged:
            reconcileAppearanceSchedule(reason: .calendarDayChanged)
        }
    }

    func reconcileAppearanceSchedule(reason: AppearanceReconcileReason) {
        guard !isShutDown else { return }
        appearanceRevision &+= 1
        appearanceClockTick &+= 1
        let now = nowProvider()

        let snapshot = appearanceControl.readSnapshot()
        if !isSwitchingAppearance && !isSavingAppearanceSchedule {
            if currentAppearance != snapshot.appearance {
                currentAppearance = snapshot.appearance
            }
        }
        if appearancePolicy != snapshot.policy {
            appearancePolicy = snapshot.policy
        }
        if let pendingTarget = pendingAutomaticSwitchTarget,
           snapshot.policy != .automatic || snapshot.appearance == pendingTarget {
            pendingAutomaticSwitchTarget = nil
        }

        guard appearanceSchedule.isEnabled else { return }
        guard appearanceSchedulePauseReason == nil else {
            // Stay paused until the user resolves the issue and explicitly resumes.
            appearanceTimerScheduler.cancel()
            return
        }

        switch snapshot.policy {
        case .automatic:
            pauseAppearanceSchedule(.automaticPolicy)
            recordAppearanceControlError(.policyAutomatic)
            return
        case .unknown:
            pauseAppearanceSchedule(.unknownPolicy)
            recordAppearanceControlError(.policyUnknown)
            return
        case .fixed:
            break
        }

        guard let eval = AppearanceScheduleEngine.evaluate(
            config: appearanceSchedule,
            at: now,
            calendar: calendarProvider(),
            override: appearanceManualOverride
        ) else {
            return
        }

        if appearanceManualOverride != eval.effectiveOverride {
            appearanceManualOverride = eval.effectiveOverride
            persistAppearanceSchedule()
        }

        scheduleNextAppearanceTransition(using: eval)

        // Cancel stale queued/in-flight scheduled writes whose target no longer matches the new clock/timezone.
        if let pending = pendingAppearanceIntent,
           pending.source.isScheduledAction,
           (pending.target != eval.effectiveTarget || snapshot.appearance == eval.effectiveTarget) {
            pendingAppearanceIntent = nil
            if activeAppearanceIntentSource?.isManual != true && pendingAppearanceTarget != nil {
                pendingAppearanceTarget = nil
            }
        }
        if activeAppearanceIntentSource?.isScheduledAction == true,
           (activeAppearanceIntentTarget != eval.effectiveTarget || snapshot.appearance == eval.effectiveTarget) {
            appearanceScheduleConfigVersion &+= 1
            appearanceCancelState.updateScheduleConfigVersion(appearanceScheduleConfigVersion)
        }

        // If a user-initiated write is already in flight or pending, latest manual intent wins.
        if activeAppearanceIntentSource?.isManual == true || pendingAppearanceIntent?.source.isManual == true {
            return
        }

        // Avoid queueing a duplicate scheduled write if an active/queued scheduled intent
        // with the same target is still valid under the current schedule version.
        let hasValidActiveScheduledWrite = isSwitchingAppearance
            && activeAppearanceIntentTarget == eval.effectiveTarget
            && (activeAppearanceIntentSource.map { isScheduledIntentStillValid($0) } ?? false)
        let hasValidPendingScheduledWrite = pendingAppearanceIntent.map {
            $0.target == eval.effectiveTarget && isScheduledIntentStillValid($0.source)
        } ?? false
        if hasValidActiveScheduledWrite || hasValidPendingScheduledWrite {
            return
        }

        if snapshot.appearance != eval.effectiveTarget {
            enqueueAppearanceWrite(
                target: eval.effectiveTarget,
                source: .scheduleTimer(scheduledFor: now, scheduleVersion: appearanceScheduleConfigVersion)
            )
        }
    }

    private func reconcileObservedAppearanceSnapshot(
        _ snapshot: SystemAppearanceSnapshot,
        treatChangeAsExternal: Bool
    ) {
        guard !isShutDown else { return }
        guard !isSwitchingAppearance, !isSavingAppearanceSchedule else { return }

        let previousAppearance = currentAppearance
        if appearancePolicy != snapshot.policy {
            appearancePolicy = snapshot.policy
            appearanceRevision &+= 1
        }
        if currentAppearance != snapshot.appearance {
            currentAppearance = snapshot.appearance
            appearanceRevision &+= 1
        }
        if let pendingTarget = pendingAutomaticSwitchTarget,
           snapshot.policy != .automatic || snapshot.appearance == pendingTarget {
            pendingAutomaticSwitchTarget = nil
        }

        if isAppearanceScheduleRunning {
            if snapshot.policy == .automatic {
                pauseAppearanceSchedule(.automaticPolicy)
                recordAppearanceControlError(.policyAutomatic)
                return
            }
            if snapshot.policy == .unknown {
                pauseAppearanceSchedule(.unknownPolicy)
                recordAppearanceControlError(.policyUnknown)
                return
            }
        }

        guard treatChangeAsExternal,
              !isBootstrappingAppearance,
              let newAppearance = snapshot.appearance,
              previousAppearance != nil,
              newAppearance != previousAppearance else {
            return
        }

        let uptime = CACurrentMediaTime()
        if let suppression = selfWriteSuppression {
            if suppression.target == newAppearance && uptime <= suppression.untilUptime {
                selfWriteSuppression = nil
                return
            }
            // Appearance explicitly changed away from our self-written target (or window expired),
            // so clear the echo marker immediately and treat this and subsequent changes as genuine.
            selfWriteSuppression = nil
        }

        // Genuine external user change (e.g. Control Center or System Settings).
        if isAppearanceScheduleRunning && snapshot.policy == .fixed {
            updateManualOverrideAfterUserSelection(newAppearance)
        }
    }

    private func updateManualOverrideAfterUserSelection(_ chosenAppearance: SystemAppearance) {
        guard isAppearanceScheduleRunning else { return }
        let now = nowProvider()
        let cal = calendarProvider()
        guard let eval = AppearanceScheduleEngine.evaluate(
            config: appearanceSchedule,
            at: now,
            calendar: cal,
            override: nil
        ) else {
            return
        }

        if chosenAppearance != eval.activeTarget {
            appearanceManualOverride = AppearanceManualOverride(
                appearance: chosenAppearance,
                expiresAt: eval.nextTransition.date
            )
        } else {
            appearanceManualOverride = nil
        }
        persistAppearanceSchedule()
        scheduleNextAppearanceTransition()
    }

    private func invalidateScheduledAppearanceOperations() {
        appearanceScheduleGeneration &+= 1
        appearanceScheduleConfigVersion &+= 1
        appearanceCancelState.updateScheduleConfigVersion(appearanceScheduleConfigVersion)
        appearanceTimerScheduler.cancel()
        if pendingAppearanceIntent?.source.isScheduledAction == true {
            pendingAppearanceIntent = nil
            if activeAppearanceIntentSource?.isManual != true && pendingAppearanceTarget != nil {
                pendingAppearanceTarget = nil
            }
        }
    }

    private func pauseAppearanceSchedule(_ reason: AppearanceSchedulePauseReason) {
        invalidateScheduledAppearanceOperations()
        if appearanceSchedulePauseReason != reason {
            appearanceSchedulePauseReason = reason
            // Expand once on entering paused state so the reason is visible, while still letting
            // the user collapse/expand the drawer freely via toggleMainAppearanceScheduleExpanded().
            isMainAppearanceScheduleExpanded = true
            persistAppearanceSchedule()
        }
    }

    private func persistAppearanceSchedule() {
        AppearanceSchedulePersistence.save(
            config: appearanceSchedule,
            pauseReason: appearanceSchedulePauseReason,
            override: appearanceManualOverride,
            revision: appearanceScheduleRevision,
            to: userDefaults
        )
    }

    private func scheduleNextAppearanceTransition(using precomputed: AppearanceScheduleEvaluation? = nil) {
        appearanceScheduleGeneration &+= 1
        let generation = appearanceScheduleGeneration
        appearanceTimerScheduler.cancel()

        guard !isShutDown, isAppearanceScheduleRunning else { return }
        guard let eval = precomputed ?? currentScheduleEvaluation else { return }

        // If a manual override expires earlier than the local next transition (e.g. after a
        // timezone shift), wake at the override's expiration instant so the local schedule resumes on time.
        let wakeDate = eval.effectiveOverride?.expiresAt ?? eval.nextTransition.date

        appearanceTimerScheduler.schedule(at: wakeDate) { [weak self] in
            self?.handleScheduledAppearanceTimerFired(expectedDate: wakeDate, generation: generation)
        }
    }

    private func handleScheduledAppearanceTimerFired(expectedDate: Date, generation: UInt64) {
        guard !isShutDown, generation == appearanceScheduleGeneration, isAppearanceScheduleRunning else {
            return
        }

        let now = nowProvider()
        if now < expectedDate {
            // Guard against early timer wakeups before the exact boundary.
            scheduleNextAppearanceTransition()
            return
        }

        let snapshot = appearanceControl.readSnapshot()
        if !isSwitchingAppearance && !isSavingAppearanceSchedule {
            currentAppearance = snapshot.appearance
        }
        appearancePolicy = snapshot.policy

        switch snapshot.policy {
        case .automatic:
            pauseAppearanceSchedule(.automaticPolicy)
            recordAppearanceControlError(.policyAutomatic)
            return
        case .unknown:
            pauseAppearanceSchedule(.unknownPolicy)
            recordAppearanceControlError(.policyUnknown)
            return
        case .fixed:
            break
        }

        guard let eval = AppearanceScheduleEngine.evaluate(
            config: appearanceSchedule,
            at: now,
            calendar: calendarProvider(),
            override: appearanceManualOverride
        ) else {
            return
        }

        if appearanceManualOverride != eval.effectiveOverride {
            appearanceManualOverride = eval.effectiveOverride
            persistAppearanceSchedule()
        }

        // Schedule the next strictly future boundary before performing I/O so we never double-fire.
        scheduleNextAppearanceTransition(using: eval)

        // If a manual operation is running concurrently or queued, latest manual intent wins.
        if activeAppearanceIntentSource?.isManual == true || pendingAppearanceIntent?.source.isManual == true {
            return
        }

        if snapshot.appearance == eval.effectiveTarget {
            return
        }

        enqueueAppearanceWrite(
            target: eval.effectiveTarget,
            source: .scheduleTimer(scheduledFor: expectedDate, scheduleVersion: appearanceScheduleConfigVersion)
        )
    }

    private func startSwitchingAppearanceIndicator() {
        switchingIndicatorTask?.cancel()
        switchingIndicatorTask = nil
        if !appearanceControl.usesDirectFastPath {
            if !showSwitchingAppearanceIndicator {
                showSwitchingAppearanceIndicator = true
            }
            return
        }
        // On direct SkyLight fast path, avoid 2ms "正在切换…" text flash, but still show it
        // if a write falls back or takes >120ms.
        switchingIndicatorTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self, self.isSwitchingAppearance else { return }
            if !self.showSwitchingAppearanceIndicator {
                self.showSwitchingAppearanceIndicator = true
            }
            self.switchingIndicatorTask = nil
        }
    }

    private func stopSwitchingAppearanceIndicator() {
        switchingIndicatorTask?.cancel()
        switchingIndicatorTask = nil
        if showSwitchingAppearanceIndicator {
            showSwitchingAppearanceIndicator = false
        }
    }

    private func isScheduledIntentStillValid(_ source: AppearanceWriteSource) -> Bool {
        guard let version = source.scheduleVersion else { return true }
        return isAppearanceScheduleRunning && version == appearanceScheduleConfigVersion
    }

    private func enqueueAppearanceWrite(target: SystemAppearance, source: AppearanceWriteSource) {
        guard !isShutDown else { return }

        // Manual intent always takes precedence over a queued timer trigger.
        if case .scheduleTimer = source, pendingAppearanceIntent?.source.isManual == true {
            return
        }
        if source.isScheduledAction && !isScheduledIntentStillValid(source) {
            return
        }

        appearanceRevision &+= 1
        appearanceRequestID &+= 1
        let reqID = appearanceRequestID
        pendingAppearanceIntent = PendingAppearanceIntent(target: target, source: source, requestID: reqID)
        if source.isManual || (source.isScheduledAction && { if case .scheduleRestore = source { return true }; return false }()) {
            if pendingAppearanceTarget != target {
                pendingAppearanceTarget = target
            }
            if appearanceError != nil {
                recordAppearanceError(nil)
            }
        }

        guard !isSwitchingAppearance else { return }
        isSwitchingAppearance = true
        startSwitchingAppearanceIndicator()
        let service = appearanceControl
        let cancelState = appearanceCancelState
        let needsPermissionGuard = !service.usesDirectFastPath

        Task { [weak self] in
            guard let self else { return }
            while !self.isShutDown, let intent = self.pendingAppearanceIntent {
                self.pendingAppearanceIntent = nil

                // Drop invalidated scheduled intents (e.g. schedule disabled/paused/re-saved before execution).
                if intent.source.isScheduledAction && !self.isScheduledIntentStillValid(intent.source) {
                    continue
                }

                // Re-verify schedule target against current clock before dispatching a queued timer write.
                if case .scheduleTimer = intent.source {
                    guard let liveEval = AppearanceScheduleEngine.evaluate(
                        config: self.appearanceSchedule,
                        at: self.nowProvider(),
                        calendar: self.calendarProvider(),
                        override: self.appearanceManualOverride
                    ), liveEval.effectiveTarget == intent.target else {
                        continue
                    }
                }

                self.activeAppearanceIntentSource = intent.source
                self.activeAppearanceIntentTarget = intent.target

                let writeMode: AppearanceWriteMode
                switch intent.source {
                case .manual(let allowAutomaticOverride):
                    writeMode = allowAutomaticOverride ? .userInteractive : .userInteractiveFixedPolicyOnly
                    if self.pendingAppearanceTarget != intent.target {
                        self.pendingAppearanceTarget = intent.target
                    }
                    if needsPermissionGuard && !self.isRequestingAppearancePermission {
                        self.isRequestingAppearancePermission = true
                    }
                case .scheduleRestore:
                    writeMode = .userInteractiveFixedPolicyOnly
                    if self.pendingAppearanceTarget != intent.target {
                        self.pendingAppearanceTarget = intent.target
                    }
                    if needsPermissionGuard && !self.isRequestingAppearancePermission {
                        self.isRequestingAppearancePermission = true
                    }
                case .scheduleTimer:
                    writeMode = .backgroundScheduled
                }

                let isCancelled: @Sendable () -> Bool
                if let version = intent.source.scheduleVersion {
                    isCancelled = { cancelState.isScheduledWriteCancelled(version: version) }
                } else {
                    isCancelled = { cancelState.isShutDown() }
                }

                let outcome: (error: AppearanceControlError?, observed: SystemAppearanceSnapshot, didWrite: Bool) = await Task.detached(priority: .userInitiated) {
                    if isCancelled() {
                        return (nil, service.readSnapshot(), false)
                    }
                    let preSnap = service.readSnapshot()
                    if writeMode.requiresFixedPolicy {
                        switch preSnap.policy {
                        case .automatic:
                            return (.policyAutomatic, preSnap, false)
                        case .unknown:
                            return (.policyUnknown, preSnap, false)
                        case .fixed:
                            if preSnap.appearance == intent.target {
                                return (nil, preSnap, false)
                            }
                        }
                    } else if preSnap.policy != .automatic, preSnap.appearance == intent.target {
                        return (nil, preSnap, false)
                    }
                    let err = service.setAppearance(intent.target, mode: writeMode, isCancelled: isCancelled)
                    let cancelledAfter = isCancelled()
                    return (cancelledAfter ? nil : err, service.readSnapshot(), !cancelledAfter && err == nil)
                }.value

                if self.isRequestingAppearancePermission {
                    self.isRequestingAppearancePermission = false
                }
                self.activeAppearanceIntentSource = nil
                self.activeAppearanceIntentTarget = nil

                guard !self.isShutDown else {
                    self.pendingAppearanceIntent = nil
                    if self.pendingAppearanceTarget != nil {
                        self.pendingAppearanceTarget = nil
                    }
                    self.stopSwitchingAppearanceIndicator()
                    self.isSwitchingAppearance = false
                    return
                }

                self.appearanceRevision &+= 1
                if self.currentAppearance != outcome.observed.appearance {
                    self.currentAppearance = outcome.observed.appearance
                }
                if self.appearancePolicy != outcome.observed.policy {
                    self.appearancePolicy = outcome.observed.policy
                }

                // If a scheduled write became stale while in flight (e.g. schedule was turned off),
                // keep the observed state synced and skip post-write schedule side effects.
                if intent.source.isScheduledAction && !self.isScheduledIntentStillValid(intent.source) {
                    continue
                }

                // Drop stale results if a newer user intent arrived while this write was executing.
                let hasNewerIntent = (self.pendingAppearanceIntent != nil)
                    || (intent.requestID != self.appearanceRequestID)

                if let error = outcome.error {
                    if hasNewerIntent {
                        continue
                    }
                    if self.pendingAppearanceTarget != nil {
                        self.pendingAppearanceTarget = nil
                    }
                    self.stopSwitchingAppearanceIndicator()
                    self.isSwitchingAppearance = false

                    // Unconfirmed manual click whose system switched into Automatic before write:
                    // return cleanly to the confirmation prompt without overriding Automatic.
                    if case .manual(let allowAutomaticOverride) = intent.source,
                       !allowAutomaticOverride,
                       error == .policyAutomatic {
                        if self.isAppearanceScheduleRunning {
                            self.pauseAppearanceSchedule(.automaticPolicy)
                        }
                        self.pendingAutomaticSwitchTarget = intent.target
                        return
                    }

                    if intent.source.isScheduledAction {
                        switch error {
                        case .permissionDenied:
                            self.pauseAppearanceSchedule(.permissionDenied)
                        case .policyAutomatic:
                            self.pauseAppearanceSchedule(.automaticPolicy)
                        case .policyUnknown:
                            self.pauseAppearanceSchedule(.unknownPolicy)
                        default:
                            if outcome.observed.policy == .automatic {
                                self.pauseAppearanceSchedule(.automaticPolicy)
                            } else if outcome.observed.policy == .unknown {
                                self.pauseAppearanceSchedule(.unknownPolicy)
                            }
                        }
                    } else if self.isAppearanceScheduleRunning {
                        if error == .permissionDenied {
                            self.pauseAppearanceSchedule(.permissionDenied)
                        } else if outcome.observed.policy == .automatic {
                            self.pauseAppearanceSchedule(.automaticPolicy)
                        } else if outcome.observed.policy == .unknown {
                            self.pauseAppearanceSchedule(.unknownPolicy)
                        }
                    }

                    self.recordAppearanceControlError(error)
                    return
                }

                // Write succeeded. Suppress the delayed OS theme-change echo from our own write.
                if outcome.didWrite {
                    self.selfWriteSuppression = (target: intent.target, untilUptime: CACurrentMediaTime() + 1.5)
                }

                if !hasNewerIntent {
                    if self.appearanceError != nil {
                        self.recordAppearanceError(nil)
                    }
                    switch intent.source {
                    case .manual:
                        if self.isAppearanceScheduleRunning {
                            if outcome.observed.policy == .fixed {
                                self.updateManualOverrideAfterUserSelection(intent.target)
                            } else if outcome.observed.policy == .automatic {
                                self.pauseAppearanceSchedule(.automaticPolicy)
                            } else if outcome.observed.policy == .unknown {
                                self.pauseAppearanceSchedule(.unknownPolicy)
                            }
                        }
                    case .scheduleRestore:
                        if self.appearanceManualOverride != nil {
                            self.appearanceManualOverride = nil
                            self.persistAppearanceSchedule()
                        }
                        self.reconcileAppearanceSchedule(reason: .scheduleRestored)
                    case .scheduleTimer:
                        break
                    }
                }
            }

            if self.pendingAppearanceTarget != nil {
                self.pendingAppearanceTarget = nil
            }
            self.stopSwitchingAppearanceIndicator()
            if self.isSwitchingAppearance {
                self.isSwitchingAppearance = false
            }
            self.activeAppearanceIntentSource = nil
            self.activeAppearanceIntentTarget = nil
        }
    }
}
