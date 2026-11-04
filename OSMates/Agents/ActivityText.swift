import Foundation
import OSMatesDomain
import OSMatesPresentation

// Ops and tools the app has no words for show as the trail has them (ADR-0107 point 7).
enum ActivityText {
    static func range(_ range: ActivityFilter.Range) -> String {
        switch range {
        case .lastHour: String(localized: "Last Hour")
        case .today: String(localized: "Today")
        case .last7Days: String(localized: "Last 7 Days")
        case .last30Days: String(localized: "Last 30 Days")
        case .all: String(localized: "All")
        }
    }

    static func outcome(_ outcome: ActivityRow.Outcome?) -> String {
        switch outcome {
        case .ok: String(localized: "OK")
        case .refused: String(localized: "Refused")
        case .asked: String(localized: "Asked")
        case .failed: String(localized: "Failed")
        case .cancelled: String(localized: "Cancelled")
        case .changed: String(localized: "Changed")
        case .unreadable: String(localized: "Unreadable")
        case .pending: String(localized: "Running")
        case nil: ""
        }
    }

    static func symbol(_ outcome: ActivityRow.Outcome?) -> String {
        switch outcome {
        case .ok: "checkmark.circle"
        case .refused: "hand.raised"
        case .asked: "questionmark.circle"
        case .failed: "xmark.octagon"
        case .cancelled: "slash.circle"
        case .changed: "exclamationmark.triangle.fill"
        case .unreadable: "doc.badge.ellipsis"
        case .pending: "ellipsis.circle"
        case nil: "circle"
        }
    }

    static func from(_ actor: AuditActor?) -> String {
        guard let actor else { return "" }
        switch actor.kind {
        case .app: return String(localized: "You, in OSMates")
        case .window: return String(localized: "You, in the machine’s window")
        case .osmatesd: return String(localized: "OSMates")
        case .cli:
            return actor.client.map { String(localized: "“\($0)”, on the command line") }
                ?? String(localized: "You, on the command line")
        case .agent: return actor.client.map { "“\($0)”" } ?? String(localized: "An agent")
        case .guest:
            return actor.client.map { String(localized: "A program in the machine, as “\($0)”") }
                ?? String(localized: "A program in the machine")
        case .remote: return String(localized: "OSMates Remote")
        case .device:
            return actor.client.map { String(localized: "You, on “\($0)”") } ?? String(localized: "A paired Mac")
        }
    }

    static func machine(_ machine: AuditMachine?) -> String {
        machine?.name ?? machine?.id?.description ?? ""
    }

    static func action(_ row: ActivityRow) -> String {
        if let tool = row.tool {
            return tool.name
        }
        switch row.kind {
        case .unreadable: return String(localized: "Line \(row.line) of \(row.file) is no record")
        case .file: return String(localized: "The trail began \(row.file)")
        case .gap: return String(localized: "Records could not be written")
        case .prune: return String(localized: "Retention removed a file")
        case .session:
            return row.op == "open" ? String(localized: "Session started") : String(localized: "Session ended")
        case .call, .result, .job, .event: return row.op.map(operation) ?? ""
        }
    }

    // The ops a person reads most; any other shows as the trail names it.
    static func operation(_ op: String) -> String {
        switch op {
        case "created": String(localized: "Created")
        case "deleted": String(localized: "Deleted")
        case "state": String(localized: "State changed")
        case "controlStarted": String(localized: "Took the machine")
        case "controlPaused": String(localized: "You took control")
        case "controlResumed": String(localized: "You gave the machine back")
        case "controlEnded": String(localized: "Gave the machine back")
        case "personTookControl": String(localized: "You used the machine’s window")
        case "recordingOpened": String(localized: "Recording started")
        case "recordingClosed": String(localized: "Recording ended")
        case "recordingRemoved": String(localized: "Recording removed")
        default: op
        }
    }

    static func time(_ date: Date?) -> String {
        date?.formatted(date: .abbreviated, time: .standard) ?? ""
    }

    // To the millisecond, for the inspector.
    static func preciseTime(_ date: Date?) -> String {
        date?.formatted(.dateTime.year().month().day().hour().minute().second().secondFraction(.fractional(3))) ?? ""
    }

    static func value(_ value: AuditValue) -> String {
        switch value {
        case .string(let text): text
        case .integer(let number): String(number)
        case .bool(let flag): flag ? String(localized: "yes") : String(localized: "no")
        case .array(let values): values.map(Self.value).joined(separator: ", ")
        case .object(let members):
            members.keys.sorted().map { "\($0): \(Self.value(members[$0] ?? .string("")))" }
                .joined(separator: ", ")
        }
    }
}
