import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import Testing

// Network Activity's rows, filter, selection and Allow sheet (ADR-0086 decision 15).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct NetworkActivityModelTests {
    static let machine = VirtualMachineID()

    static func record(
        _ seq: UInt64, _ type: EgressRecord.Kind = .connection, name: String? = nil, address: String? = "203.0.113.9",
        port: UInt16? = 443, decision: EgressRecord.Decision?, reason: EgressReason? = .noRule
    ) -> EgressRecord {
        var record = EgressRecord(
            time: Date(timeIntervalSince1970: Double(seq)), machine: machine, seq: seq, type: type)
        record.name = name
        record.address = type == .connection ? address : nil
        record.port = type == .connection ? port : nil
        record.transport = type == .connection ? "tcp" : nil
        record.nameSource = name != nil && type == .connection ? .serverName : nil
        record.decision = decision
        record.reason = decision == nil ? nil : reason
        return record
    }

    final class Source {
        var records: [EgressRecord]
        var isLimited = true
        var added: [EgressRule] = []
        var failure: (any Error)?
        var release: CheckedContinuation<Void, Never>?
        var holds = false

        init(_ records: [EgressRecord]) {
            self.records = records
        }

        @MainActor
        func model() -> NetworkActivityModel {
            NetworkActivityModel(
                read: { self.records }, isLimited: { self.isLimited },
                allow: { rule in
                    if self.holds {
                        await withCheckedContinuation { self.release = $0 }
                    }
                    if let failure = self.failure { throw failure }
                    self.added.append(rule)
                })
        }
    }

    static let mixed = [
        record(1, .dns, name: "deb.debian.org", decision: .allowed, reason: .rule),
        record(2, .end, decision: nil),
        record(3, name: "cdn.example.net", decision: .refused),
        record(4, .policy, decision: nil),
        record(5, .dns, name: "registry.npmjs.org", decision: nil),
    ]

    @Test func showsNamesAndFlowsNewestFirstWithAThirdResult() async {
        let model = Source(Self.mixed).model()
        await model.refresh()

        #expect(model.rows.map(\.id) == [5, 3, 1])
        #expect(model.rows.map(\.result) == [.unknown, .refused, .allowed])
        #expect(model.rows.map(\.destination) == ["registry.npmjs.org", "cdn.example.net", "deb.debian.org"])
        #expect(model.rows[1].port == 443 && model.rows[1].reason == .noRule)
    }

    // Allow… adds what the record's refusal names, and nothing for what nothing lets through.
    @Test func onlyARefusalHasARule() async {
        let model = Source(Self.mixed + [Self.record(6, address: "127.0.0.1", decision: .refused, reason: .loopback)])
            .model()
        await model.refresh()

        #expect(model.rows.filter { $0.rule != nil }.map(\.id) == [3])
        #expect(model.rows.first { $0.id == 3 }?.rule?.description == "tcp cdn.example.net:443")
    }

    @Test func refusedShowsOnlyRefusals() async {
        let model = Source(Self.mixed).model()
        await model.refresh()

        model.filter = .refused

        #expect(model.rows.map(\.id) == [3])
        model.filter = .all
        #expect(model.rows.count == 3)
    }

    // B-D12: the selection goes with its row, when the filter hides it or the run's buffer drops it.
    @Test func theSelectionGoesWithItsRow() async {
        let source = Source(Self.mixed)
        let model = source.model()
        await model.refresh()
        model.selection = 1

        model.filter = .refused

        #expect(model.selection == nil)
        model.filter = .all
        #expect(model.selection == nil, "a hidden row does not come back selected")
        model.selection = 3
        source.records = Array(Self.mixed.dropFirst(3))
        await model.refresh()
        #expect(model.selection == nil)
        #expect(model.selectedRow == nil)
    }

    @Test func aSelectionTheRowsKeepStays() async {
        let source = Source(Self.mixed)
        let model = source.model()
        await model.refresh()
        model.selection = 3

        source.records.append(Self.record(7, name: "more.example.com", decision: .refused))
        await model.refresh()

        #expect(model.selection == 3)
        #expect(model.selectedRow?.destination == "cdn.example.net")
    }

    @Test func followsTheRunsPath() {
        let source = Source([])
        let model = source.model()
        #expect(model.isLimited)
        source.isLimited = false
        #expect(!model.isLimited)
    }

    // Refused with no refusal says so, whether the buffer is empty or holds only records without a decision.
    @Test func eachEmptyTableSaysWhy() async {
        let source = Source([])
        let model = source.model()
        #expect(model.empty == .noTraffic)
        model.filter = .refused
        #expect(model.empty == .noRefusals)

        source.records = [Self.record(1, .dns, name: "registry.npmjs.org", decision: nil)]
        await model.refresh()
        #expect(model.empty == .noRefusals)
        model.filter = .all
        #expect(model.empty == nil)

        source.isLimited = false
        source.records = []
        await model.refresh()
        #expect(model.empty == .notLimited)
    }

    // B-D10: Allow… asks first, with the rule, and adds it only when the person allows it.
    @Test func allowAsksBeforeItAdds() async {
        let source = Source(Self.mixed)
        let model = source.model()
        await model.refresh()

        model.askToAllow(1)
        #expect(model.allowing == nil, "an allowed row has nothing to add")
        model.askToAllow(3)
        #expect(model.allowing?.id == 3)
        #expect(source.added.isEmpty)

        model.cancelAllow()
        #expect(model.allowing == nil && source.added.isEmpty)

        model.askToAllow(3)
        await model.allow()
        #expect(source.added.map(\.description) == ["tcp cdn.example.net:443"])
        #expect(model.allowing == nil)
    }

    // B-D13: osmatesd's refusal stays in the sheet with why, and the sheet holds while the rule is added.
    @Test func aRefusedRuleKeepsTheSheetWithWhy() async {
        let source = Source(Self.mixed)
        source.failure = ServiceError.invalidInput("The rule is not allowed here.")
        let model = source.model()
        await model.refresh()
        model.askToAllow(3)

        await model.allow()

        #expect(model.allowing?.id == 3)
        #expect(model.allowFailure?.problem.description.contains("not allowed here") == true)
        #expect(!model.isAllowing)
    }

    @Test func aSecondAllowWaitsForTheFirst() async throws {
        let source = Source(Self.mixed)
        source.holds = true
        let model = source.model()
        await model.refresh()
        model.askToAllow(3)

        let first = Task { await model.allow() }
        for _ in 0..<200 where source.release == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(model.isAllowing)
        await model.allow()
        model.cancelAllow()
        #expect(model.allowing?.id == 3, "Cancel waits while the rule is added")
        source.release?.resume()
        await first.value

        #expect(source.added.count == 1)
        #expect(!model.isAllowing && model.allowing == nil)
    }
}
