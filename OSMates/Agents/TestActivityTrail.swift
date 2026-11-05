#if DEBUG
    import AppKit
    import Foundation
    import OSMatesApplication
    import OSMatesDomain
    import OSMatesPresentation
    import OSMatesStorage
    import SwiftUI
    import Synchronization

    // `rows` calls, the oldest vm_needle, then `tail` calls a second named "tail-<n>", n counting on from `rows`.
    final class TestActivityTrail: AuditService {
        static let folderKey = "TestActivityTrail"
        static let rowsKey = "TestActivityRows"
        static let tailKey = "TestActivityTail"
        nonisolated static let machines = ["fixture-a", "fixture-b", "fixture-c"]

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
                tail: defaults.integer(forKey: tailKey))
        }

        private init(folder: URL, rows: Int, tail: Int) {
            let store = FileAuditStore(folder: folder)
            let heads = Heads()
            let trail = AuditTrail(
                store: store, heads: heads,
                identity: AuditTrail.Identity(
                    build: "test", version: "test", processIdentifier: getpid(), account: NSUserName()))
            reader = AuditReader(store: store, heads: heads, snapshot: { await trail.snapshot() })
            let isEmpty = (try? store.fileNames().isEmpty) ?? true
            let ids = Self.machines.map { _ in VirtualMachineID() }
            ready = Task {
                await trail.open()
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

        // Observation calls back as the filter is about to change, on the main thread that changes it.
        @MainActor
        func watchFilter(of model: ActivityModel) {
            withObservationTracking {
                _ = model.filter
            } onChange: {
                MainActor.assumeIsolated {
                    self.action(listing: model.listing)
                }
                Task { @MainActor in
                    self.watchFilter(of: model)
                }
            }
        }

        @MainActor
        func action(listing: Int) {
            let now = Self.now
            let event = NSApp.currentEvent.map { now - (ProcessInfo.processInfo.systemUptime - $0.timestamp) } ?? 0
            write("action", now, event, listing)
        }

        nonisolated struct Shown: Equatable, Sendable {
            var listing: Int
            var rows: Int
            var newest: String
            var isLoading: Bool
            var verification: Int
        }

        // Once the update that showed it, and the display it made, are done.
        func shown(_ shown: Shown) {
            DispatchQueue.main.async {
                self.write(
                    "shown", Self.now, shown.listing, shown.rows, shown.newest, shown.isLoading ? 1 : 0,
                    shown.verification)
            }
        }

        // ActivityView's changes and its Verify Trail… request, while the journal is on.
        struct Probe: ViewModifier {
            let model: ActivityModel
            let verifyAsked: Bool

            @ViewBuilder
            func body(content: Content) -> some View {
                if let journal = TestActivityJournal.shared {
                    content
                        .onChange(of: shown, initial: true) { _, shown in
                            journal.shown(shown)
                        }
                        .onChange(of: verifyAsked) { _, asked in
                            if asked {
                                journal.action(listing: model.listing)
                            }
                        }
                } else {
                    content
                }
            }

            private var shown: Shown {
                Shown(
                    listing: model.listing, rows: model.rows.count, newest: model.rows.first?.tool?.call ?? "-",
                    isLoading: model.isLoading, verification: verification)
            }

            private var verification: Int {
                switch model.verification {
                case nil: 0
                case .checking: 1
                case .done: 2
                case .failed: 3
                }
            }
        }
    }
#endif
