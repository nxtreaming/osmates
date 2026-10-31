import Foundation
import OSMatesDomain
import OSMatesPresentation
import Synchronization

// The link and the PATH lines as the model sees them: what each switch writes, and what it says (ADR-0127 point 4).
final class CommandLineRecorder: Sendable {
    // Holds the next read or write where it is until the test lets it go.
    final class Hold: Sendable {
        private let paused: AsyncStream<Void>
        private let pausing: AsyncStream<Void>.Continuation
        private let gate = DispatchSemaphore(value: 0)

        init() {
            (paused, pausing) = AsyncStream.makeStream()
        }

        func pause() {
            pausing.yield()
            gate.wait()
        }

        func waitUntilPaused() async {
            for await _ in paused { return }
        }

        func release() {
            gate.signal()
        }
    }

    struct State {
        var personal = CommandLineState.Personal.none
        var homebrew: CommandLineLink?
        var byHand: CommandLineLink?
        var pathLines = CommandLineState.PathLines.off
        var otherCommands: [String] = []
        var readOnly = false
        var shell = CommandLineSetup.Shell(kind: .appends(file: "~/.zprofile", backup: "~/.zprofile.osmates-backup"))
        var writes: [String] = []
        var failure: (any Error)?
        var repairs = 0
        var readHold: Hold?
        var writeHold: Hold?
    }

    static let thisApp = "/Applications/OSMates.app"
    let state = Mutex(State())

    var writes: [String] { state.withLock { $0.writes } }

    func update(_ change: (inout State) -> Void) {
        state.withLock { change(&$0) }
    }

    private func write(_ name: String, _ change: @escaping (inout State) -> Void) throws {
        state.withLock { $0.writeHold.take() }?.pause()
        try state.withLock { state in
            state.writes.append(name)
            if let failure = state.failure { throw failure }
            change(&state)
        }
    }

    var setup: CommandLineSetup {
        CommandLineSetup(
            personalLink: "~/.local/bin/osmates", folder: "~/.local/bin",
            display: { $0.hasPrefix("/Users/dat/") ? "~" + $0.dropFirst("/Users/dat".count) : $0 },
            state: { elsewhere in
                // Read before the hold, as a slow volume answers with what was there when it was asked.
                let (read, hold) = self.state.withLock { state in
                    (
                        CommandLineState(
                            personal: state.personal, homebrew: state.homebrew, byHand: state.byHand,
                            pathLines: state.pathLines, otherCommands: state.otherCommands,
                            blocked: state.readOnly
                                ? .readOnly : elsewhere.map(CommandLineState.Blocked.serviceElsewhere)),
                        state.readHold.take()
                    )
                }
                hold?.pause()
                return read
            },
            shell: { self.state.withLock { $0.shell } },
            link: { try self.write("link") { $0.personal = .thisApp } },
            unlink: { try self.write("unlink") { $0.personal = .none } },
            addPath: { try self.write("addPath") { $0.pathLines = .on } },
            removePath: { try self.write("removePath") { $0.pathLines = .off } },
            repair: { self.state.withLock { $0.repairs += 1 } })
    }
}
