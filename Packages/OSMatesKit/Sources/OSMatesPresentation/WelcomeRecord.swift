import Foundation
import OSMatesDomain

// What the welcome keeps in the app's defaults: whether the person finished it, which a profile or
// `-WelcomeFinished YES` can set too, and the goal they chose (ADR-0236).
public struct WelcomeRecord: Sendable {
    public static let finishedKey = "WelcomeFinished"
    public static let goalKey = "WelcomeGoal"

    // nil is the app's own defaults, as `UserDefaults.standard`.
    private let suite: String?

    public init(suite: String?) {
        self.suite = suite
    }

    public var isFinished: Bool {
        defaults?.bool(forKey: Self.finishedKey) ?? false
    }

    public func markFinished() {
        defaults?.set(true, forKey: Self.finishedKey)
    }

    public var goal: WelcomeGoal? {
        defaults?.string(forKey: Self.goalKey).flatMap(WelcomeGoal.init(rawValue:))
    }

    public func remember(_ goal: WelcomeGoal) {
        defaults?.set(goal.rawValue, forKey: Self.goalKey)
    }

    private var defaults: UserDefaults? {
        UserDefaults(suiteName: suite)
    }
}
