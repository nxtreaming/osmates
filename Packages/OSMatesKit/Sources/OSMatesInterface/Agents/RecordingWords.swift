import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation

// What Recordings says of a recording and its steps (ADR-0107 point 10).
public enum RecordingWords {
    public static func media(_ media: RecordingMedia) -> String {
        switch media {
        case .screen: String(localized: "Screen", bundle: .module)
        case .video: String(localized: "Video", bundle: .module)
        case .output: String(localized: "Output", bundle: .module)
        case .tree: String(localized: "Tree", bundle: .module)
        case .details: String(localized: "Details", bundle: .module)
        }
    }

    static func symbolName(of media: RecordingMedia, unchanged: Bool) -> String {
        switch media {
        case .screen: unchanged ? "photo.badge.checkmark" : "photo"
        case .video: "film"
        case .output: "terminal"
        case .tree: "list.bullet.indent"
        case .details: "info.circle"
        }
    }

    // One pointer action of the step, in the display's pixels.
    public static func pointer(_ pointer: RecordedPointer) -> String {
        let x = pointer.x.formatted(.number.grouping(.never))
        let y = pointer.y.formatted(.number.grouping(.never))
        switch pointer.action {
        case .move: return String(localized: "Move to \(x), \(y)", bundle: .module)
        case .click:
            let count = pointer.count ?? 1
            return count > 1
                ? String(localized: "Click \(count) times at \(x), \(y)", bundle: .module)
                : String(localized: "Click at \(x), \(y)", bundle: .module)
        case .buttonDown: return String(localized: "Press the button at \(x), \(y)", bundle: .module)
        case .buttonUp: return String(localized: "Release the button at \(x), \(y)", bundle: .module)
        case .scroll: return String(localized: "Scroll at \(x), \(y)", bundle: .module)
        case .drag:
            let endX = (pointer.endX ?? pointer.x).formatted(.number.grouping(.never))
            let endY = (pointer.endY ?? pointer.y).formatted(.number.grouping(.never))
            return String(localized: "Drag from \(x), \(y) to \(endX), \(endY)", bundle: .module)
        }
    }

    // An element of a recorded tree: its name, or its native role when it has none.
    static func element(_ element: AccessibilityElement) -> String {
        element.name.isEmpty ? element.native : element.name
    }

    static func mediaLabel(_ media: RecordingMedia, unchanged: Bool) -> String {
        media == .screen && unchanged ? String(localized: "Screen, unchanged", bundle: .module) : self.media(media)
    }

    public static func reason(_ reason: RecordingCloseReason?) -> String {
        switch reason {
        case .sessionEnded: String(localized: "The agent’s session ended.", bundle: .module)
        case .settingOff: String(localized: "Recording was turned off.", bundle: .module)
        case .machineDeleted: String(localized: "The machine was deleted.", bundle: .module)
        case .rolled:
            String(localized: "It reached a day or 10,000 calls, and the next recording went on.", bundle: .module)
        case .osmatesdExit: String(localized: "OSMates stopped.", bundle: .module)
        case .leftOpen: String(localized: "OSMates stopped before it closed the recording.", bundle: .module)
        case nil: String(localized: "It is still recording.", bundle: .module)
        }
    }

    // The list's Length column: how long it recorded, or that it still records.
    public static func length(_ summary: RecordingSummary) -> String {
        guard let closed = summary.closed else { return String(localized: "Recording", bundle: .module) }
        return Formats.duration(.seconds(max(closed.timeIntervalSince(summary.opened), 0)))
    }

    // As Activity's From names the agent's client.
    static func agent(_ agent: TrajectoryAgent) -> String {
        ActivityWords.client(
            agent.name, kind: agent.extra?.osmates.kind, organization: agent.extra?.osmates.organization)
    }

    // The end shows its date only when it differs from the start's.
    static func span(_ start: Date?, _ end: Date?) -> String {
        guard let start else { return "" }
        let style = Date.FormatStyle.dateTime.year().month(.abbreviated).day().hour().minute().second()
        guard let end, start <= end else { return start.formatted(style) }
        return (start..<end).formatted(.interval.year().month(.abbreviated).day().hour().minute().second())
    }

    // A step's tool or event in Activity's words; the first, which names no event, is the recording's start.
    static func action(_ step: RecordingModel.Step) -> String {
        guard step.isSystem else { return AuditActionWords.tool(step.name) ?? step.name }
        return step.name.isEmpty
            ? String(localized: "Recording started", bundle: .module) : ActivityWords.operation(step.name)
    }

    static func problem(_ error: any Error) -> String {
        Explanation(error).description
    }

    static func screenLabel(_ step: RecordingModel.Step, width: Int, height: Int) -> String {
        step.unchanged
            ? String(
                localized: "Screen of step \(step.id), \(width) by \(height) pixels, unchanged since the step before",
                bundle: .module)
            : String(localized: "Screen of step \(step.id), \(width) by \(height) pixels", bundle: .module)
    }
}
