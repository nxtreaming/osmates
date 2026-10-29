import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation

// What the Recordings section says of a recording and its steps (ADR-0107 point 10).
enum RecordingText {
    static func media(_ media: RecordingMedia) -> String {
        switch media {
        case .screen: String(localized: "Screen")
        case .video: String(localized: "Video")
        case .output: String(localized: "Output")
        case .tree: String(localized: "Tree")
        case .details: String(localized: "Details")
        }
    }

    static func reason(_ reason: RecordingCloseReason?) -> String {
        switch reason {
        case .sessionEnded: String(localized: "The agent’s session ended.")
        case .settingOff: String(localized: "Recording was turned off.")
        case .machineDeleted: String(localized: "The machine was deleted.")
        case .rolled: String(localized: "It reached a day or 10,000 calls, and the next recording went on.")
        case .osmatesdExit: String(localized: "OSMates stopped.")
        case .leftOpen: String(localized: "OSMates stopped before it closed the recording.")
        case nil: String(localized: "It is still recording.")
        }
    }

    static func size(_ bytes: UInt64) -> String {
        bytes.formatted(.byteCount(style: .file))
    }

    static func ended(_ summary: RecordingSummary) -> String {
        summary.closed?.formatted(date: .abbreviated, time: .shortened) ?? String(localized: "Recording")
    }

    static func steps(_ summary: RecordingSummary) -> String {
        summary.calls.map { $0.formatted() } ?? ""
    }

    static func outcome(_ result: AuditOutcome.Result?) -> String {
        switch result {
        case .ok: String(localized: "OK")
        case .refused: String(localized: "Refused")
        case .asked: String(localized: "Asked")
        case .failed: String(localized: "Failed")
        case .cancelled: String(localized: "Cancelled")
        case nil: ""
        }
    }

    static func pointer(_ pointer: RecordedPointer) -> String {
        let at = "\(pointer.x), \(pointer.y)"
        switch pointer.action {
        case .move: return String(localized: "Move to \(at)")
        case .click:
            return (pointer.count ?? 1) > 1
                ? String(localized: "Click \(pointer.count ?? 1) times at \(at)") : String(localized: "Click at \(at)")
        case .buttonDown: return String(localized: "Press the button at \(at)")
        case .buttonUp: return String(localized: "Release the button at \(at)")
        case .scroll: return String(localized: "Scroll at \(at)")
        case .drag:
            let end = "\(pointer.endX ?? pointer.x), \(pointer.endY ?? pointer.y)"
            return String(localized: "Drag from \(at) to \(end)")
        }
    }

    static func problem(_ error: any Error) -> String {
        Explanation(error).description
    }

    static func screenLabel(_ step: RecordingModel.Step, width: Int, height: Int) -> String {
        step.unchanged
            ? String(
                localized: "Screen of step \(step.id), \(width) by \(height) pixels, unchanged since the step before")
            : String(localized: "Screen of step \(step.id), \(width) by \(height) pixels")
    }
}
