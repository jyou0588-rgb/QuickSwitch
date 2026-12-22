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
            MenuBarGlyph(size: 16)
        }
        .menuBarExtraStyle(.window)
    }
}

struct MenuBarGlyph: View {
    var size: CGFloat = 16

    var body: some View {
        Image(nsImage: Self.artwork)
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
        .accessibilityLabel("QuickSwitch")
    }

    private static let artwork: NSImage = {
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
            return true
        }
        // A template image adopts the menu bar's foreground color in both appearances.
        image.size = NSSize(width: 16, height: 16)
        image.isTemplate = true
        return image
    }()
}

struct QuickSwitchPanel: View {
    @EnvironmentObject private var model: QuickSwitchModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                MenuBarGlyph(size: 26).frame(width: 30, height: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text("QuickSwitch").font(.headline)
                    Text("桌面与电源").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text("v0.4").font(.caption2).foregroundStyle(.tertiary)
            }

            Divider()

            FeatureRow(title: "隐藏桌面文件图标", detail: "文件保留在原位置", isOn: model.binding(for: .desktopIcons), isPending: model.isPending(.desktopIcons))
            FeatureRow(title: "隐藏桌面小组件", detail: "小组件不会被删除", isOn: model.binding(for: .desktopWidgets), isPending: model.isPending(.desktopWidgets))
            FeatureRow(title: "Dock 自动隐藏", detail: "移到屏幕边缘可唤出", isOn: model.binding(for: .dock), isPending: model.isPending(.dock))

            Divider()

            FeatureRow(title: "合盖不休眠", detail: model.sleepDetail, isOn: model.sleepBinding, isPending: model.changingSleep || model.sleepDisabled == nil)
            if model.hasSleepRule {
                HStack {
                    Text("当前账户已授权").foregroundStyle(.secondary)
                    Spacer()
                    Button("撤销免密授权") { model.revokeSleepRule() }
                        .buttonStyle(.link)
                        .disabled(model.changingSleep || (model.sleepDisabled == true && model.sleepError == nil))
                        .help("请先关闭合盖不休眠，再撤销授权")
                }.font(.caption)
            }
            if let error = model.sleepError {
                Text(error).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            Toggle("登录时启动 QuickSwitch", isOn: model.launchAtLoginBinding)
                .font(.callout)
                .toggleStyle(.switch)
                .controlSize(.small)

            if let status = model.statusMessage {
                Text(status).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                if model.sleepDisabled == true {
                    Label("系统睡眠已禁用", systemImage: "cup.and.saucer.fill")
                        .font(.caption).foregroundStyle(.orange)
                }
                Spacer()
                Button("退出") { NSApplication.shared.terminate(nil) }
                    .disabled(model.changingSleep)
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(width: 330)
        .background {
            if #available(macOS 26.0, *) {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(.clear)
                    .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: 16, style: .continuous).fill(.regularMaterial)
            }
        }
        .onAppear {
            model.refresh()
            DockControl.shared.prepare()
        }
        .task {
            while !Task.isCancelled {
                model.refresh()
                try? await Task.sleep(for: .seconds(2))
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
