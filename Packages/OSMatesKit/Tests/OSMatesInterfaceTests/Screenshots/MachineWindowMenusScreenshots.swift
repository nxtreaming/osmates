import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

@testable import OSMatesInterface

// Part 15's machine window sheets and Network Activity in light and dark, which `make screenshots` writes for the pull
// request: the Take Snapshot sheet's content in each state, Network Activity at its default and smallest size, and its
// Allow sheet, each at its default and smallest size. The Allow sheet is new in this part: the old window added a rule
// without asking, so it has no before image. The Machine, I/O, Dock, Clipboard and Sound menus, the quit question and the sheets' presentation on
// the window do not draw here.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct MachineWindowMenusScreenshots {
    let screenshots = Screenshots()

    static let machine = "ubuntu"
    static let id = VirtualMachineID(UUID(uuidString: "0B6E2D7A-1F3C-4A5B-8C9D-0E1F2A3B4C5D")!)
    static let traits = MachineTraits(engine: .virtualization, system: .linux, origin: .library(isEphemeral: false))

    struct SnapshotState {
        var name: String
        var report: MachineReport
        var includesMemory: Bool?
        var takenName: String?
    }

    static let snapshotStates: [SnapshotState] = [
        SnapshotState(name: "running", report: MachineReport(state: .running)),
        SnapshotState(name: "paused", report: MachineReport(state: .paused, pauseReason: .person)),
        SnapshotState(
            name: "paused-without-memory", report: MachineReport(state: .paused, pauseReason: .person),
            includesMemory: false),
        SnapshotState(name: "stopped", report: MachineReport(state: .stopped)),
        SnapshotState(name: "suspended", report: MachineReport(state: .suspended)),
        SnapshotState(name: "name-taken", report: MachineReport(state: .running), takenName: "before update"),
    ]

    @Test func snapshotSheetInEachState() async throws {
        for state in Self.snapshotStates {
            let taken = state.takenName
            let model = SnapshotSheetModel(
                condition: MachineCondition(state.report, traits: Self.traits), take: { _, _ in },
                names: { taken.map { [$0] } ?? [] })
            await model.readTakenNames()
            if let includesMemory = state.includesMemory {
                model.includesMemory = includesMemory
            }
            if let taken {
                model.name = taken
            }
            let view = SnapshotSheetView(
                model: model, machine: Self.machine, memorySize: 4 << 30, cancel: {}, take: {})
            for (size, small) in Self.sheetSizes(view, smallestWidth: 400) {
                try expectDrawn(
                    await screenshots.shoot(
                        view, surface: "snapshot-sheet", state: state.name, size: size, small: small))
            }
        }
    }

    // MARK: - Network Activity

    static let start = Date(timeIntervalSince1970: 1_793_973_720)

    static func record(
        _ seq: UInt64, _ type: EgressRecord.Kind, name: String? = nil, address: String? = nil, port: UInt16? = nil,
        transport: String = "tcp", nameSource: EgressRecord.NameSource? = nil, decision: EgressRecord.Decision?,
        reason: EgressReason?
    ) -> EgressRecord {
        var record = EgressRecord(time: start.addingTimeInterval(Double(seq) * 3), machine: id, seq: seq, type: type)
        record.name = name
        record.address = address
        record.port = port
        record.transport = type == .connection ? transport : nil
        record.source = type == .connection ? "192.168.64.5" : nil
        record.queryType = type == .dns ? "A" : nil
        record.nameSource = nameSource
        record.decision = decision
        record.reason = reason
        return record
    }

    static let traffic: [EgressRecord] = [
        record(1, .dns, name: "deb.debian.org", decision: .allowed, reason: .rule),
        record(
            2, .connection, name: "deb.debian.org", address: "151.101.2.132", port: 443, nameSource: .serverName,
            decision: .allowed, reason: .rule),
        record(3, .dns, name: "telemetry.example.com", decision: .refused, reason: .noRule),
        record(
            4, .connection, name: "cdn.example.net", address: "93.184.215.14", port: 443, nameSource: .serverName,
            decision: .refused, reason: .noRule),
        record(
            5, .connection, address: "203.0.113.9", port: 123, transport: "udp", decision: .refused, reason: .noRule),
        record(6, .connection, address: "192.168.64.1", port: 8080, decision: .refused, reason: .host),
        record(7, .dns, name: "registry.npmjs.org", decision: nil, reason: nil),
    ]

    struct ActivityState {
        var name: String
        var isFiltered: Bool
        var records: [EgressRecord]
        var filter = NetworkActivityModel.Filter.all
        var selection: UInt64?
    }

    static let activityStates: [ActivityState] = [
        ActivityState(name: "not-limited", isFiltered: false, records: []),
        ActivityState(name: "empty", isFiltered: true, records: []),
        ActivityState(name: "traffic", isFiltered: true, records: traffic),
        ActivityState(name: "refused", isFiltered: true, records: traffic, filter: .refused),
        ActivityState(name: "refused-selected", isFiltered: true, records: traffic, filter: .refused, selection: 4),
        ActivityState(
            name: "nothing-refused", isFiltered: true, records: Array(traffic.prefix(2)) + [traffic[6]],
            filter: .refused),
    ]

    static let activitySizes: [(CGSize, Bool)] = [
        (NetworkActivityView.defaultSize, false), (CGSize(width: 480, height: 240), true),
    ]

    static func activity(_ state: ActivityState) -> NetworkActivityModel {
        let records = state.records
        let isFiltered = state.isFiltered
        let model = NetworkActivityModel(
            records: records, read: { records }, isLimited: { isFiltered }, allow: { _ in })
        model.filter = state.filter
        model.selection = state.selection
        return model
    }

    @Test func networkActivityInEachState() async throws {
        for state in Self.activityStates {
            for (size, small) in Self.activitySizes {
                try expectDrawn(
                    await screenshots.shoot(
                        NetworkActivityView(model: Self.activity(state), machine: Self.machine),
                        surface: "network-activity", state: state.name, size: size, small: small))
            }
        }
    }

    // The sheet Allow… opens, for a name, for this Mac's port, with osmatesd's refusal, and while the rule is added.
    @Test func allowSheetInEachState() async throws {
        let refusal = ServiceError.invalidInput("The allowlist already has 512 rules, the most a machine takes.")
        let cases: [(String, UInt64, (any Error)?, Bool)] = [
            ("name", 3, nil, false), ("flow", 4, nil, false), ("host", 6, nil, false), ("refused", 4, refusal, false),
            ("adding", 4, nil, true),
        ]
        for (name, row, failure, holds) in cases {
            let gate = Gate()
            let model = NetworkActivityModel(
                records: Self.traffic, read: { Self.traffic }, isLimited: { true },
                allow: { _ in
                    if holds { await gate.wait() }
                    if let failure { throw failure }
                })
            model.askToAllow(row)
            let allowing = try #require(model.allowing)
            if failure != nil {
                await model.allow()
            }
            let adding = holds ? Task { await model.allow() } : nil
            if holds {
                await gate.reached()
            }
            let view = AllowDestinationSheet(model: model, row: allowing, machine: Self.machine)
            for (size, small) in Self.sheetSizes(view, smallestWidth: 360) {
                try expectDrawn(
                    await screenshots.shoot(view, surface: "allow-sheet", state: name, size: size, small: small))
            }
            gate.open()
            await adding?.value
        }
    }

    // A sheet's default size is its fitting size; its smallest is its minimum width at the height that width needs.
    static func sheetSizes(_ view: some View, smallestWidth: CGFloat) -> [(CGSize, Bool)] {
        let fitting = NSHostingView(rootView: view).fittingSize
        let narrow = NSHostingView(rootView: view.frame(width: smallestWidth)).fittingSize
        return [(fitting, false), (narrow, true)]
    }

    private func expectDrawn(_ shots: [Screenshots.Shot]) throws {
        try #require(shots.count == Screenshots.Appearance.allCases.count)
        for shot in shots {
            #expect(!shot.windowWasShown, "\(shot.name)")
            #expect(shot.png.count > 1_000, "\(shot.name)")
            #expect(shot.file == nil || screenshots.folder != nil)
        }
    }
}

// Holds an Allow until the screenshot is drawn.
@MainActor
private final class Gate {
    private var waiting: CheckedContinuation<Void, Never>?
    private var arrived: CheckedContinuation<Void, Never>?
    private var isWaiting = false

    func wait() async {
        isWaiting = true
        arrived?.resume()
        arrived = nil
        await withCheckedContinuation { waiting = $0 }
    }

    func reached() async {
        guard !isWaiting else { return }
        await withCheckedContinuation { arrived = $0 }
    }

    func open() {
        waiting?.resume()
        waiting = nil
    }
}
