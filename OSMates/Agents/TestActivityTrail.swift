#if DEBUG
    import AppKit
    import Foundation
    import OSMatesApplication
    import OSMatesDomain
    import OSMatesInterface
    import OSMatesPresentation
    import OSMatesStorage
    import SwiftUI
    import Synchronization

    // `rows` calls, the oldest vm_needle, then `tail` calls a second named "tail-<n>", n counting on from `rows`.
    // With `deleted`, a throwaway clone of that name made, used and deleted two days before comes first.
    final class TestActivityTrail: AuditService {
        static let folderKey = "TestActivityTrail"
        static let rowsKey = "TestActivityRows"
        static let tailKey = "TestActivityTail"
        static let deletedKey = "TestActivityDeleted"
        nonisolated static let machines = ["fixture-a", "fixture-b", "fixture-c"]

        // The trail's time while it writes what happened before; unset, now.
        nonisolated private final class Past: Sendable {
            private let set = Mutex<Date?>(nil)

            var date: Date? {
                get { set.withLock { $0 } }
                set { set.withLock { $0 = newValue } }
            }
        }

        private final class Heads: AuditHeads {
            private let heads = Mutex<[AuditHead]>([])

            func publish(_ head: AuditHead) {
                heads.withLock { $0.append(head) }
            }

            func published(from start: Date, to end: Date) async throws -> [AuditHead] {
                heads.withLock { $0 }
            }
        }

        private let reader: AuditReader
        private let ready: Task<Void, Never>

        static func load() -> TestActivityTrail? {
            let defaults = UserDefaults.standard
            guard let path = defaults.string(forKey: folderKey) else { return nil }
            TestActivityJournal.shared?.watchMainThread()
            return TestActivityTrail(
                folder: URL(filePath: path, directoryHint: .isDirectory), rows: defaults.integer(forKey: rowsKey),
                tail: defaults.integer(forKey: tailKey), deleted: defaults.string(forKey: deletedKey))
        }

        private init(folder: URL, rows: Int, tail: Int, deleted: String?) {
            let store = FileAuditStore(folder: folder)
            let heads = Heads()
            let past = Past()
            let trail = AuditTrail(
                store: store, heads: heads,
                identity: AuditTrail.Identity(
                    build: "test", version: "test", processIdentifier: getpid(), account: NSUserName()),
                now: { past.date ?? .now })
            reader = AuditReader(
                store: store, heads: heads, snapshot: { await trail.snapshot() }, machines: trail.machines)
            let isEmpty = (try? store.fileNames().isEmpty) ?? true
            let ids = Self.machines.map { _ in VirtualMachineID() }
            ready = Task {
                await trail.open()
                if isEmpty, let deleted {
                    await Self.clone(deleted, made: .now.addingTimeInterval(-2 * 24 * 60 * 60), past: past, in: trail)
                }
                if isEmpty {
                    for index in 0..<rows {
                        await Self.call(
                            index, String(index), tool: index == 0 ? "vm_needle" : "input_actions", machines: ids,
                            in: trail)
                    }
                }
                guard tail > 0 else { return }
                Task {
                    var index = rows
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(1) / tail)
                        let call = index
                        await Self.call(call, "tail-\(call)", tool: "input_actions", machines: ids, in: trail) {
                            TestActivityJournal.shared?.write("wrote", TestActivityJournal.now, call)
                        }
                        index += 1
                    }
                }
            }
        }

        // Made by an agent, which ran a program in it, then deleted, each a minute apart.
        @concurrent
        private nonisolated static func clone(
            _ name: String, made: Date, past: Past, in trail: AuditTrail
        ) async {
            let configuration = MachineConfiguration(
                name: name, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
                account: GuestAccount(user: "alex"), isEphemeral: true)
            let machine = AuditMachine(id: configuration.id, name: name)
            trail.note(
                .event(
                    VirtualMachineEvent(sequence: 1, machine: configuration.id, name: name, date: made, kind: .created),
                    configuration))
            await written(1, in: trail)
            past.date = made.addingTimeInterval(60)
            let ticket = try? await trail.begin(
                AuditCall(op: "exec", machine: machine), by: actors[0], tool: AuditToolCall(name: "vm_exec", call: "0"))
            await trail.end(ticket, .ok, detail: [:])
            trail.note(
                .event(
                    VirtualMachineEvent(
                        sequence: 2, machine: configuration.id, name: name, date: made.addingTimeInterval(120),
                        kind: .deleted), nil))
            await written(4, in: trail)
            past.date = nil
        }

        // Until `records` more than the file's first are written: a note is written on a task of its own.
        private nonisolated static func written(_ records: UInt64, in trail: AuditTrail) async {
            for _ in 0..<500 {
                if (await trail.snapshot().head?.seq ?? 0) > records { return }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }

        private nonisolated static let actors = [
            AuditActor(kind: .agent, session: "500@1999999990", client: "claude-code", clientKind: "team"),
            AuditActor(kind: .cli, session: "600@1999999990", client: "codex"),
            AuditActor(kind: .app),
        ]

        // Off the main thread, so that `written` runs as soon as the call's line is in the trail.
        @concurrent
        private nonisolated static func call(
            _ index: Int, _ id: String, tool: String, machines ids: [VirtualMachineID], in trail: AuditTrail,
            written: @Sendable () -> Void = {}
        ) async {
            let machine = AuditMachine(id: ids[index % ids.count], name: machines[index % ids.count])
            let ticket = try? await trail.begin(
                AuditCall(op: "perform", machine: machine), by: actors[index % actors.count],
                tool: AuditToolCall(name: tool, call: id))
            written()
            await trail.end(ticket, index % 10 == 9 ? AuditOutcome(.refused, error: "notAllowed") : .ok, detail: [:])
        }

        func auditRecords(_ query: AuditQuery) async throws -> AuditPage {
            await ready.value
            let page = try await reader.auditRecords(query)
            if query.newestFirst, query.before == nil {
                TestActivityJournal.shared?.write("page", TestActivityJournal.now)
            }
            return page
        }

        func auditMachines() async throws -> [AuditedMachine] {
            await ready.value
            return try await reader.auditMachines()
        }

        func verifyAudit() async throws -> AuditVerification {
            await ready.value
            return try await reader.verifyAudit()
        }
    }

    // The lines AgentActivityUITests.Journal parses, times in seconds since 1970.
    nonisolated final class TestActivityJournal: Sendable {
        static let key = "TestActivityJournal"
        static let shared = UserDefaults.standard.string(forKey: key).flatMap {
            TestActivityJournal(file: URL(filePath: $0))
        }

        static var now: Double { Date.now.timeIntervalSince1970 }

        private let handle: FileHandle
        private let queue = DispatchQueue(label: "com.osmates.OSMates.test-activity-journal")

        private init?(file: URL) {
            FileManager.default.createFile(atPath: file.path(percentEncoded: false), contents: nil)
            guard let handle = try? FileHandle(forWritingTo: file) else { return nil }
            self.handle = handle
        }

        func write(_ kind: String, _ fields: any CustomStringConvertible...) {
            let line = ([kind] + fields.map(\.description)).joined(separator: " ") + "\n"
            queue.async { [handle] in
                try? handle.write(contentsOf: Data(line.utf8))
            }
        }

        func watchMainThread() {
            @Sendable func ask() {
                let asked = Self.now
                DispatchQueue.main.async {
                    self.write("probe", asked, Self.now)
                    self.queue.asyncAfter(deadline: .now() + 0.05, execute: ask)
                }
            }
            queue.async(execute: ask)
        }

        // Observation fires before the change; the line waits for the listing's generation.
        @MainActor
        func watchChanges(of model: ActivityModel) {
            withObservationTracking {
                _ = model.filter
                _ = model.sort
            } onChange: {
                let (time, event) = MainActor.assumeIsolated { Self.action() }
                Task { @MainActor in
                    self.write("action", time, event, model.newestListing)
                    self.watchChanges(of: model)
                }
            }
        }

        // Now, and the time of the click or key the app is handling, 0 when none.
        @MainActor
        static func action() -> (time: Double, event: Double) {
            let now = Self.now
            return (now, NSApp.currentEvent.map { now - (ProcessInfo.processInfo.systemUptime - $0.timestamp) } ?? 0)
        }

        nonisolated struct Shown: Equatable, Sendable {
            var generation: Int
            var rows: Int
            var newest: String
            var isLoading: Bool
        }

        // Once the update that showed it is done.
        func shown(_ shown: Shown) {
            DispatchQueue.main.async {
                self.write("shown", Self.now, shown.generation, shown.rows, shown.newest, shown.isLoading ? 1 : 0)
            }
        }

        // Written once laid out and drawn; a listing replaced before that is never written.
        @MainActor
        func tableShowed(_ table: ListingTable, listing: ActivityListing) {
            guard tableGeneration.withLock({ $0 }) != listing.generation else { return }
            tableGeneration.withLock { $0 = listing.generation }
            acknowledge(listing, in: table, tries: 20)
        }

        private let tableGeneration = Mutex(-1)

        // Layout and display run here first so the time written comes after both.
        @MainActor
        private func acknowledge(_ listing: ActivityListing, in table: ListingTable, tries: Int) {
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard table.generation == listing.generation, let window = table.tableView.window else { return }
                    window.layoutIfNeeded()
                    window.displayIfNeeded()
                    guard Self.cellsRead(listing, in: table) else {
                        if tries > 1 {
                            self.acknowledge(listing, in: table, tries: tries - 1)
                        }
                        return
                    }
                    self.write(
                        "table", Self.now, listing.generation, table.tableView.numberOfRows,
                        listing.rows.first?.tool?.call ?? "-")
                }
            }
        }

        @MainActor
        private static func cellsRead(_ listing: ActivityListing, in table: ListingTable) -> Bool {
            let tableView = table.tableView
            guard tableView.numberOfRows == listing.rows.count else { return false }
            let rows = ActivityTable.rows(of: listing)
            let visible = tableView.rows(in: tableView.visibleRect)
            guard visible.location != NSNotFound else { return true }
            for row in visible.location..<NSMaxRange(visible) {
                for (column, tableColumn) in tableView.tableColumns.enumerated() where !tableColumn.isHidden {
                    let cell = tableView.view(atColumn: column, row: row, makeIfNecessary: false) as? NSTableCellView
                    guard cell?.textField?.stringValue == rows.cell(row, tableColumn.identifier.rawValue).text else {
                        return false
                    }
                }
            }
            return true
        }

        // ActivityView's changes, while the journal is on.
        struct Probe: ViewModifier {
            let model: ActivityModel

            @ViewBuilder
            func body(content: Content) -> some View {
                if let journal = TestActivityJournal.shared {
                    content
                        .onChange(of: shown, initial: true) { _, shown in
                            journal.shown(shown)
                        }
                } else {
                    content
                }
            }

            private var shown: Shown {
                Shown(
                    generation: model.listing.generation, rows: model.rows.count,
                    newest: model.rows.first?.tool?.call ?? "-", isLoading: model.isLoading)
            }
        }
    }
#endif
