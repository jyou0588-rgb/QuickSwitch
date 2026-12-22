import Foundation
import IOKit

enum SleepControl {
    static func read() -> Bool? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let value = IORegistryEntryCreateCFProperty(service, "SleepDisabled" as CFString, kCFAllocatorDefault, 0)
        return (value?.takeRetainedValue() as? NSNumber)?.boolValue
    }

    static let path = "/private/etc/sudoers.d/quickswitch-sleep-\(getuid())"
    static var installed: Bool { FileManager.default.fileExists(atPath: path) }

    static func authorizationScript(remove: Bool) -> String {
        let prompt = remove ? "移除当前账户的合盖免密授权。" :
            "允许当前账户下的程序免密开关系统睡眠。开启后合盖和闲置均不休眠，退出后仍生效。"
        let rule = "#\(getuid()) ALL=(root) NOPASSWD: /usr/bin/pmset disablesleep 0, /usr/bin/pmset disablesleep 1"
        let shell = remove ? "/bin/rm -f \(path)" : """
        set -eu
        umask 077
        test ! -e \(path)
        tmp=$(/usr/bin/mktemp \(path).XXXXXXXX)
        trap '/bin/rm -f "$tmp"' EXIT
        echo '\(rule)' > "$tmp"
        /usr/sbin/chown root:wheel "$tmp"
        /bin/chmod 0440 "$tmp"
        /usr/sbin/visudo -cf "$tmp" >/dev/null
        /bin/ln "$tmp" \(path)
        if ! /usr/sbin/visudo -c >/dev/null; then
            /bin/rm -f \(path)
            exit 1
        fi
        """
        let escaped = shell.replacingOccurrences(of: "\"", with: "\\\"")
        return """
        try
            do shell script "\(escaped)" with prompt "\(prompt)" with administrator privileges
        on error number -128
            return "cancelled"
        end try
        """
    }

    static func authorize(remove: Bool) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", authorizationScript(remove: remove)]
        let pipe = Pipe()
        process.standardOutput = pipe
        do { try process.run() } catch { return "无法启动系统授权。" }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return "未能修改免密授权，请检查管理员权限。" }
        if String(decoding: output, as: UTF8.self).contains("cancelled") { return "已取消授权。" }
        return nil
    }

    static func apply(_ enabled: Bool) -> String? {
        if !installed, let error = authorize(remove: false) { return error }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        task.arguments = ["-k", "-n", "/usr/bin/pmset", "disablesleep", enabled ? "1" : "0"]
        do { try task.run() } catch { return "无法启动电源设置命令。" }
        task.waitUntilExit()
        guard task.terminationStatus == 0 else {
            return "免密切换失败，请撤销授权后重试。恢复睡眠可在终端运行 sudo pmset disablesleep 0"
        }
        for _ in 0..<10 {
            if read() == enabled { return nil }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return "未能确认睡眠设置，请检查系统状态。"
    }
}
