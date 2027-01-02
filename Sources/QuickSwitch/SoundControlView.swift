import AppKit
import SwiftUI

struct SoundControlHeaderLayout {
    static func displayWidthWeight(_ text: String) -> Int {
        text.unicodeScalars.reduce(0) { sum, scalar in
            sum + (scalar.isASCII ? 1 : 2)
        }
    }

    static func usesTwoRows(hasOutput: Bool, outputName: String?, inputName: String, hasInput: Bool) -> Bool {
        guard hasOutput else { return false }
        let outWeight = displayWidthWeight(outputName ?? "")
        let inWeight = displayWidthWeight(inputName)
        if !hasInput {
            return outWeight + inWeight > 16
        }
        return outWeight + inWeight > 16
    }
}

struct SoundControlCard: View {
    @EnvironmentObject private var model: QuickSwitchModel

    private var headerOutput: AudioOutputDevice? {
        if let current = model.currentOutputDevice { return current }
        guard model.canSwitchOutputDevice else { return nil }
        return AudioOutputDevice(id: 0, uid: "", name: "选择输出", transportType: 0, isDefault: false)
    }

    private var useTwoRowHeader: Bool {
        SoundControlHeaderLayout.usesTwoRows(
            hasOutput: headerOutput != nil,
            outputName: headerOutput?.name,
            inputName: model.displayedInputDeviceName,
            hasInput: model.hasInputDevice
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            headerBar

            if model.showingOutputDevices && model.canSwitchOutputDevice {
                outputDevicePickerList
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if model.showingInputDevices && (model.canSwitchInputDevice || model.inputSwitchPending) {
                inputDevicePickerList
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }

            systemVolumeSection

            if model.supportsPerAppVolume {
                Divider()
                    .opacity(0.6)
                perAppVolumeSection
            }

            if let error = model.audioError {
                VStack(alignment: .leading, spacing: 4) {
                    ErrorBanner(
                        message: error.message,
                        isWarning: error.isWarning,
                        onDismiss: { model.dismissAudioError() }
                    )
                    if error.needsAudioCapturePermission {
                        Button("前往隐私与安全性 → 录屏与系统音频录制") {
                            model.openAudioCaptureSettings()
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                }
                .transition(.opacity)
            }
        }
        .padding(14)
        .modifier(ClearLiquidGlassCardModifier(cornerRadius: 20, tintOpacity: model.glassTintOpacity))
        .animation(QuickSwitchMotion.drawer, value: model.showingOutputDevices)
        .animation(QuickSwitchMotion.drawer, value: model.showingInputDevices)
        .animation(QuickSwitchMotion.drawer, value: model.pendingMutedInputSwitchTarget?.uid)
    }

    // MARK: - Header: Title + Output Device Pill + Split Mic Control Pill

    @ViewBuilder
    private var headerBar: some View {
        if useTwoRowHeader {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    SectionEyebrow("声音控制")
                    Spacer(minLength: 4)
                    if let device = headerOutput {
                        OutputDevicePillButton(
                            device: device,
                            canSwitch: model.canSwitchOutputDevice,
                            isExpanded: model.showingOutputDevices,
                            maxNameWidth: 184
                        ) {
                            withAnimation(QuickSwitchMotion.drawer) {
                                model.toggleOutputDevicesPicker()
                            }
                        }
                    }
                }

                HStack(spacing: 6) {
                    Text("麦克风")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    micSplitPill(maxNameWidth: (model.inputMuted || model.inputMutePending) ? 118 : 146)
                }
            }
        } else {
            HStack(spacing: 5) {
                SectionEyebrow("声音控制")

                Spacer(minLength: 4)

                if let device = headerOutput {
                    OutputDevicePillButton(
                        device: device,
                        canSwitch: model.canSwitchOutputDevice,
                        isExpanded: model.showingOutputDevices,
                        maxNameWidth: 92
                    ) {
                        withAnimation(QuickSwitchMotion.drawer) {
                            model.toggleOutputDevicesPicker()
                        }
                    }
                }

                micSplitPill(maxNameWidth: headerOutput == nil ? 150 : 78)
            }
        }
    }

    private func micSplitPill(maxNameWidth: CGFloat) -> some View {
        MicControlPill(
            hasInputDevice: model.hasInputDevice,
            canMute: model.canMuteInput,
            isMuted: model.inputMuted,
            usesSoftwareGain: model.inputMuteUsesSoftwareGain,
            isMutePending: model.inputMutePending,
            isSwitchPending: model.inputSwitchPending,
            canSwitchDevice: model.canSwitchInputDevice,
            isExpanded: model.showingInputDevices,
            enumerationFailed: model.inputDeviceEnumerationFailed,
            defaultMissingFromList: model.defaultInputMissingFromList,
            deviceName: model.displayedInputDeviceName,
            maxNameWidth: maxNameWidth,
            onToggleMute: {
                model.toggleInputMute()
            },
            onTogglePicker: {
                withAnimation(QuickSwitchMotion.drawer) {
                    model.toggleInputDevicesPicker()
                }
            }
        )
    }

    // MARK: - Inline Output Device Switcher (Zero Window-Resign Risk)

    private var outputDevicePickerList: some View {
        let currentOutput = model.currentOutputDevice
        return Group {
            if model.outputDevices.count <= 4 {
                VStack(spacing: 3) {
                    ForEach(model.outputDevices, id: \.uid) { device in
                        OutputDeviceRowButton(
                            device: device,
                            isSelected: device.id == currentOutput?.id && device.uid == currentOutput?.uid
                        ) {
                            withAnimation(QuickSwitchMotion.drawer) {
                                model.selectOutputDevice(device)
                            }
                        }
                    }
                }
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 3) {
                        ForEach(model.outputDevices, id: \.uid) { device in
                            OutputDeviceRowButton(
                                device: device,
                                isSelected: device.id == currentOutput?.id && device.uid == currentOutput?.uid
                            ) {
                                withAnimation(.easeOut(duration: 0.16)) {
                                    model.selectOutputDevice(device)
                                }
                            }
                        }
                    }
                    .padding(.trailing, 4)
                }
                .frame(maxHeight: 118)
            }
        }
        .padding(6)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.055))
        )
    }

    // MARK: - Inline Input Device Switcher (Zero Window-Resign Risk)

    private var inputDevicePickerList: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text("麦克风（系统默认输入）")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if model.inputSwitchPending {
                    Text("切换中…")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 4)

            if let pendingTarget = model.pendingMutedInputSwitchTarget {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .top, spacing: 5) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.orange)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("切换到其他麦克风后，可能恢复输入声音")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(minWidth: 0, maxWidth: 214, alignment: .leading)
                            Text("目标：\(pendingTarget.name)")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .frame(minWidth: 0, maxWidth: 214, alignment: .leading)
                        }
                    }

                    HStack(spacing: 6) {
                        Spacer(minLength: 0)
                        Button("取消") {
                            withAnimation(QuickSwitchMotion.drawer) {
                                model.cancelPendingInputDeviceSwitch()
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3.5)
                        .background(
                            Capsule()
                                .fill(Color.primary.opacity(0.08))
                        )
                        .disabled(model.isInputOperationPending)

                        Button("切换") {
                            withAnimation(QuickSwitchMotion.drawer) {
                                model.confirmPendingInputDeviceSwitch()
                            }
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3.5)
                        .background(
                            Capsule()
                                .fill(Color.orange)
                        )
                        .disabled(model.isInputOperationPending)
                    }
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(Color.orange.opacity(0.11))
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.75)
                        )
                )
                .transition(.opacity)
            }

            Group {
                if model.inputDevices.count <= 4 {
                    VStack(spacing: 3) {
                        ForEach(model.inputDevices, id: \.uid) { device in
                            inputDeviceRow(device)
                        }
                    }
                } else {
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(spacing: 3) {
                            ForEach(model.inputDevices, id: \.uid) { device in
                                inputDeviceRow(device)
                            }
                        }
                        .padding(.trailing, 4)
                    }
                    .frame(maxHeight: 118)
                }
            }
        }
        .padding(6)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.primary.opacity(0.055))
        )
    }

    private func inputDeviceRow(_ device: AudioInputDevice) -> some View {
        let isSelected = !model.defaultInputMissingFromList
            && device.uid == model.defaultInputDeviceUID
            && device.id == model.defaultInputDeviceID
        let isSwitchingToThis = model.inputSwitchPending
            && model.pendingInputSwitchTargetUID == device.uid
        return InputDeviceRowButton(
            device: device,
            isSelected: isSelected,
            isSwitching: isSwitchingToThis,
            isDisabled: model.isInputOperationPending
        ) {
            withAnimation(QuickSwitchMotion.drawer) {
                model.selectInputDevice(device)
            }
        }
    }

    // MARK: - System Output & Alert Volume Sliders (Plan C)

    private var systemVolumeSection: some View {
        let cutoff = AudioThresholds.outputMuteCutoffDouble
        let outputEffectivelyMuted = model.outputMuted || model.outputVolume < cutoff
        let alertEffectivelyMuted = model.alertVolume < cutoff
        return VStack(spacing: 8) {
            VolumeSliderRow(
                symbol: outputVolumeSymbol,
                symbolTint: outputEffectivelyMuted ? .secondary : .blue,
                label: "主音量",
                value: model.outputVolumeBinding,
                isMuted: outputEffectivelyMuted,
                isEnabled: model.canControlOutputVolume,
                disabledNote: "设备不支持调音",
                onEditingChanged: { model.setOutputSliderEditing($0) },
                onToggleMute: { model.toggleOutputMute() }
            )

            VolumeSliderRow(
                symbol: alertEffectivelyMuted ? "bell.slash.fill" : "bell.fill",
                symbolTint: alertEffectivelyMuted ? .secondary : .indigo,
                label: "提示音",
                value: model.alertVolumeBinding,
                isMuted: alertEffectivelyMuted,
                isEnabled: true,
                disabledNote: nil,
                onEditingChanged: { model.setAlertSliderEditing($0) },
                onToggleMute: { model.toggleAlertMute() }
            )
        }
    }

    private var outputVolumeSymbol: String {
        if model.outputMuted || model.outputVolume < AudioThresholds.outputMuteCutoffDouble {
            return "speaker.slash.fill"
        }
        if model.outputVolume < 0.34 {
            return "speaker.wave.1.fill"
        }
        if model.outputVolume < 0.67 {
            return "speaker.wave.2.fill"
        }
        return "speaker.wave.3.fill"
    }

    // MARK: - Per-App Volume Mixer (Plan A, macOS 14.2+)

    private var perAppVolumeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("应用音量")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if model.hasAdjustedApps {
                    Button("全部恢复") {
                        withAnimation(.easeOut(duration: 0.16)) {
                            model.resetAllAppVolumes()
                        }
                    }
                    .buttonStyle(.link)
                    .font(.system(size: 11))
                }
            }

            if model.audioAppRows.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "waveform")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                    Text("暂无正在播放声音的应用")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                .padding(.vertical, 2)
            } else if model.audioAppRows.count <= 3 {
                VStack(spacing: 7) {
                    ForEach(model.audioAppRows) { row in
                        AppVolumeRow(row: row)
                    }
                }
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(spacing: 7) {
                        ForEach(model.audioAppRows) { row in
                            AppVolumeRow(row: row)
                        }
                    }
                    .padding(.trailing, 4)
                }
                .frame(maxHeight: 118)
            }
        }
    }
}

// MARK: - Subcomponents

private struct OutputDevicePillButton: View {
    let device: AudioOutputDevice
    let canSwitch: Bool
    let isExpanded: Bool
    let maxNameWidth: CGFloat
    let action: () -> Void
    @StateObject private var hover = HoverState()

    var body: some View {
        Button {
            guard canSwitch else { return }
            action()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: device.symbolName)
                    .font(.system(size: 10, weight: .semibold))
                Text(device.name)
                    .font(.system(size: 10.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: maxNameWidth, alignment: .leading)
                if canSwitch {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 180 : 0))
                        .animation(QuickSwitchMotion.drawer, value: isExpanded)
                }
            }
            .foregroundStyle(.primary.opacity(0.85))
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .frame(minHeight: 22)
            .background(
                Capsule()
                    .fill(Color.primary.opacity(isExpanded ? 0.13 : (hover.isHovered && canSwitch ? 0.10 : 0.065)))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(PressScaleButtonStyle(scale: 0.96))
        .disabled(!canSwitch)
        .onHover { hovering in
            withAnimation(QuickSwitchMotion.hover) {
                hover.isHovered = hovering
            }
        }
        .help(canSwitch ? "切换默认音频输出设备（当前：\(device.name)）" : "当前输出设备：\(device.name)")
    }
}

private struct MicControlPill: View {
    let hasInputDevice: Bool
    let canMute: Bool
    let isMuted: Bool
    let usesSoftwareGain: Bool
    let isMutePending: Bool
    let isSwitchPending: Bool
    let canSwitchDevice: Bool
    let isExpanded: Bool
    let enumerationFailed: Bool
    let defaultMissingFromList: Bool
    let deviceName: String
    let maxNameWidth: CGFloat
    let onToggleMute: () -> Void
    let onTogglePicker: () -> Void

    @StateObject private var muteHover = HoverState()
    @StateObject private var pickerHover = HoverState()

    private var isMuteEnabled: Bool {
        hasInputDevice && canMute && !isMutePending && !isSwitchPending && !enumerationFailed
    }

    private var isPickerEnabled: Bool {
        canSwitchDevice && !isMutePending && !isSwitchPending
    }

    private var muteSymbolName: String {
        if isMutePending {
            return "ellipsis"
        }
        if enumerationFailed || !hasInputDevice {
            return "mic.slash"
        }
        if !canMute {
            return "mic.badge.xmark"
        }
        return isMuted ? "mic.slash.fill" : "mic.fill"
    }

    private var muteBadgeText: String? {
        if isMutePending {
            return "确认中"
        }
        if hasInputDevice && canMute && isMuted {
            return usesSoftwareGain ? "增益 0%" : "已静音"
        }
        return nil
    }

    private var muteAccessibilityValue: String {
        if isMutePending {
            return "正在确认麦克风静音状态，当前设备：\(deviceName)"
        }
        if isSwitchPending {
            return "正在切换麦克风，已锁定静音按钮，当前设备：\(deviceName)"
        }
        if enumerationFailed {
            return "无法读取麦克风状态"
        }
        if !hasInputDevice {
            return "无可用麦克风"
        }
        if !canMute {
            return "设备不支持静音或无法核实全部声道：\(deviceName)"
        }
        if isMuted {
            return usesSoftwareGain
                ? "输入增益 0%（非硬件静音），当前设备：\(deviceName)"
                : "已硬件静音，当前设备：\(deviceName)"
        }
        return "未静音，当前设备：\(deviceName)"
    }

    private var muteHelpText: String {
        if isSwitchPending {
            return "正在切换默认麦克风，请稍候（当前：\(deviceName)）"
        }
        if isMutePending {
            return "正在确认麦克风静音状态（\(deviceName)）"
        }
        if enumerationFailed {
            return "无法读取当前麦克风状态，请在系统声音设置中检查。"
        }
        if !hasInputDevice {
            return "当前没有可用的音频输入设备。"
        }
        if !canMute {
            return "无法确认输入增益或设备不支持静音（\(deviceName)），请在系统设置中检查。"
        }
        if usesSoftwareGain {
            return isMuted
                ? "点击恢复麦克风输入音量（\(deviceName)，当前为增益 0%，非硬件静音，请同时确认会议软件内状态）"
                : "点击将麦克风输入增益降至 0%（\(deviceName)，非硬件静音，请同时确认会议软件内状态）"
        }
        return isMuted ? "点击取消麦克风静音（\(deviceName)）" : "点击静音麦克风（\(deviceName)）"
    }

    private var pickerAccessibilityValue: String {
        if isSwitchPending {
            return "切换中，当前已确认默认输入：\(deviceName)"
        }
        if enumerationFailed {
            return "无法读取麦克风列表"
        }
        if !hasInputDevice && !canSwitchDevice {
            return "无可用麦克风"
        }
        if defaultMissingFromList {
            return "当前默认输入状态未确认（\(deviceName)）"
        }
        if canSwitchDevice {
            return "当前默认输入：\(deviceName)，点击展开输入列表"
        }
        return "当前默认输入：\(deviceName)，仅此一台可用输入设备"
    }

    private var pickerHelpText: String {
        if isSwitchPending {
            return "正在切换系统默认麦克风（当前已确认：\(deviceName)）"
        }
        if enumerationFailed {
            return "无法读取系统麦克风列表，请在系统声音设置中检查。"
        }
        if !hasInputDevice && !canSwitchDevice {
            return "当前无可用麦克风。"
        }
        if defaultMissingFromList {
            return canSwitchDevice
                ? "当前默认输入状态暂未确认（\(deviceName)），点击选择可用麦克风。"
                : "当前默认输入状态暂未确认（\(deviceName)）。"
        }
        if canSwitchDevice {
            return "切换系统默认麦克风（当前：\(deviceName)）"
        }
        return "当前默认麦克风：\(deviceName)（仅此一台可用输入设备）"
    }

    private var isHighlightedMuted: Bool {
        hasInputDevice && canMute && isMuted && !isMutePending && !enumerationFailed
    }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onToggleMute) {
                HStack(spacing: 3) {
                    Image(systemName: muteSymbolName)
                        .font(.system(size: 10, weight: .semibold))
                    if let badge = muteBadgeText {
                        Text(badge)
                            .font(.system(size: 10, weight: .semibold))
                            .lineLimit(1)
                    }
                }
                .foregroundStyle(
                    isHighlightedMuted
                        ? Color.white
                        : (isMuteEnabled ? Color.primary.opacity(0.84) : Color.secondary.opacity(0.75))
                )
                .padding(.leading, 7)
                .padding(.trailing, 6)
                .padding(.vertical, 3.5)
                .frame(minWidth: 24, minHeight: 22)
                .background(
                    isHighlightedMuted
                        ? Color.orange
                        : Color.primary.opacity(muteHover.isHovered && isMuteEnabled ? 0.11 : 0.0)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleButtonStyle(scale: 0.94))
            .disabled(!isMuteEnabled)
            .onHover { hovering in
                withAnimation(QuickSwitchMotion.hover) {
                    muteHover.isHovered = hovering
                }
            }
            .accessibilityLabel("静音当前输入")
            .accessibilityValue(muteAccessibilityValue)
            .help(muteHelpText)

            Rectangle()
                .fill(Color.primary.opacity(isHighlightedMuted ? 0.22 : 0.14))
                .frame(width: 1, height: 12)

            Button(action: onTogglePicker) {
                HStack(spacing: 3.5) {
                    Text(deviceName)
                        .font(.system(size: 10.5, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: isSwitchPending ? max(38, maxNameWidth - 44) : maxNameWidth, alignment: .leading)
                    if isSwitchPending {
                        Text("切换中…")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .fixedSize()
                    } else if canSwitchDevice {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 180 : 0))
                            .animation(QuickSwitchMotion.drawer, value: isExpanded)
                    }
                }
                .foregroundStyle(
                    (hasInputDevice || canSwitchDevice) && !enumerationFailed
                        ? Color.primary.opacity(isSwitchPending ? 0.55 : 0.85)
                        : Color.secondary
                )
                .padding(.leading, 6)
                .padding(.trailing, 7)
                .padding(.vertical, 3.5)
                .frame(minHeight: 22)
                .background(
                    Color.primary.opacity(
                        isExpanded
                            ? 0.09
                            : (pickerHover.isHovered && isPickerEnabled ? 0.06 : 0.0)
                    )
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleButtonStyle(scale: 0.96))
            .disabled(!isPickerEnabled)
            .onHover { hovering in
                withAnimation(QuickSwitchMotion.hover) {
                    pickerHover.isHovered = hovering
                }
            }
            .accessibilityLabel("切换系统默认麦克风")
            .accessibilityValue(pickerAccessibilityValue)
            .help(pickerHelpText)
        }
        .background(
            Capsule()
                .fill(Color.primary.opacity(isExpanded ? 0.11 : 0.065))
        )
        .clipShape(Capsule())
    }
}

private struct InputDeviceRowButton: View {
    let device: AudioInputDevice
    let isSelected: Bool
    let isSwitching: Bool
    let isDisabled: Bool
    let action: () -> Void
    @StateObject private var hover = HoverState()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: device.symbolName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .frame(width: 16)
                Text(device.name)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isDisabled && !isSelected ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 0, maxWidth: isSwitching ? 164 : 188, alignment: .leading)
                Spacer(minLength: 4)
                if isSwitching {
                    Text("切换中…")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.secondary)
                } else if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.14) : (hover.isHovered && !isDisabled ? Color.primary.opacity(0.06) : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { hovering in
            withAnimation(QuickSwitchMotion.hover) {
                hover.isHovered = hovering
            }
        }
        .help(isSelected ? "\(device.name)（当前系统默认输入）" : "切换系统默认输入为：\(device.name)")
        .accessibilityLabel(device.name)
        .accessibilityValue(isSwitching ? "切换中" : (isSelected ? "当前默认输入" : "未选中"))
    }
}

private struct OutputDeviceRowButton: View {
    let device: AudioOutputDevice
    let isSelected: Bool
    let action: () -> Void
    @StateObject private var hover = HoverState()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: device.symbolName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .frame(width: 16)
                Text(device.name)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.14) : (hover.isHovered ? Color.primary.opacity(0.06) : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(QuickSwitchMotion.hover) {
                hover.isHovered = hovering
            }
        }
        .help(isSelected ? "\(device.name)（当前系统默认输出）" : "切换系统默认输出为：\(device.name)")
        .accessibilityLabel(device.name)
        .accessibilityValue(isSelected ? "当前默认输出" : "未选中")
    }
}

private struct VolumeSliderRow: View {
    let symbol: String
    let symbolTint: Color
    let label: String
    @Binding var value: Double
    let isMuted: Bool
    let isEnabled: Bool
    let disabledNote: String?
    let onEditingChanged: (Bool) -> Void
    let onToggleMute: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onToggleMute) {
                Image(systemName: symbol)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(isMuted ? Color.secondary : Color.white)
                    .frame(width: 24, height: 24)
                    .background(
                        Circle()
                            .fill(isMuted ? Color.primary.opacity(0.09) : symbolTint)
                    )
                    .contentShape(Circle())
            }
            .buttonStyle(PressScaleButtonStyle(scale: 0.90))
            .disabled(!isEnabled)
            .help(isMuted ? "点击恢复\(label)" : "点击静音\(label)")

            Text(label)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 38, alignment: .leading)

            if isEnabled {
                Slider(value: $value, in: 0.0...1.0, onEditingChanged: onEditingChanged)
                    .controlSize(.small)
                    .tint(symbolTint)

                Text(isMuted ? "静音" : "\(Int(round(value * 100)))%")
                    .font(.system(size: 11, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(isMuted ? .tertiary : .secondary)
                    .frame(width: 34, alignment: .trailing)
            } else {
                Text(disabledNote ?? "不可用")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

private struct AppVolumeRow: View {
    @EnvironmentObject private var model: QuickSwitchModel
    let row: AppAudioRowState

    var body: some View {
        let binding = model.appVolumeBinding(for: row)
        let displayedPercent = Int(round(binding.wrappedValue * 100))

        HStack(spacing: 8) {
            Button {
                model.toggleAppMute(for: row.app)
            } label: {
                ZStack(alignment: .bottomTrailing) {
                    Image(nsImage: model.appIcon(for: row.app))
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 22, height: 22)
                        .opacity(row.isMuted ? 0.42 : 1.0)
                    if row.isMuted {
                        Image(systemName: "speaker.slash.fill")
                            .font(.system(size: 8.5, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(2)
                            .background(Circle().fill(Color.orange))
                            .offset(x: 3, y: 2)
                    }
                }
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressScaleButtonStyle(scale: 0.90))
            .help(row.isMuted ? "点击恢复 \(row.app.name) 声音" : "点击单独静音 \(row.app.name)")

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(row.app.name)
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if row.app.isPlayingAudio && !row.isMuted {
                        Image(systemName: "waveform")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(Color.accentColor.opacity(0.85))
                    }
                    Spacer(minLength: 4)
                    Text(row.isMuted ? "静音" : "\(displayedPercent)%")
                        .font(.system(size: 10.5, weight: .medium))
                        .monospacedDigit()
                        .foregroundStyle(row.isMuted ? .orange : (row.isAdjusted ? Color.accentColor : .secondary))
                }

                Slider(value: binding, in: 0.0...1.0) { editing in
                    model.setAppSliderEditing(editing, for: row.app.id)
                }
                .controlSize(.mini)
                .tint(row.isMuted ? .secondary : .accentColor)
            }
        }
    }
}
