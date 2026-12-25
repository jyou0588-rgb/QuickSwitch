import AppKit
import SwiftUI

@main
struct QuickSwitchApp: App {
    @StateObject private var model = QuickSwitchModel()

    var body: some Scene {
        MenuBarExtra {
            QuickSwitchPanel()
                .environmentObject(model)
        } label: {
            if model.sleepDisabled == true {
                Image(systemName: "cup.and.saucer.fill")
                    .accessibilityLabel("QuickSwitch（系统睡眠已禁用）")
            } else {
                MenuBarGlyph(size: 16, badged: model.keepAwakeEnabled)
            }
        }
        .menuBarExtraStyle(.window)
    }
}

struct MenuBarGlyph: View {
    var size: CGFloat = 16
    var badged: Bool = false

    var body: some View {
        Image(nsImage: badged ? Self.badgedArtwork : Self.artwork)
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            .accessibilityLabel(badged ? "QuickSwitch（保持亮屏中）" : "QuickSwitch")
    }

    private static let artwork: NSImage = makeArtwork(badged: false)
    private static let badgedArtwork: NSImage = makeArtwork(badged: true)

    private static func makeArtwork(badged: Bool) -> NSImage {
        let image = NSImage(size: NSSize(width: 36, height: 36), flipped: false) { _ in
            NSColor.black.setStroke()
            NSColor.black.setFill()

            let upperTrack = NSBezierPath(roundedRect: NSRect(x: 3, y: 21, width: 30, height: 10), xRadius: 5, yRadius: 5)
            upperTrack.lineWidth = 2.5
            upperTrack.stroke()
            NSBezierPath(ovalIn: NSRect(x: 23, y: 22, width: 8, height: 8)).fill()

            let lowerTrack = NSBezierPath(roundedRect: NSRect(x: 3, y: 5, width: 30, height: 10), xRadius: 5, yRadius: 5)
            lowerTrack.lineWidth = 2.5
            lowerTrack.stroke()
            NSBezierPath(ovalIn: NSRect(x: 5, y: 6, width: 8, height: 8)).fill()

            if badged {
                NSBezierPath(ovalIn: NSRect(x: 27, y: 27, width: 8, height: 8)).fill()
            }
            return true
        }
        image.size = NSSize(width: 16, height: 16)
        image.isTemplate = true
        return image
    }
}

struct QuickSwitchPanel: View {
    @EnvironmentObject private var model: QuickSwitchModel

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.4.1"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                MenuBarGlyph(size: 26).frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text("QuickSwitch").font(.headline)
                    Text("桌面与电源").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text("v\(appVersion)").font(.caption2).foregroundStyle(.tertiary)
            }

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                FeatureRow(
                    title: "隐藏桌面文件图标",
                    detail: "文件保留在原位置",
                    isOn: model.binding(for: .desktopIcons),
                    isPending: model.isPending(.desktopIcons)
                )
                FeatureRow(
                    title: "隐藏桌面小组件",
                    detail: "小组件不会被删除",
                    isOn: model.binding(for: .desktopWidgets),
                    isPending: model.isPending(.desktopWidgets)
                )
                FeatureRow(
                    title: "Dock 自动隐藏",
                    detail: "移到屏幕边缘可唤出",
                    isOn: model.binding(for: .dock),
                    isPending: model.isPending(.dock)
                )
            }

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                FeatureRow(
                    title: "保持亮屏唤醒",
                    detail: model.keepAwakeDetail,
                    isOn: model.keepAwakeBinding,
                    isPending: false
                )

                if model.keepAwakeEnabled {
                    HStack(spacing: 6) {
                        ForEach(KeepAwakeDuration.allCases) { duration in
                            let selected = model.keepAwakeDuration == duration
                            Button(duration.rawValue) {
                                model.selectKeepAwakeDuration(duration)
                            }
                            .buttonStyle(.plain)
                            .font(.caption2)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                Capsule().fill(selected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.06))
                            )
                            .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                        }
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }

                FeatureRow(
                    title: "合盖不休眠",
                    detail: model.sleepDetail,
                    isOn: model.sleepBinding,
                    isPending: model.changingSleep || model.sleepDisabled == nil
                )

                if model.hasSleepRule {
                    let revokeDisabled = model.changingSleep || (model.sleepDisabled == true && model.sleepError == nil)
                    HStack {
                        Text(revokeDisabled && model.sleepDisabled == true ? "关闭合盖不休眠后可撤销授权" : "当前账户已授权")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("撤销免密授权") { model.revokeSleepRule() }
                            .buttonStyle(.link)
                            .disabled(revokeDisabled)
                    }
                    .font(.caption)
                }

                if let error = model.sleepError {
                    ErrorBanner(message: error, isWarning: error == "已取消授权。")
                }
            }
            .animation(.snappy(duration: 0.2), value: model.keepAwakeEnabled)

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 12) {
                    Text("登录时启动 QuickSwitch")
                        .font(.callout)
                    Spacer(minLength: 8)
                    Toggle("登录时启动 QuickSwitch", isOn: model.launchAtLoginBinding)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .fixedSize()
                        .animation(.snappy(duration: 0.18), value: model.launchAtLogin)
                }

                if model.launchAtLoginRequiresApproval {
                    HStack(spacing: 6) {
                        Text("需在系统设置中允许后台启动")
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("前往设置") { model.openLoginItemsSettings() }
                            .buttonStyle(.link)
                    }
                    .font(.caption)
                }

                if let status = model.statusMessage {
                    VStack(alignment: .leading, spacing: 4) {
                        ErrorBanner(message: status, isWarning: false)
                        if model.automationNeedsPermission {
                            Button("前往隐私与安全性 → 自动化") {
                                model.openAutomationSettings()
                            }
                            .buttonStyle(.link)
                            .font(.caption)
                        }
                    }
                }
            }

            HStack {
                if model.sleepDisabled == true {
                    Label("系统睡眠已禁用", systemImage: "cup.and.saucer.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else if model.keepAwakeEnabled {
                    Label("保持亮屏中", systemImage: "sun.max.fill")
                        .font(.caption)
                        .foregroundStyle(.blue)
                }
                Spacer()
                QuitButton(disabled: model.changingSleep)
            }
        }
        .padding(16)
        .frame(width: 336)
        .task {
            model.onPanelOpen()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { break }
                model.refresh()
            }
        }
    }
}

private struct FeatureRow: View {
    let title: String
    let detail: String
    @Binding var isOn: Bool
    let isPending: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.callout)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            Toggle(title, isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .fixedSize()
                .animation(.snappy(duration: 0.18), value: isOn)
                .disabled(isPending)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ErrorBanner: View {
    let message: String
    let isWarning: Bool

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: isWarning ? "info.circle.fill" : "exclamationmark.triangle.fill")
                .font(.caption)
                .padding(.top, 1)
            Text(message)
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(isWarning ? Color.secondary : Color.red)
    }
}

private final class HoverState: ObservableObject {
    @Published var isHovering = false
}

private struct QuitButton: View {
    let disabled: Bool
    @StateObject private var hover = HoverState()

    var body: some View {
        Button("退出") { NSApplication.shared.terminate(nil) }
            .disabled(disabled)
            .buttonStyle(.plain)
            .font(.callout)
            .foregroundStyle(hover.isHovering ? .primary : .secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(hover.isHovering ? Color.primary.opacity(0.08) : Color.clear)
            )
            .onHover { hover.isHovering = $0 }
            .keyboardShortcut("q", modifiers: .command)
    }
}
