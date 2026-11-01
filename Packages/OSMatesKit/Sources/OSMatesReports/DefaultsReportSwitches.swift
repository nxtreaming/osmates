import CoreFoundation
import Foundation
import OSMatesApplication
import OSMatesDomain

// The two switches in the app's defaults, absent until the person turns one on (ADR-0126 point 1). A configuration
// profile that forces AllowsReports to false turns both off; a forced true, or a forced value of a switch's own keys,
// turns nothing on. UserDefaults isn't Sendable, so the switches keep the suite's name and resolve it on each call.
public struct DefaultsReportSwitches: ReportSwitches {
    public static let allowsKey = "AllowsReports"
    public static let appDomain = "com.osmates.OSMates"

    public static func sendsKey(_ which: ReportSwitch) -> String {
        switch which {
        case .crashReports: "SendsCrashReports"
        case .usageStatistics: "SendsUsageStatistics"
        }
    }

    public static func sinceKey(_ which: ReportSwitch) -> String {
        switch which {
        case .crashReports: "CrashReportsSince"
        case .usageStatistics: "UsageStatisticsSince"
        }
    }

    private let suite: String?
    private let forced: @Sendable (String) -> Any?

    // The app passes nil, its standard defaults.
    public init(suite: String? = nil, forced: @escaping @Sendable (String) -> Any? = Self.forcedValue) {
        self.suite = suite
        self.forced = forced
    }

    // A value a profile forces in the app's domain, or nil.
    public static func forcedValue(_ key: String) -> Any? {
        guard CFPreferencesAppValueIsForced(key as CFString, appDomain as CFString) else { return nil }
        return CFPreferencesCopyAppValue(key as CFString, appDomain as CFString)
    }

    private var defaults: UserDefaults? {
        guard let suite else { return .standard }
        return UserDefaults(suiteName: suite)
    }

    public var isAllowed: Bool {
        (forced(Self.allowsKey) as? Bool) != false
    }

    // Standard defaults answer with what a profile forces before the person's own value, which alone counts.
    public func since(_ which: ReportSwitch) -> Date? {
        let keys = [Self.sendsKey(which), Self.sinceKey(which)]
        guard isAllowed, keys.allSatisfy({ forced($0) == nil }), let defaults, defaults.bool(forKey: keys[0]) else {
            return nil
        }
        return defaults.object(forKey: keys[1]) as? Date
    }

    public func set(_ which: ReportSwitch, on: Bool, at date: Date) {
        guard let defaults else { return }
        if on, isAllowed {
            defaults.set(true, forKey: Self.sendsKey(which))
            defaults.set(date, forKey: Self.sinceKey(which))
        } else {
            defaults.removeObject(forKey: Self.sendsKey(which))
            defaults.removeObject(forKey: Self.sinceKey(which))
        }
    }
}
