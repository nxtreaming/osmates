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
        case saved(URL, bytes: Int)
        case failed(String)
    }

    public var machine: String?
    public var window = DiagnosticsRequest.standardWindow
    public var parts = DiagnosticsPart.standard
    public var hidesPersonalDetails = true
    public private(set) var plan: DiagnosticsPlan?
    public private(set) var phase = Phase.choosing

    private let collector: DiagnosticsCollector
    private let write: @Sendable (URL, Data) throws -> Void
    private let now: @Sendable () -> Date
    private let timeZone: @Sendable () -> TimeZone
    private var date: Date?
    private var collection: Task<Void, Never>?

    public init(
        collector: DiagnosticsCollector, machine: String?, write: @escaping @Sendable (URL, Data) throws -> Void,
        now: @escaping @Sendable () -> Date = { .now }, timeZone: @escaping @Sendable () -> TimeZone = { .current }
    ) {
        self.collector = collector
        self.machine = machine
        self.write = write
        self.now = now
        self.timeZone = timeZone
    }

    public func load() async {
        guard let request = try? request(at: now()) else { return }
        plan = await collector.plan(request)
        if let machine, plan?.machines.contains(where: { $0.name == machine }) == false {
            self.machine = nil
        }
    }

    public func choose(machine: String?) async {
        self.machine = machine
        await load()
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
        guard let request = try? request(at: date ?? now()) else { return }
        date = nil
        phase = .collecting(.askingDaemon)
        let (collector, write) = (collector, write)
        let task = Task { [weak self] in
            do {
                let outcome = try await collector.collect(request) { step in
                    Task { @MainActor in self?.show(step) }
                }
                try Task.checkCancellation()
                try write(url, outcome.archive)
                self?.phase = .saved(url, bytes: outcome.archive.count)
            } catch is CancellationError {
                self?.phase = .choosing
            } catch {
                self?.phase = .failed(String(describing: error))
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

    private func request(at date: Date) throws -> DiagnosticsRequest {
        try DiagnosticsRequest(
            machine: machine, window: window, parts: parts,
            hidesPersonalDetails: hidesPersonalDetails, date: date, timeZone: timeZone())
    }
}
