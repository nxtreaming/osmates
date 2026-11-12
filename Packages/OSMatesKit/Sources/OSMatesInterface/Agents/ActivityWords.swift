import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation

// What Activity and its inspector say of the trail's records; a name the catalog lacks shows as the trail has it
// (ADR-0107 point 7).
public enum ActivityWords {
    public static func range(_ range: ActivityFilter.Range) -> String {
        switch range {
        case .lastHour: String(localized: "Last Hour", bundle: .module)
        case .today: String(localized: "Today", bundle: .module)
        case .last7Days: String(localized: "Last 7 Days", bundle: .module)
        case .last30Days: String(localized: "Last 30 Days", bundle: .module)
        case .all: String(localized: "All", bundle: .module)
        }
    }

    // MARK: - Verify Trail…

    public static func problemsFound(_ count: Int) -> String {
        count == 1
            ? String(localized: "1 Problem Found", bundle: .module)
            : String(localized: "\(count) Problems Found", bundle: .module)
    }

    // The records the check read, by their sequence numbers.
    public static func checkedRecords(_ verification: AuditVerification) -> String {
        guard let first = verification.first else { return String(localized: "None", bundle: .module) }
        let last = verification.last ?? first
        return String(
            localized: "\(first.formatted(.number.grouping(.never))) to \(last.formatted(.number.grouping(.never)))",
            bundle: .module)
    }

    // The times of the first and last records the check read; a time that does not parse shows as the trail wrote it.
    public static func checkedSpan(_ verification: AuditVerification) -> String? {
        guard let from = verification.from else { return nil }
        let to = verification.to ?? from
        let time = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        guard let start = try? time.parse(from), let end = try? time.parse(to) else {
            return String(localized: "\(from) to \(to)", bundle: .module)
        }
        return RecordingWords.span(start, end)
    }

    public static func matchedHeads(_ verification: AuditVerification) -> String {
        String(
            localized: "\(verification.headsMatched.formatted()) of \(verification.headsChecked.formatted())",
            bundle: .module)
    }

    public static func gap(_ gap: AuditGapNote) -> String {
        String(
            localized:
                "\(gap.count.formatted()) records could not be written from \(gap.from) to \(gap.to): \(gap.reason)",
            bundle: .module)
    }

    public static func prune(_ prune: AuditPruneNote) -> String {
        String(
            localized:
                "Records \(prune.first.formatted(.number.grouping(.never))) to \(prune.last.formatted(.number.grouping(.never))) of \(prune.file), removed \(prune.time)",
            bundle: .module)
    }

    // The row's words that the model searches and sorts by.
    public static let rowWords = ActivityRow.Words(action: { action($0) }, from: { from($0) })

    // The client as its signature names it, which Permissions and an agent's question name it by too (ADR-0077
    // point 2); a name a guest program gave stays quoted.
    public static func client(_ name: String, kind: String?, organization: String?) -> String {
        switch kind.flatMap(AgentClient.Kind.init(rawValue:)) {
        case .unidentified: String(localized: "An unidentified program", bundle: .module)
        case .adHoc, .unsigned: String(localized: "\(name) (unverified)", bundle: .module)
        case .team, .apple:
            organization.map { String(localized: "\(name) by \($0)", bundle: .module) } ?? name
        case .remote: String(localized: "Token \(name)", bundle: .module)
        case .guest, nil: name
        }
    }

    public static func client(_ actor: AuditActor) -> String {
        client(actor.client ?? "", kind: actor.clientKind, organization: actor.organization)
    }

    public static func from(_ actor: AuditActor?) -> String {
        guard let actor else { return "" }
        switch actor.kind {
        // The app's App Intents mark their requests (ADR-0180).
        case .app where actor.session == AuditOrigin.shortcuts.rawValue:
            return String(localized: "You, through Shortcuts", bundle: .module)
        case .app: return String(localized: "You, in OSMates", bundle: .module)
        case .window: return String(localized: "You, in the machine’s window", bundle: .module)
        case .osmatesd: return String(localized: "OSMates", bundle: .module)
        case .cli:
            guard actor.client != nil else { return String(localized: "You, on the command line", bundle: .module) }
            return String(localized: "\(client(actor)), on the command line", bundle: .module)
        case .agent:
            return actor.client == nil ? String(localized: "An agent", bundle: .module) : client(actor)
        case .guest:
            return actor.client.map {
                String(localized: "A program in the machine, as “\($0)”", bundle: .module)
            } ?? String(localized: "A program in the machine", bundle: .module)
        case .remote: return String(localized: "OSMates Remote", bundle: .module)
        case .device:
            return actor.client.map { String(localized: "You, on \($0)", bundle: .module) }
                ?? String(localized: "A paired Mac", bundle: .module)
        }
    }

    public static func machine(_ machine: AuditMachine?) -> String {
        machine?.name ?? machine?.id?.description ?? ""
    }

    public static func action(_ row: ActivityRow) -> String {
        if let tool = row.tool {
            return AuditActionWords.tool(tool.name) ?? tool.name
        }
        switch row.kind {
        case .unreadable:
            return String(localized: "Line \(row.line) of \(row.file) is no record", bundle: .module)
        case .file: return String(localized: "The trail began \(row.file)", bundle: .module)
        case .gap: return String(localized: "Records could not be written", bundle: .module)
        case .prune: return String(localized: "Retention removed a file", bundle: .module)
        case .session:
            return row.op == "open"
                ? String(localized: "Session started", bundle: .module)
                : String(localized: "Session ended", bundle: .module)
        case .call, .result, .job, .event: return row.op.map(operation) ?? ""
        }
    }

    public static func operation(_ op: String) -> String {
        AuditActionWords.operation(op) ?? op
    }

    // The time alone for today's rows, which the range Today and Last Hour hold; an earlier day before it.
    public static func time(_ date: Date?, today: Date, calendar: Calendar = .current) -> String {
        guard let date else { return "" }
        let time = date.formatted(date: .omitted, time: .standard)
        if calendar.isDate(date, inSameDayAs: today) {
            return time
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: today),
            calendar.isDate(date, inSameDayAs: yesterday)
        {
            return String(localized: "Yesterday at \(time)", bundle: .module)
        }
        let sameYear = calendar.isDate(date, equalTo: today, toGranularity: .year)
        let day = sameYear ? Date.FormatStyle.dateTime.day().month(.abbreviated) : .dateTime.day().month().year()
        return date.formatted(day.hour().minute().second())
    }

    // To the millisecond, for the inspector.
    public static func preciseTime(_ date: Date?) -> String {
        date?.formatted(.dateTime.year().month().day().hour().minute().second().secondFraction(.fractional(3))) ?? ""
    }

    public static func value(_ value: AuditValue) -> String {
        switch value {
        case .string(let text): text
        case .integer(let number): String(number)
        case .bool(let flag):
            flag ? String(localized: "yes", bundle: .module) : String(localized: "no", bundle: .module)
        case .array(let values): values.map(Self.value).joined(separator: ", ")
        case .object(let members):
            members.keys.sorted().map { "\($0): \(Self.value(members[$0] ?? .string("")))" }
                .joined(separator: ", ")
        }
    }

    public static func recordType(_ type: AuditRecordType) -> String {
        switch type {
        case .call: String(localized: "Call", bundle: .module)
        case .result: String(localized: "Result", bundle: .module)
        case .job: String(localized: "Job", bundle: .module)
        case .event: String(localized: "Event", bundle: .module)
        case .session: String(localized: "Session", bundle: .module)
        case .file: String(localized: "File", bundle: .module)
        case .gap: String(localized: "Gap", bundle: .module)
        case .prune: String(localized: "Retention", bundle: .module)
        }
    }

    // The empty table's words: no record in the range, or none that the filters keep.
    public static var noActivity: String { String(localized: "No Activity", bundle: .module) }

    public static func noActivityDescription(_ range: ActivityFilter.Range) -> String {
        range == .all
            ? String(localized: "What agents and you do with machines shows here.", bundle: .module)
            : String(localized: "Nothing was recorded in this range. Choose a longer one to see more.", bundle: .module)
    }

    public static var capped: String {
        String(
            localized: "This range holds more than 100,000 records. Choose a shorter range to see the oldest.",
            bundle: .module)
    }

    public static func reading(_ records: Int) -> String {
        String(localized: "Reading the trail: \(records) records", bundle: .module)
    }
}
