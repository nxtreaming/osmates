import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// Help > Collect Diagnostics…'s sheet: the parts first, then the steps, then the saved file (ADR-0100 point 14).
@MainActor
@Observable
public final class DiagnosticsModel {
    public enum Phase: Equatable, Sendable {
        case choosing
        case collecting(DiagnosticsStep)
        case saved(URL, bytes: Int, leftOut: [DiagnosticsLeftOut])
        case failed(Failure)
    }

    public enum Failure: Equatable, Sendable {
        case collection(Explanation)
        case saving(file: String, reason: String)
    }

    // By identifier, so a machine made again under its name while the sheet is open is not taken for it (design 4.17).
    public private(set) var machine: VirtualMachineID?
    public private(set) var window = DiagnosticsRequest.standardWindow
    public var parts = DiagnosticsPart.standard
    public var hidesPersonalDetails = true
    public private(set) var plan: DiagnosticsPlan?
    public private(set) var phase = Phase.choosing

    private let collector: DiagnosticsCollector
    private let write: @Sendable (URL, Data) throws -> Void
    private let now: @Sendable () -> Date
    private let timeZone: @Sendable () -> TimeZone
    // The library's selection, which the first plan turns into an identifier.
    private var selected: String?
    private var planRequests = 0
    private var date: Date?
    private var collection: Task<Void, Never>?

    public init(
        collector: DiagnosticsCollector, selecting selected: String?,
        write: @escaping @Sendable (URL, Data) throws -> Void,
        now: @escaping @Sendable () -> Date = { .now }, timeZone: @escaping @Sendable () -> TimeZone = { .current }
    ) {
        self.collector = collector
        self.selected = selected
        self.write = write
        self.now = now
        self.timeZone = timeZone
    }

    // Only the plan of the last choice shows: a slower one asked before it is dropped.
    public func load() async {
        planRequests += 1
        let asked = planRequests
        let request: DiagnosticsRequest
        do {
            request = try self.request(at: now())
        } catch {
            phase = .failed(.collection(Explanation(error)))
            return
        }
        let plan = await collector.plan(request)
        guard asked == planRequests else { return }
        self.plan = plan
        if let selected {
            self.selected = nil
            machine = plan.machines.first { $0.name == selected }?.id
        } else if let machine, !plan.machines.contains(where: { $0.id == machine }) {
            self.machine = nil
        }
    }

    public func choose(machine: VirtualMachineID?) async {
        selected = nil
        self.machine = machine
        await load()
    }

    // The counts and dates of each part are the window's.
    public func choose(window: Duration) async {
        self.window = window
        await load()
    }

    public var machineName: String? {
        plan?.machines.first { $0.id == machine }?.name
    }

    public func isAvailable(_ part: DiagnosticsPart) -> Bool {
        plan?.row(part)?.isAvailable ?? false
    }

    // A part that cannot be read shows off; the request keeps the person's choice, which the archive's manifest
    // answers, as `osmates diagnostics` does.
    public func isOn(_ part: DiagnosticsPart) -> Bool {
        parts.contains(part) && isAvailable(part)
    }

    public func set(_ part: DiagnosticsPart, on: Bool) {
        if on { parts.insert(part) } else { parts.remove(part) }
    }

    public var canSave: Bool {
        plan != nil && DiagnosticsPart.allCases.contains(where: isOn)
    }

    // The save panel's name; the request takes the same date when the person saves.
    public func prepareSave() -> String {
        let date = now()
        self.date = date
        return (try? request(at: date))?.fileName ?? "OSMates-Diagnostics.zip"
    }

    public func save(to url: URL) async {
        let request: DiagnosticsRequest
        do {
            request = try self.request(at: date ?? now())
        } catch {
            phase = .failed(.collection(Explanation(error)))
            return
        }
        date = nil
        phase = .collecting(.askingDaemon)
        let (collector, write) = (collector, write)
        let task = Task { [weak self] in
            let outcome: DiagnosticsOutcome
            do {
                outcome = try await collector.collect(request) { step in
                    Task { @MainActor in self?.show(step) }
                }
                try Task.checkCancellation()
            } catch is CancellationError {
                self?.phase = .choosing
                return
            } catch {
                self?.phase = .failed(.collection(Explanation(error)))
                return
            }
            do {
                try write(url, outcome.archive)
                self?.phase = .saved(url, bytes: outcome.archive.count, leftOut: outcome.result.leftOut)
            } catch {
                self?.phase = .failed(.saving(file: url.lastPathComponent, reason: error.localizedDescription))
            }
        }
        collection = task
        await task.value
    }

    public func cancel() {
        collection?.cancel()
    }

    private func show(_ step: DiagnosticsStep) {
        if case .collecting = phase {
            phase = .collecting(step)
        }
    }

    // The collector takes a machine's name or its identifier, as `osmates diagnostics --machine` does.
    private func request(at date: Date) throws -> DiagnosticsRequest {
        try DiagnosticsRequest(
            machine: machine?.description ?? selected, window: window, parts: parts,
            hidesPersonalDetails: hidesPersonalDetails, date: date, timeZone: timeZone())
    }
}
