import Foundation
import OSMatesMobileApplication
import OSMatesMobileDomain
import Observation

// One shell in a machine. A new one starts only when the person asks: what ran in the last ended with it.
@Observable
public final class TerminalModel {
    public enum Phase: Hashable, Sendable {
        case opening, open
        case over(Ending)
    }

    public enum Ending: Hashable, Sendable {
        // Nil when the shell gave no status.
        case exited(Int?)
        case lost
        case machineOff
        case machineGone
        // The machine shows other SSH keys than before, with these fingerprints.
        case newHostKeys([String])
        case mac(MacNotice)
        // The Mac said no, with a code the app has words for.
        case refused(MacProblem)
        case otherHost
        case notAdmitted
        case failed

        public var canRetry: Bool {
            switch self {
            case .machineGone, .newHostKeys: false
            case .mac(let notice): notice.action == .tryAgain
            default: true
            }
        }
    }

    public let reference: MachineReference
    public private(set) var phase = Phase.opening
    // Whether the shell of this phase was there at all.
    public private(set) var didOpen = false
    // As the shell names itself.
    public var title: String?
    // Gets what the machine prints, in order.
    @ObservationIgnored public var show: (Data) -> Void = { _ in }
    // Why the person's yes to new host keys didn't count.
    public var refusal: MacFailure?
    public private(set) var isAccepting = false

    private let library: LibraryModel
    private var size: TerminalSize?
    private var shell: (any Shell)? {
        didSet { library.openShells += (shell == nil ? 0 : 1) - (oldValue == nil ? 0 : 1) }
    }
    private var task: Task<Void, Never>?

    public init(_ reference: MachineReference, in library: LibraryModel) {
        self.reference = reference
        self.library = library
    }

    isolated deinit { close() }

    public var summary: MachineSummary? { library.machine(reference) }

    // The page has its size. The first time this opens the shell.
    public func fit(_ size: TerminalSize) {
        guard size != self.size, size.columns > 0, size.rows > 0 else { return }
        self.size = size
        if let shell { shell.resize(size) } else if task == nil, phase == .opening { open() }
    }

    public func open() {
        guard size != nil else { return }
        close()
        phase = .opening
        didOpen = false
        title = nil
        task = Task { [weak self] in await self?.run() }
    }

    public func close() {
        task?.cancel()
        task = nil
        shell?.close()
        shell = nil
    }

    public func write(_ data: Data) { shell?.write(data) }

    // The Mac is there again. A shell that never opened is tried once more, and one that was open isn't replaced.
    public func didWake() {
        guard case .over(.mac(let notice)) = phase, notice.action == .tryAgain,
            library.isCurrent(reference.macID)
        else { return }
        open()
    }

    // Asks the person with Face ID, Touch ID or the passcode, then opens the shell.
    public func acceptHostKeys(reason: String) async {
        guard case .over(.newHostKeys(let fingerprints)) = phase, !isAccepting else { return }
        isAccepting = true
        defer { isAccepting = false }
        do throws(MacFailure) {
            try await library.library.confirming(reason, on: reference.macID) {
                [id = reference.machineID] link throws(MacFailure) in
                try await link.acceptHostKeys(fingerprints, of: id, key: OrderKey())
            }
            open()
        } catch {
            guard error != .keys(.cancelled) else { return }
            // Other keys again: the machine is asked for those it has now.
            if error.isRefusal(MacProblem.changedSinceShown) { return open() }
            refusal = error
        }
    }

    // MARK: -

    private func run() async {
        guard let asked = size else { return }
        let shell: any Shell
        do throws(OpenFailure) {
            shell = try await newShell(asked)
        } catch {
            if !Task.isCancelled { phase = .over(ending(error)) }
            return
        }
        guard !Task.isCancelled else { return shell.close() }
        self.shell = shell
        phase = .open
        didOpen = true
        if let size, size != asked { shell.resize(size) }
        while true {
            do throws(ShellEnd) {
                let data = try await shell.read()
                guard !Task.isCancelled else { return }
                show(data)
            } catch {
                guard !Task.isCancelled else { return }
                self.shell = nil
                phase = .over(ending(error))
                return
            }
        }
    }

    private enum OpenFailure: Error {
        case mac(MacFailure)
        case shell(ShellFailure)
    }

    private func newShell(_ size: TerminalSize) async throws(OpenFailure) -> any Shell {
        let key: String
        do throws(KeyFailure) { key = try await library.shells.publicKey() } catch { throw .mac(.keys(error)) }
        let route: TerminalRoute
        do throws(MacFailure) {
            route = try await library.library.readGuest(reference) {
                [id = reference.machineID] link throws(MacFailure) in
                try await link.openTerminal(of: id, for: key)
            }
        } catch {
            throw .mac(error)
        }
        do throws(ShellFailure) { return try await library.shells.open(route, size: size) } catch {
            throw .shell(error)
        }
    }

    private func ending(_ end: ShellEnd) -> Ending {
        switch end {
        case .exited(let status): .exited(status)
        case .machineStopped: .machineOff
        case .deviceRemoved: .mac(.removed)
        // The end of the bytes says no more, but the Mac's list may.
        case .lost: library.isCurrent(reference.macID) && summary?.state.isOn == false ? .machineOff : .lost
        }
    }

    private func ending(_ failure: OpenFailure) -> Ending {
        switch failure {
        case .shell(.otherHost): return .otherHost
        case .shell(.notAdmitted): return .notAdmitted
        case .shell(.keys): return .mac(.keysUnavailable)
        case .shell(.ended(let end)):
            // Nothing ran in it yet, so nothing was lost.
            let known = ending(end)
            return known == .lost ? .failed : known
        case .shell(.failed): return .failed
        case .mac(.refused(let problem)):
            switch problem.code {
            case MacProblem.hostKeyChanged: return .newHostKeys(problem.fingerprints)
            case MacProblem.machineNotRunning: return .machineOff
            case MacProblem.noSuchMachine: return .machineGone
            default: return .refused(problem)
            }
        case .mac(let failure):
            guard let mac = library.mac(reference.macID)?.mac else { return .machineGone }
            return .mac(MacNotice(failure, mac: mac))
        }
    }
}
