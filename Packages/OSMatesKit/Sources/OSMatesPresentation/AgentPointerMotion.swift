import Foundation
import OSMatesApplication

// How the agent's pointer moves over the machine's window (ADR-0085). The HIG asks for brief, purposeful feedback and
// motion people can do without: a short glide that grows with the distance, a rest that shows where a press lands,
// and a fade instead of a glide with Reduce Motion; nothing waits while nobody can see the window.
public enum AgentPointerMotion {
    public static let shortestGlide = 2.0
    public static let glideBase = Duration.milliseconds(120)
    public static let glideSpeed = 2000.0
    public static let longestGlide = Duration.milliseconds(400)
    public static let restBeforePress = Duration.milliseconds(150)
    public static let fadeIn = Duration.milliseconds(100)
    public static let dragSegment = Duration.milliseconds(80)
    public static let dimsAfter = Duration.seconds(1)
    public static let dimmedOpacity = 0.6

    public enum Motion: Hashable, Sendable {
        case jump
        case fade(Duration)
        case glide(Duration)
    }

    // `distance` in points on screen, nil before the pointer has shown; `animated` false once the budget is spent.
    public static func motion(distance: Double?, reduceMotion: Bool, onScreen: Bool, animated: Bool) -> Motion {
        guard onScreen, animated else { return .jump }
        guard let distance, !reduceMotion else { return .fade(fadeIn) }
        guard distance >= shortestGlide else { return .jump }
        return .glide(min(longestGlide, glideBase + .seconds(distance / glideSpeed)))
    }

    // Each step of a drag's path; with Reduce Motion the pointer takes each point at once.
    public static func dragSegment(reduceMotion: Bool) -> Duration {
        reduceMotion ? .zero : dragSegment
    }

    public static func rest(for cue: AgentPointerCue, onScreen: Bool) -> Duration {
        onScreen && cue.animated && cue.restsBeforeTheAction ? restBeforePress : .zero
    }
}
