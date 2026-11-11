import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// Which machines a paired Mac or a browser views, and by which devices, for the menu bar extra's marks: one long read
// of osmatesd's at a time, for the app's life (ADR-0174).
@MainActor
@Observable
public final class RemoteViewersModel {
    public struct Timing: Sendable {
        public var wait: Duration
        public var retry: Duration

        public init(wait: Duration = .seconds(25), retry: Duration = .seconds(5)) {
            self.wait = wait
            self.retry = retry
        }
    }

    public private(set) var viewers = RemoteViewers()
    @ObservationIgnored private let service: any RemoteViewersService
    @ObservationIgnored private let timing: Timing
    @ObservationIgnored private var following: Task<Void, Never>?

    public init(service: any RemoteViewersService, timing: Timing = Timing()) {
        self.service = service
        self.timing = timing
    }

    // A device's name once per view of the machine, in the order the views opened.
    public var names: [VirtualMachineID: [String]] {
        Dictionary(uniqueKeysWithValues: viewers.machines.map { ($0.machine, $0.devices.map(\.name)) })
    }

    // An osmatesd that can't be read shows nobody: its views end with it.
    @discardableResult
    public func follow() -> Task<Void, Never> {
        if let following { return following }
        let task = Task { [weak self] in
            var sequence: UInt64?
            while !Task.isCancelled, let self {
                do {
                    let read = try await service.remoteViewers(after: sequence, waiting: timing.wait)
                    if read != viewers {
                        viewers = read
                    }
                    sequence = read.sequence
                } catch is CancellationError {
                    return
                } catch {
                    if !viewers.machines.isEmpty {
                        viewers = RemoteViewers()
                    }
                    sequence = nil
                    try? await Task.sleep(for: timing.retry)
                }
            }
        }
        following = task
        return task
    }
}
