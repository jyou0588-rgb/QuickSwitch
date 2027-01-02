import Foundation

enum SystemAppearance: String, Equatable, Codable, Sendable {
    case light
    case dark

    var displayName: String {
        switch self {
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    var toggled: SystemAppearance {
        self == .dark ? .light : .dark
    }
}

enum SystemAppearancePolicy: String, Equatable, Sendable {
    case fixed
    case automatic
    case unknown
}

struct SystemAppearanceSnapshot: Equatable, Sendable {
    let appearance: SystemAppearance?
    let policy: SystemAppearancePolicy
}

enum AppearanceSchedulePauseReason: String, Equatable, Sendable {
    case automaticPolicy
    case unknownPolicy
    case permissionDenied

    var shortStatus: String {
        switch self {
        case .automaticPolicy: return "定时已暂停 · 系统自动"
        case .unknownPolicy: return "定时已暂停 · 策略未知"
        case .permissionDenied: return "定时已暂停 · 需要权限"
        }
    }

    var detailMessage: String {
        switch self {
        case .automaticPolicy:
            return "系统已开启自动外观，定时已暂停。"
        case .unknownPolicy:
            return "无法确认系统外观策略，定时已暂停。"
        case .permissionDenied:
            return "未获准控制系统事件，定时已暂停。"
        }
    }
}

struct AppearanceScheduleConfig: Equatable, Sendable {
    static let defaultLightMinutes = 7 * 60   // 07:00
    static let defaultDarkMinutes = 19 * 60   // 19:00

    var isEnabled: Bool
    var lightTimeMinutes: Int
    var darkTimeMinutes: Int

    static let `default` = AppearanceScheduleConfig(
        isEnabled: false,
        lightTimeMinutes: defaultLightMinutes,
        darkTimeMinutes: defaultDarkMinutes
    )

    var hasValidTimes: Bool {
        Self.isValidMinutes(lightTimeMinutes)
            && Self.isValidMinutes(darkTimeMinutes)
            && lightTimeMinutes != darkTimeMinutes
    }

    static func isValidMinutes(_ minutes: Int) -> Bool {
        minutes >= 0 && minutes < 24 * 60
    }
}

struct AppearanceManualOverride: Equatable, Sendable {
    let appearance: SystemAppearance
    let expiresAt: Date
}

struct AppearanceTransition: Equatable, Sendable {
    let date: Date
    let target: SystemAppearance
    let localMinutes: Int
}

struct AppearanceScheduleEvaluation: Equatable, Sendable {
    let activeTarget: SystemAppearance
    let activeTransition: AppearanceTransition
    let nextTransition: AppearanceTransition
    let effectiveOverride: AppearanceManualOverride?

    var effectiveTarget: SystemAppearance {
        effectiveOverride?.appearance ?? activeTarget
    }
}

enum AppearanceScheduleEngine {
    /// Evaluates the daily two-point schedule using local calendar semantics:
    /// - Active interval is [previousTransition, nextTransition).
    /// - Missing local times during spring-forward DST shift forward to the first valid instant.
    /// - Repeated local times during fall-back DST execute once at the first occurrence.
    /// - If both configured times collapse to the exact same instant (e.g. both inside a DST gap),
    ///   the one with the later original local wall-clock time wins and writes only once.
    /// - When a manual override exists across timezone changes, it expires at the earlier of its
    ///   original expiration instant and the new timezone's next transition.
    static func evaluate(
        config: AppearanceScheduleConfig,
        at now: Date,
        calendar: Calendar,
        override: AppearanceManualOverride? = nil
    ) -> AppearanceScheduleEvaluation? {
        guard config.hasValidTimes else { return nil }

        let transitions = resolveTransitions(
            lightMinutes: config.lightTimeMinutes,
            darkMinutes: config.darkTimeMinutes,
            around: now,
            calendar: calendar
        )
        guard !transitions.isEmpty else { return nil }

        guard let activeTransition = transitions.last(where: { $0.date <= now }),
              let nextTransition = transitions.first(where: { $0.date > now }) else {
            return nil
        }

        let resolvedOverride = reconcileOverride(
            override,
            now: now,
            activeTarget: activeTransition.target,
            nextTransitionDate: nextTransition.date
        )

        return AppearanceScheduleEvaluation(
            activeTarget: activeTransition.target,
            activeTransition: activeTransition,
            nextTransition: nextTransition,
            effectiveOverride: resolvedOverride
        )
    }

    static func reconcileOverride(
        _ override: AppearanceManualOverride?,
        now: Date,
        activeTarget: SystemAppearance,
        nextTransitionDate: Date
    ) -> AppearanceManualOverride? {
        guard let override else { return nil }
        guard override.expiresAt.timeIntervalSince1970.isFinite else { return nil }
        let effectiveExpiry = min(override.expiresAt, nextTransitionDate)
        guard effectiveExpiry > now else { return nil }
        guard override.appearance != activeTarget else { return nil }
        return AppearanceManualOverride(appearance: override.appearance, expiresAt: effectiveExpiry)
    }

    static func resolveTransitions(
        lightMinutes: Int,
        darkMinutes: Int,
        around now: Date,
        calendar: Calendar
    ) -> [AppearanceTransition] {
        struct Candidate {
            let dayOffset: Int
            let localMinutes: Int
            let date: Date
            let target: SystemAppearance
        }

        let todayStart = calendar.startOfDay(for: now)
        let specs: [(minutes: Int, target: SystemAppearance)] = [
            (lightMinutes, .light),
            (darkMinutes, .dark)
        ]

        var byInstant: [Date: Candidate] = [:]

        for dayOffset in -2...2 {
            guard let dayAnchor = calendar.date(byAdding: .day, value: dayOffset, to: todayStart) else {
                continue
            }
            let dayStart = calendar.startOfDay(for: dayAnchor)
            let dayComponents = calendar.dateComponents([.year, .month, .day], from: dayStart)

            for spec in specs {
                guard let resolved = resolveLocalWallTime(
                    dayStart: dayStart,
                    dayComponents: dayComponents,
                    minutes: spec.minutes,
                    calendar: calendar
                ) else {
                    continue
                }
                let candidate = Candidate(
                    dayOffset: dayOffset,
                    localMinutes: spec.minutes,
                    date: resolved,
                    target: spec.target
                )
                if let existing = byInstant[resolved] {
                    // When two local times collapse onto the exact same instant (e.g. both inside
                    // a spring-forward gap), prefer the later original local wall-clock time.
                    if (candidate.dayOffset, candidate.localMinutes) > (existing.dayOffset, existing.localMinutes) {
                        byInstant[resolved] = candidate
                    }
                } else {
                    byInstant[resolved] = candidate
                }
            }
        }

        return byInstant.values
            .sorted { lhs, rhs in
                if lhs.date != rhs.date {
                    return lhs.date < rhs.date
                }
                return (lhs.dayOffset, lhs.localMinutes) < (rhs.dayOffset, rhs.localMinutes)
            }
            .map { AppearanceTransition(date: $0.date, target: $0.target, localMinutes: $0.localMinutes) }
    }

    private static func resolveLocalWallTime(
        dayStart: Date,
        dayComponents: DateComponents,
        minutes: Int,
        calendar: Calendar
    ) -> Date? {
        let hour = minutes / 60
        let minute = minutes % 60

        // Check whether the exact wall-clock time exists on this local day (for normal times and
        // fall-back repeated hours). Searching forward from just before the day's start with
        // repeatedTimePolicy: .first guarantees we always pick the FIRST occurrence on fall-back.
        var matching = DateComponents()
        matching.year = dayComponents.year
        matching.month = dayComponents.month
        matching.day = dayComponents.day
        matching.hour = hour
        matching.minute = minute
        matching.second = 0

        let searchAnchor = dayStart.addingTimeInterval(-1)
        if let exact = calendar.nextDate(
            after: searchAnchor,
            matching: matching,
            matchingPolicy: .strict,
            repeatedTimePolicy: .first,
            direction: .forward
        ) {
            return exact
        }

        // The local time does not exist on this day (spring-forward DST gap).
        // Shift forward to the first valid instant after the missing local wall-clock time.
        if let nextValid = firstValidInstantAfterDSTGap(
            dayStart: dayStart,
            dayComponents: dayComponents,
            hour: hour,
            minute: minute,
            calendar: calendar
        ) {
            return nextValid
        }

        // Defensive fallback using Calendar's .nextTime policy.
        return calendar.nextDate(
            after: searchAnchor,
            matching: DateComponents(hour: hour, minute: minute, second: 0),
            matchingPolicy: .nextTime,
            repeatedTimePolicy: .first,
            direction: .forward
        )
    }

    private static func firstValidInstantAfterDSTGap(
        dayStart: Date,
        dayComponents: DateComponents,
        hour: Int,
        minute: Int,
        calendar: Calendar
    ) -> Date? {
        let timeZone = calendar.timeZone
        // Inspect the next DST transition around dayStart (covering midnight gaps too).
        let probeStart = dayStart.addingTimeInterval(-3600)
        guard let transition = timeZone.nextDaylightSavingTimeTransition(after: probeStart) else {
            return nil
        }
        // Verify this transition is a forward jump (offset increases) on the same local day.
        let beforeOffset = timeZone.secondsFromGMT(for: transition.addingTimeInterval(-1))
        let afterOffset = timeZone.secondsFromGMT(for: transition)
        guard afterOffset > beforeOffset else { return nil }

        let transitionDay = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: transition)
        guard transitionDay.year == dayComponents.year,
              transitionDay.month == dayComponents.month,
              transitionDay.day == dayComponents.day else {
            return nil
        }
        // The missing interval ends at `transition` (whose local wall time is the jumped-to time).
        let gapMinutes = (afterOffset - beforeOffset) / 60
        let postGapMinutes = (transitionDay.hour ?? 0) * 60 + (transitionDay.minute ?? 0)
        let preGapMinutes = postGapMinutes - gapMinutes
        let requestedMinutes = hour * 60 + minute
        if requestedMinutes >= preGapMinutes && requestedMinutes < postGapMinutes {
            return transition
        }
        return nil
    }
}

enum AppearanceTimeFormatter {
    private final class FormatterCache: @unchecked Sendable {
        private let lock = NSLock()
        private var shortTimeFormatters: [String: DateFormatter] = [:]
        private var monthDayFormatters: [String: DateFormatter] = [:]

        func shortTimeString(for date: Date, calendar: Calendar, locale: Locale) -> String {
            let key = "\(calendar.identifier)|\(calendar.timeZone.identifier)|\(locale.identifier)"
            lock.lock()
            defer { lock.unlock() }
            let formatter: DateFormatter
            if let cached = shortTimeFormatters[key] {
                formatter = cached
            } else {
                let created = DateFormatter()
                created.calendar = calendar
                created.timeZone = calendar.timeZone
                created.locale = locale
                created.dateStyle = .none
                created.timeStyle = .short
                if shortTimeFormatters.count > 16 {
                    shortTimeFormatters.removeAll(keepingCapacity: true)
                }
                shortTimeFormatters[key] = created
                formatter = created
            }
            return formatter.string(from: date)
        }

        func monthDayString(for date: Date, calendar: Calendar, locale: Locale) -> String {
            let key = "\(calendar.identifier)|\(calendar.timeZone.identifier)|\(locale.identifier)"
            lock.lock()
            defer { lock.unlock() }
            let formatter: DateFormatter
            if let cached = monthDayFormatters[key] {
                formatter = cached
            } else {
                let created = DateFormatter()
                created.calendar = calendar
                created.timeZone = calendar.timeZone
                created.locale = locale
                created.dateFormat = "M/d"
                if monthDayFormatters.count > 16 {
                    monthDayFormatters.removeAll(keepingCapacity: true)
                }
                monthDayFormatters[key] = created
                formatter = created
            }
            return formatter.string(from: date)
        }
    }

    private static let cache = FormatterCache()

    static func dateForPicker(minutes: Int, calendar: Calendar = .autoupdatingCurrent, reference: Date = Date()) -> Date {
        let safeMinutes = min(max(minutes, 0), 24 * 60 - 1)
        let hour = safeMinutes / 60
        let minute = safeMinutes % 60
        // Anchor daily wall-clock time on a DST-free reference date so spring-forward days
        // (e.g. 02:30 in America/New_York on 2027-03-14) never shift the configured daily time.
        for month in [1, 6] {
            var comps = DateComponents()
            comps.calendar = calendar
            comps.timeZone = calendar.timeZone
            comps.year = 2024
            comps.month = month
            comps.day = 15
            comps.hour = hour
            comps.minute = minute
            comps.second = 0
            if let candidate = calendar.date(from: comps) {
                let check = calendar.dateComponents([.hour, .minute], from: candidate)
                if check.hour == hour && check.minute == minute {
                    return candidate
                }
            }
        }
        var fallback = calendar.dateComponents([.year, .month, .day], from: reference)
        fallback.hour = hour
        fallback.minute = minute
        fallback.second = 0
        return calendar.date(from: fallback) ?? reference
    }

    static func minutesFromPicker(_ date: Date, calendar: Calendar = .autoupdatingCurrent) -> Int {
        let comps = calendar.dateComponents([.hour, .minute], from: date)
        let hour = comps.hour ?? 0
        let minute = comps.minute ?? 0
        return min(max(hour * 60 + minute, 0), 24 * 60 - 1)
    }

    static func shortTimeString(for date: Date, calendar: Calendar = .autoupdatingCurrent, locale: Locale = .autoupdatingCurrent) -> String {
        cache.shortTimeString(for: date, calendar: calendar, locale: locale)
    }

    static func shortMinutesString(
        _ minutes: Int,
        calendar: Calendar = .autoupdatingCurrent,
        locale: Locale = .autoupdatingCurrent,
        reference: Date = Date()
    ) -> String {
        let date = dateForPicker(minutes: minutes, calendar: calendar, reference: reference)
        return shortTimeString(for: date, calendar: calendar, locale: locale)
    }

    /// Formats a relative day prefix + system-locale time string.
    /// Never writes "明早" for afternoon/evening/late-night times (only 05:00...11:59 tomorrow).
    static func relativeDateTimeString(
        for targetDate: Date,
        now: Date,
        calendar: Calendar = .autoupdatingCurrent,
        locale: Locale = .autoupdatingCurrent,
        includeTodayPrefix: Bool = false
    ) -> String {
        let timeText = shortTimeString(for: targetDate, calendar: calendar, locale: locale)

        if calendar.isDate(targetDate, inSameDayAs: now) {
            return includeTodayPrefix ? "今天 \(timeText)" : timeText
        }

        let todayStart = calendar.startOfDay(for: now)
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: todayStart),
           calendar.isDate(targetDate, inSameDayAs: tomorrow) {
            let hour = calendar.component(.hour, from: targetDate)
            if hour >= 5 && hour < 12 {
                return "明早 \(timeText)"
            }
            return "明天 \(timeText)"
        }

        if let dayAfterTomorrow = calendar.date(byAdding: .day, value: 2, to: todayStart),
           calendar.isDate(targetDate, inSameDayAs: dayAfterTomorrow) {
            return "后天 \(timeText)"
        }

        let md = cache.monthDayString(for: targetDate, calendar: calendar, locale: locale)
        return "\(md) \(timeText)"
    }
}

struct AppearanceSchedulePersistence {
    private static let enabledKey = "QuickSwitch.appearanceSchedule.enabled"
    private static let lightMinutesKey = "QuickSwitch.appearanceSchedule.lightMinutes"
    private static let darkMinutesKey = "QuickSwitch.appearanceSchedule.darkMinutes"
    private static let pauseReasonKey = "QuickSwitch.appearanceSchedule.pauseReason"
    private static let overrideAppearanceKey = "QuickSwitch.appearanceSchedule.overrideAppearance"
    private static let overrideExpiresAtKey = "QuickSwitch.appearanceSchedule.overrideExpiresAt"
    private static let revisionKey = "QuickSwitch.appearanceSchedule.revision"

    struct LoadedState: Equatable, Sendable {
        let config: AppearanceScheduleConfig
        let pauseReason: AppearanceSchedulePauseReason?
        let override: AppearanceManualOverride?
        let revision: Int
        let wasCorrupted: Bool
    }

    static func load(from userDefaults: UserDefaults) -> LoadedState {
        let hasEnabledKey = userDefaults.object(forKey: enabledKey) != nil
        let rawEnabled = parseBool(userDefaults.object(forKey: enabledKey))
        let rawLight = parseInt(userDefaults.object(forKey: lightMinutesKey))
        let rawDark = parseInt(userDefaults.object(forKey: darkMinutesKey))
        let revision = max(0, parseInt(userDefaults.object(forKey: revisionKey)) ?? 0)
        let incrementedRevision = nextRevision(after: revision)

        let hasAnyScheduleData = hasEnabledKey
            || userDefaults.object(forKey: lightMinutesKey) != nil
            || userDefaults.object(forKey: darkMinutesKey) != nil

        // Fresh launch or upgrade from an earlier version with no appearance schedule keys.
        if !hasAnyScheduleData {
            return LoadedState(
                config: .default,
                pauseReason: nil,
                override: nil,
                revision: 0,
                wasCorrupted: false
            )
        }

        let enabled = rawEnabled ?? false
        let hasInvalidEnabledType = hasEnabledKey && rawEnabled == nil

        let lightValid = rawLight.map(AppearanceScheduleConfig.isValidMinutes) ?? false
        let darkValid = rawDark.map(AppearanceScheduleConfig.isValidMinutes) ?? false
        let timesDistinct = lightValid && darkValid && rawLight != rawDark

        // If schedule was saved as enabled, times and types must be strictly valid.
        if hasInvalidEnabledType || (enabled && !timesDistinct) {
            let safeConfig = AppearanceScheduleConfig.default
            save(
                config: safeConfig,
                pauseReason: nil,
                override: nil,
                revision: incrementedRevision,
                to: userDefaults
            )
            return LoadedState(
                config: safeConfig,
                pauseReason: nil,
                override: nil,
                revision: incrementedRevision,
                wasCorrupted: true
            )
        }

        // If disabled, still sanitize any corrupted time keys back to defaults without flagging alarm
        // unless keys were explicitly malformed.
        let lightMinutes = lightValid ? rawLight! : AppearanceScheduleConfig.defaultLightMinutes
        let darkMinutes: Int
        if darkValid && rawDark != lightMinutes {
            darkMinutes = rawDark!
        } else {
            darkMinutes = lightMinutes == AppearanceScheduleConfig.defaultDarkMinutes
                ? AppearanceScheduleConfig.defaultLightMinutes
                : AppearanceScheduleConfig.defaultDarkMinutes
        }

        let pauseReason: AppearanceSchedulePauseReason?
        if enabled, let rawPauseObj = userDefaults.object(forKey: pauseReasonKey) {
            guard let rawPause = rawPauseObj as? String,
                  let parsedPause = AppearanceSchedulePauseReason(rawValue: rawPause) else {
                let safeConfig = AppearanceScheduleConfig.default
                save(
                    config: safeConfig,
                    pauseReason: nil,
                    override: nil,
                    revision: incrementedRevision,
                    to: userDefaults
                )
                return LoadedState(
                    config: safeConfig,
                    pauseReason: nil,
                    override: nil,
                    revision: incrementedRevision,
                    wasCorrupted: true
                )
            }
            pauseReason = parsedPause
        } else {
            pauseReason = nil
        }

        var manualOverride: AppearanceManualOverride?
        if enabled, pauseReason == nil {
            if let rawApp = userDefaults.string(forKey: overrideAppearanceKey),
               let parsedApp = SystemAppearance(rawValue: rawApp),
               let rawExpiry = parseDouble(userDefaults.object(forKey: overrideExpiresAtKey)),
               rawExpiry.isFinite,
               rawExpiry > 0 {
                manualOverride = AppearanceManualOverride(
                    appearance: parsedApp,
                    expiresAt: Date(timeIntervalSince1970: rawExpiry)
                )
            } else if userDefaults.object(forKey: overrideAppearanceKey) != nil
                        || userDefaults.object(forKey: overrideExpiresAtKey) != nil {
                // Clear malformed override keys while keeping the valid schedule intact.
                userDefaults.removeObject(forKey: overrideAppearanceKey)
                userDefaults.removeObject(forKey: overrideExpiresAtKey)
            }
        }

        let config = AppearanceScheduleConfig(
            isEnabled: enabled,
            lightTimeMinutes: lightMinutes,
            darkTimeMinutes: darkMinutes
        )
        return LoadedState(
            config: config,
            pauseReason: pauseReason,
            override: manualOverride,
            revision: max(0, revision),
            wasCorrupted: false
        )
    }

    static func save(
        config: AppearanceScheduleConfig,
        pauseReason: AppearanceSchedulePauseReason?,
        override: AppearanceManualOverride?,
        revision: Int,
        to userDefaults: UserDefaults
    ) {
        userDefaults.set(config.isEnabled, forKey: enabledKey)
        userDefaults.set(config.lightTimeMinutes, forKey: lightMinutesKey)
        userDefaults.set(config.darkTimeMinutes, forKey: darkMinutesKey)
        userDefaults.set(revision, forKey: revisionKey)

        if config.isEnabled, let pauseReason {
            userDefaults.set(pauseReason.rawValue, forKey: pauseReasonKey)
        } else {
            userDefaults.removeObject(forKey: pauseReasonKey)
        }

        if config.isEnabled, pauseReason == nil, let override {
            userDefaults.set(override.appearance.rawValue, forKey: overrideAppearanceKey)
            userDefaults.set(override.expiresAt.timeIntervalSince1970, forKey: overrideExpiresAtKey)
        } else {
            userDefaults.removeObject(forKey: overrideAppearanceKey)
            userDefaults.removeObject(forKey: overrideExpiresAtKey)
        }
    }

    static func nextRevision(after current: Int) -> Int {
        if current >= 0 && current < Int.max {
            return current + 1
        }
        return 1
    }

    private static func parseBool(_ raw: Any?) -> Bool? {
        guard let raw else { return nil }
        let obj = raw as AnyObject
        guard CFGetTypeID(obj) == CFBooleanGetTypeID() else { return nil }
        return raw as? Bool
    }

    private static func parseInt(_ raw: Any?) -> Int? {
        guard let raw else { return nil }
        let obj = raw as AnyObject
        // Reject CFBoolean BEFORE Swift's NSNumber -> Int bridge (which converts true to 1).
        if CFGetTypeID(obj) == CFBooleanGetTypeID() { return nil }
        if let number = raw as? NSNumber {
            // Reject floating-point numbers (e.g. 420.9) rather than truncating via intValue.
            if CFNumberIsFloatType(number) { return nil }
            let d = number.doubleValue
            guard d.isFinite, d.rounded(.towardZero) == d else { return nil }
            guard d >= Double(Int.min), d <= Double(Int.max) else { return nil }
            return number.intValue
        }
        if let intValue = raw as? Int { return intValue }
        return nil
    }

    private static func parseDouble(_ raw: Any?) -> Double? {
        guard let raw else { return nil }
        let obj = raw as AnyObject
        if CFGetTypeID(obj) == CFBooleanGetTypeID() { return nil }
        if let number = raw as? NSNumber {
            let d = number.doubleValue
            return d.isFinite ? d : nil
        }
        if let doubleValue = raw as? Double, doubleValue.isFinite {
            return doubleValue
        }
        return nil
    }
}

@MainActor
protocol AppearanceScheduleTimerScheduling: AnyObject {
    func schedule(at fireDate: Date, action: @escaping @MainActor @Sendable () -> Void)
    func cancel()
}

private final class TimerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var timer: Timer?

    func replace(with next: Timer?) {
        lock.lock()
        let old = timer
        timer = next
        lock.unlock()
        old?.invalidate()
    }

    deinit {
        replace(with: nil)
    }
}

@MainActor
final class RunLoopAppearanceTimerScheduler: AppearanceScheduleTimerScheduling {
    private let box = TimerBox()

    func schedule(at fireDate: Date, action: @escaping @MainActor @Sendable () -> Void) {
        let timer = Timer(fire: fireDate, interval: 0, repeats: false) { _ in
            Task { @MainActor in
                action()
            }
        }
        timer.tolerance = 1.0
        box.replace(with: timer)
        RunLoop.main.add(timer, forMode: .common)
    }

    func cancel() {
        box.replace(with: nil)
    }
}
