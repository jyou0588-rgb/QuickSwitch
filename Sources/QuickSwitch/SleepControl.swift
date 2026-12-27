import Foundation
import IOKit
import IOKit.pwr_mgt

protocol SleepControlling: Sendable {
    var installed: Bool { get }
    func read() -> Bool?
    func apply(_ enabled: Bool) -> String?
    func restoreSleepWithAdmin() -> String?
    func revokeRule() -> String?
}

struct LiveSleepControl: SleepControlling {
    var installed: Bool { SleepControl.installed }
    func read() -> Bool? { SleepControl.read() }
    func apply(_ enabled: Bool) -> String? { SleepControl.apply(enabled) }
    func restoreSleepWithAdmin() -> String? { SleepControl.restoreSleepWithAdmin() }
    func revokeRule() -> String? { SleepControl.revokeRule() }
}

enum SleepControl {
    /// Returns `nil` only if `IOPMrootDomain` cannot be accessed.
    /// If the `SleepDisabled` property is absent, macOS treats sleep as enabled (`false`).
    static func read() -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        guard let value = IORegistryEntryCreateCFProperty(service, "SleepDisabled" as CFString, kCFAllocatorDefault, 0) else {
            return false
        }
        return (value.takeRetainedValue() as? NSNumber)?.boolValue ?? false
    }

    static let path = "/private/etc/sudoers.d/quickswitch-sleep-\(getuid())"
    static var installed: Bool { FileManager.default.fileExists(atPath: path) }

    static func authorizationScript(remove: Bool) -> String {
        let prompt = remove
            ? "移除当前账户的合盖免密授权。"
            : "允许当前账户下的程序免密开关系统睡眠。开启后合盖和闲置均不休眠，退出后仍生效。"
        let rule = "#\(getuid()) ALL=(root) NOPASSWD: /usr/bin/pmset disablesleep 0, /usr/bin/pmset disablesleep 1"
        let shell = remove ? "/bin/rm -f \(path)" : """
        set -eu
        umask 077
        tmp=$(/usr/bin/mktemp \(path).XXXXXXXX)
        trap '/bin/rm -f "$tmp"' EXIT
        printf '%s\\n' '\(rule)' > "$tmp"
        /usr/sbin/chown root:wheel "$tmp"
        /bin/chmod 0440 "$tmp"
        /usr/sbin/visudo -cf "$tmp" >/dev/null
        /bin/mv -f "$tmp" \(path)
        if ! /usr/sbin/visudo -c >/dev/null; then
            /bin/rm -f \(path)
            exit 1
        fi
        """
        return appleScript(shell: shell, prompt: prompt)
    }

    static func restoreSleepScript() -> String {
        appleScript(
            shell: "/usr/bin/pmset disablesleep 0",
            prompt: "恢复系统正常睡眠设置（不会安装或修改免密授权）。"
        )
    }

    private static func appleScript(shell: String, prompt: String) -> String {
        let escapedShell = shell
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        let escapedPrompt = prompt
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
        try
            do shell script "\(escapedShell)" with prompt "\(escapedPrompt)" with administrator privileges
        on error number -128
            return "cancelled"
        end try
        """
    }

    private static func runAdminScript(_ script: String, failureMessage: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        do { try process.run() } catch { return "无法启动系统授权。" }
        let output = outPipe.fileHandleForReading.readDataToEndOfFile()
        _ = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return failureMessage }
        if String(decoding: output, as: UTF8.self).contains("cancelled") { return "已取消授权。" }
        return nil
    }

    static func authorize(remove: Bool) -> String? {
        runAdminScript(
            authorizationScript(remove: remove),
            failureMessage: "未能修改免密授权，请检查管理员权限。"
        )
    }

    static func restoreSleepWithAdmin() -> String? {
        if read() == false { return nil }
        if let error = runAdminScript(
            restoreSleepScript(),
            failureMessage: "未能恢复系统睡眠，请检查管理员权限。"
        ) {
            return error
        }
        return waitForState(false, failureMessage: "未能确认系统睡眠已恢复，请检查系统状态。")
    }

    static func revokeRule() -> String? {
        switch read() {
        case false:
            return authorize(remove: true)
        case true:
            return "系统睡眠仍处于禁用状态，请先恢复系统睡眠后再撤销免密授权。"
        case nil:
            return "无法确认系统睡眠是否已恢复，请先恢复系统睡眠后再撤销免密授权。"
        }
    }

    static func apply(_ enabled: Bool) -> String? {
        if !installed {
            if !enabled {
                return restoreSleepWithAdmin()
            }
            if let error = authorize(remove: false) {
                return error
            }
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        task.arguments = ["-n", "/usr/bin/pmset", "disablesleep", enabled ? "1" : "0"]
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return "无法启动电源设置命令。" }
        task.waitUntilExit()
        guard task.terminationStatus == 0 else {
            if !enabled {
                return "免密关闭失败，请前往“设置 → 通用”点击「恢复系统睡眠」，或运行 sudo pmset disablesleep 0。"
            }
            return "免密切换失败，请先确认系统睡眠已恢复，再撤销授权后重试。"
        }
        return waitForState(enabled, failureMessage: "未能确认睡眠设置，请检查系统状态。")
    }

    private static func waitForState(_ expected: Bool, failureMessage: String) -> String? {
        for _ in 0..<10 {
            if read() == expected { return nil }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return failureMessage
    }
}

protocol KeepAwakeControlling: AnyObject, Sendable {
    var isActive: Bool { get }
    @discardableResult
    func start() -> Bool
    func stop()
}

/// Lightweight, permission-free Caffeine mode using native IOKit power assertions.
/// Automatically released when turned off or when QuickSwitch exits.
final class KeepAwakeController: KeepAwakeControlling, @unchecked Sendable {
    private let lock = NSLock()
    private var assertionID: IOPMAssertionID = 0
    private var active = false

    var isActive: Bool {
        lock.lock()
        defer { lock.unlock() }
        return active
    }

    deinit {
        stop()
    }

    @discardableResult
    func start() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !active else { return true }
        var id: IOPMAssertionID = 0
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "QuickSwitch 保持屏幕唤醒" as CFString,
            &id
        )
        guard result == kIOReturnSuccess else { return false }
        assertionID = id
        active = true
        return true
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        guard active else { return }
        IOPMAssertionRelease(assertionID)
        assertionID = 0
        active = false
    }
}
