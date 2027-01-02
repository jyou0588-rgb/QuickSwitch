import AppKit
import Combine
import CoreGraphics
import IOKit
import IOKit.pwr_mgt

// Swift cannot import the function-like macro in IOPM.h.
// kIOPMMessageClamshellStateChange = iokit_family_msg(sub_iokit_powermanagement, 0x100)
private let clamshellMessage: UInt32 = 0xe0034100
private let clamshellChanged = Notification.Name("QuickSwitch.clamshellChanged")

@MainActor
struct LidDisplaySystem {
    enum Display { case builtInAwake, builtInAsleep, otherOrUnknown }

    var lidClosed: () -> Bool?
    var display: () -> Display
    var observe: (@escaping @MainActor () -> Void) -> AnyCancellable
    var requestSleep: () throws -> Void

    static let live = LidDisplaySystem(
        lidClosed: {
            let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
            guard root != IO_OBJECT_NULL else { return nil }
            defer { IOObjectRelease(root) }
            let value = IORegistryEntryCreateCFProperty(root, kAppleClamshellStateKey as CFString, kCFAllocatorDefault, 0)
            return (value?.takeRetainedValue() as? NSNumber)?.boolValue
        },
        display: {
            // Skip when this user session is switched to the background (Fast User Switching).
            if let session = CGSessionCopyCurrentDictionary() as? [String: Any],
               let onConsole = session[kCGSessionOnConsoleKey as String] as? Bool,
               !onConsole {
                return .otherOrUnknown
            }
            // Online includes mirrors that NSScreen.screens and the active list can omit.
            // Two slots suffice: pmset is only safe with exactly one, unmirrored built-in display.
            var ids = [CGDirectDisplayID](repeating: 0, count: 2)
            var count: UInt32 = 0
            guard CGGetOnlineDisplayList(2, &ids, &count) == .success,
                  count == 1,
                  CGDisplayIsBuiltin(ids[0]) != 0,
                  CGDisplayIsInMirrorSet(ids[0]) == 0 else { return .otherOrUnknown }
            return CGDisplayIsAsleep(ids[0]) != 0 ? .builtInAsleep : .builtInAwake
        },
        observe: { change in
            var tokens = Set<AnyCancellable>()
            let center = NotificationCenter.default
            // Only observe lid state and display topology changes; do not intercept
            // NSWorkspace screen-wake notifications so remote-control tools can wake
            // the display while the lid remains closed.
            Publishers.MergeMany([
                center.publisher(for: clamshellChanged),
                center.publisher(for: NSApplication.didChangeScreenParametersNotification)
            ])
            .receive(on: DispatchQueue.main)
            .sink { _ in change() }
            .store(in: &tokens)

            if let listener = listenForLidChanges() {
                listener.store(in: &tokens)
            } else {
                // Only poll if the OS would not register the notification.
                Timer.publish(every: 2, tolerance: 0.25, on: .main, in: .common)
                    .autoconnect().sink { _ in change() }.store(in: &tokens)
            }
            return AnyCancellable { tokens.removeAll() }
        },
        requestSleep: {
            // Launch without waiting on the UI thread. Verify the actual display state
            // below: pmset can write an error to stderr while still returning zero.
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
            process.arguments = ["displaysleepnow"]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
        }
    )

    static func listenForLidChanges() -> AnyCancellable? {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(root) }
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return nil }
        var token: io_object_t = IO_OBJECT_NULL
        let status = IOServiceAddInterestNotification(port, root, kIOGeneralInterest, { _, _, type, _ in
            guard type == clamshellMessage else { return }
            // No unretained Swift object crosses the IOKit callback boundary.
            NotificationCenter.default.post(name: clamshellChanged, object: nil)
        }, nil, &token)
        guard status == kIOReturnSuccess else {
            IONotificationPortDestroy(port)
            return nil
        }
        IONotificationPortSetDispatchQueue(port, .main)
        return AnyCancellable {
            IOObjectRelease(token)
            IONotificationPortDestroy(port)
        }
    }
}

/// Thread-safe slot with monotonic generation so stale tasks can never clear or fire
/// over a newer task, and `deinit` cancels any in-flight sleep task under strict concurrency.
private final class PendingTaskSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?
    private var generation: UInt64 = 0

    var hasTask: Bool {
        lock.lock()
        defer { lock.unlock() }
        return task != nil
    }

    func replace(_ makeTask: (UInt64) -> Task<Void, Never>) {
        lock.lock()
        generation &+= 1
        let nextGeneration = generation
        let old = task
        task = makeTask(nextGeneration)
        lock.unlock()
        old?.cancel()
    }

    func consumeIfCurrent(_ expected: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard generation == expected, task != nil else { return false }
        task = nil
        return true
    }

    func cancel() {
        lock.lock()
        generation &+= 1
        let old = task
        task = nil
        lock.unlock()
        old?.cancel()
    }

    deinit {
        cancel()
    }
}

/// Runs for the lifetime of the confirmed system setting while the app is open.
@MainActor
final class LidDisplaySleep {
    private let system: LidDisplaySystem
    private let sleepControl: any SleepControlling
    private let settle: Duration
    private let verify: Duration
    private let maxConsecutiveAttempts = 2
    private var observation: AnyCancellable?
    private let pending = PendingTaskSlot()
    private var consecutiveAttempts = 0
    /// Once display sleep has been completed (or retries exhausted) for the current
    /// closed-lid episode, allow subsequent external/remote display wakes until the
    /// lid is reopened or display topology transitions through an external/virtual display.
    private var handledCurrentClosedLid = false
    var onFailure: (() -> Void)?
    var onConfirmed: (() -> Void)?
    var onExternalSleepRestored: (() -> Void)?

    init(system: LidDisplaySystem, sleepControl: any SleepControlling,
         settle: Duration = .milliseconds(450), verify: Duration = .seconds(2)) {
        self.system = system
        self.sleepControl = sleepControl
        self.settle = settle
        self.verify = verify
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != (observation != nil) else { return }
        if enabled {
            observation = system.observe { [weak self] in self?.reconcile() }
            reconcile() // Also handles launching with an already closed lid.
        } else {
            observation = nil
            reset()
        }
    }

    private func reset() {
        pending.cancel()
        consecutiveAttempts = 0
        handledCurrentClosedLid = false
    }

    private func scheduleCheck(after delay: Duration) {
        pending.replace { generation in
            Task { [weak self] in
                do { try await Task.sleep(for: delay) } catch { return }
                guard let self, !Task.isCancelled else { return }
                guard self.pending.consumeIfCurrent(generation) else { return }
                self.reconcile(afterDelay: true)
            }
        }
    }

    private func reconcile(afterDelay: Bool = false) {
        // Re-read all three conditions immediately before every request, including retries.
        guard observation != nil else {
            reset()
            return
        }
        let sleepState = sleepControl.read()
        guard sleepState == true else {
            reset()
            if sleepState == false {
                onExternalSleepRestored?()
            }
            return
        }
        guard system.lidClosed() == true else {
            reset()
            return
        }
        switch system.display() {
        case .otherOrUnknown:
            reset()
            return
        case .builtInAsleep:
            // Keep a scheduled verification in case the screen wakes up again immediately.
            if afterDelay {
                consecutiveAttempts = 0
                handledCurrentClosedLid = true
                onConfirmed?()
            } else if !pending.hasTask {
                // Built-in display is already asleep when lid closes; do not re-sleep later
                // if a remote-control client wakes it and changes resolution.
                handledCurrentClosedLid = true
            }
            return
        case .builtInAwake:
            if handledCurrentClosedLid {
                return
            }
            guard !pending.hasTask else { return }
        }

        if !afterDelay {
            if consecutiveAttempts < maxConsecutiveAttempts {
                scheduleCheck(after: settle)
            }
            return
        }

        guard consecutiveAttempts < maxConsecutiveAttempts else {
            handledCurrentClosedLid = true
            onFailure?()
            return
        }

        consecutiveAttempts += 1
        do {
            try system.requestSleep()
        } catch {
            consecutiveAttempts = maxConsecutiveAttempts
            handledCurrentClosedLid = true
            onFailure?()
            return
        }
        scheduleCheck(after: verify)
    }
}
