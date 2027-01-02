import AppKit
import SwiftUI

struct SoundControlCard: View {
    @EnvironmentObject private var model: QuickSwitchModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            headerBar

            if model.showingOutputDevices && model.outputDevices.count > 1 {
                outputDevicePickerList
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
    }

    // MARK: - Header: Title + Output Device Pill + Mic Mute Pill

    private var headerBar: some View {
        HStack(spacing: 6) {
            SectionEyebrow("声音控制")

            Spacer(minLength: 4)

            if let device = model.currentOutputDevice {
                OutputDevicePillButton(
                    device: device,
                    canSwitch: model.outputDevices.count > 1,
                    isExpanded: model.showingOutputDevices
                ) {
                    withAnimation(QuickSwitchMotion.drawer) {
                        model.showingOutputDevices.toggle()
                    }
                }
            }

            if model.inputMutePending {
                HStack(spacing: 3) {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 10, weight: .semibold))
                    Text("确认中")
                        .font(.system(size: 10.5, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(
                    Capsule()
                        .fill(Color.primary.opacity(0.065))
                )
            } else if model.hasInputDevice && model.canMuteInput {
                MicMutePillButton(
                    isMuted: model.inputMuted,
                    usesSoftwareGain: model.inputMuteUsesSoftwareGain,
                    deviceName: model.inputDeviceName
                ) {
                    model.toggleInputMute()
                }
            } else if model.hasInputDevice {
                Image(systemName: "mic.badge.xmark")
                    .foregroundStyle(.secondary)
                    .help("无法确认输入增益或设备不支持静音，请在系统设置中检查。")
            }
        }
    }

    // MARK: - Inline Output Device Switcher (Zero Window-Resign Risk)

    private var outputDevicePickerList: some View {
        Group {
            if model.outputDevices.count <= 4 {
                VStack(spacing: 3) {
                    ForEach(model.outputDevices) { device in
                        OutputDeviceRowButton(
                            device: device,
                            isSelected: device.id == model.defaultOutputDeviceID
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
                        ForEach(model.outputDevices) { device in
                            OutputDeviceRowButton(
                                device: device,
                                isSelected: device.id == model.defaultOutputDeviceID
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
                    .frame(maxWidth: 112, alignment: .leading)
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
        .help(canSwitch ? "切换默认音频输出设备" : "当前输出设备：\(device.name)")
    }
}

private struct MicMutePillButton: View {
    let isMuted: Bool
    let usesSoftwareGain: Bool
    let deviceName: String?
    let action: () -> Void
    @StateObject private var hover = HoverState()

    private var helpText: String {
        let name = deviceName ?? "默认输入"
        if usesSoftwareGain {
            return isMuted
                ? "点击恢复麦克风输入音量（\(name)，通过输入增益归零实现，请同时确认会议软件内状态）"
                : "点击将麦克风输入增益降至 0%（\(name)，非硬件静音，请同时确认会议软件内状态）"
        }
        return isMuted ? "点击取消麦克风静音（\(name)）" : "点击静音麦克风（\(name)）"
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Image(systemName: isMuted ? "mic.slash.fill" : "mic.fill")
                    .font(.system(size: 10, weight: .semibold))
                Text(isMuted ? (usesSoftwareGain ? "增益 0%" : "已静音") : "麦")
                    .font(.system(size: 10.5, weight: .medium))
            }
            .foregroundStyle(isMuted ? Color.white : Color.primary.opacity(0.82))
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(
                Capsule()
                    .fill(isMuted ? Color.orange : Color.primary.opacity(hover.isHovered ? 0.10 : 0.065))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(PressScaleButtonStyle(scale: 0.94))
        .onHover { hovering in
            withAnimation(QuickSwitchMotion.hover) {
                hover.isHovered = hovering
            }
        }
        .help(helpText)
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
