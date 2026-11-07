import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// A machine window's Network Activity: what the run's filter decided lately, newest first, and the rule a refusal's
// Allow… would add, which the person sees before it is added (ADR-0086 decision 15).
@MainActor
@Observable
public final class NetworkActivityModel {
    public enum Filter: String, Hashable, Sendable, CaseIterable {
        case all, refused
    }

    // A record without a decision is neither allowed nor refused.
    public enum Result: Hashable, Sendable {
        case allowed, refused, unknown
    }

    public struct Row: Identifiable, Hashable, Sendable {
        public var id: UInt64
        public var time: Date
        // The name the guest asked for or sent, else the address.
        public var destination: String
        public var port: UInt16?
        public var result: Result
        public var reason: EgressReason?
        // What Allow… adds; nil where nothing would let it through (ADR-0153).
        public var rule: EgressRule?

        public init(_ record: EgressRecord) {
            id = record.seq
            time = record.time
            destination = record.name ?? record.address ?? ""
            port = record.port
            result =
                switch record.decision {
                case .allowed?: .allowed
                case .refused?: .refused
                case nil: .unknown
                }
            reason = record.reason
            rule = record.allowingRule
        }
    }

    // The selection goes with its row: when the filter hides it or the run's buffer drops it.
    public var filter = Filter.all {
        didSet { rows = Self.rows(of: records, shown: filter) }
    }

    public var selection: Row.ID?
    public private(set) var rows: [Row] = [] {
        didSet {
            if let selection, !rows.contains(where: { $0.id == selection }) {
                self.selection = nil
            }
        }
    }

    // The row whose rule the Allow sheet shows, while it shows.
    public var allowing: Row?
    public private(set) var isAllowing = false
    public private(set) var allowFailure: Explanation?

    @ObservationIgnored private var records: [EgressRecord] = []
    @ObservationIgnored private let read: @MainActor () async -> [EgressRecord]
    @ObservationIgnored private let limited: @MainActor () -> Bool
    @ObservationIgnored private let add: @MainActor (EgressRule) async throws -> Void

    // `isLimited` reads the run's path, which the window's model follows; `allow` adds a rule through osmatesd.
    public init(
        records: [EgressRecord] = [], read: @escaping @MainActor () async -> [EgressRecord],
        isLimited: @escaping @MainActor () -> Bool, allow: @escaping @MainActor (EgressRule) async throws -> Void
    ) {
        self.read = read
        limited = isLimited
        add = allow
        self.records = records
        rows = Self.rows(of: records, shown: .all)
    }

    // The filter sees the run's traffic only while its network access is limited (ADR-0086).
    public var isLimited: Bool {
        limited()
    }

    public var selectedRow: Row? {
        rows.first { $0.id == selection }
    }

    // What shows in the table's place while it has no row. Refused keeps only recorded refusals: a record without a
    // decision is not one.
    public enum Empty: Hashable, Sendable {
        case notLimited, noRefusals, noTraffic
    }

    public var empty: Empty? {
        guard rows.isEmpty else { return nil }
        guard isLimited else { return .notLimited }
        return filter == .refused ? .noRefusals : .noTraffic
    }

    public func refresh() async {
        records = await read()
        rows = Self.rows(of: records, shown: filter)
    }

    // Each second while the window shows.
    public func follow(every interval: Duration = .seconds(1)) async {
        while !Task.isCancelled {
            await refresh()
            try? await Task.sleep(for: interval)
        }
    }

    // A row without a rule asks nothing.
    public func askToAllow(_ id: Row.ID?) {
        guard !isAllowing, let row = rows.first(where: { $0.id == id }), row.rule != nil else { return }
        allowFailure = nil
        allowing = row
    }

    // The sheet stays, with why, when osmatesd refuses the rule.
    public func allow() async {
        guard !isAllowing, let rule = allowing?.rule else { return }
        isAllowing = true
        defer { isAllowing = false }
        do {
            try await add(rule)
            allowing = nil
            allowFailure = nil
        } catch {
            allowFailure = Explanation(error)
        }
    }

    public func cancelAllow() {
        guard !isAllowing else { return }
        allowing = nil
        allowFailure = nil
    }

    static func rows(of records: [EgressRecord], shown filter: Filter) -> [Row] {
        records.reversed().filter { $0.type == .dns || $0.type == .connection }
            .filter { filter == .all || $0.decision == .refused }
            .map(Row.init)
    }
}
