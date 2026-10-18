import Foundation
import OSMatesDomain
import OSMatesPresentation
import Synchronization

// The app's SSH as the model sees it: an include that goes in and out, and the terminals and editors it opened.
final class SSHRecorder: Sendable {
    struct State {
        var hasFile = true
        var installed = false
        var byHand = false
        var installs = 0
        var installFailure: (any Error)?
        var terminals: [String] = []
        var editors: [(host: String, home: String)] = []
    }

    static let includeLines = "# OSMates: osmates ssh-config uninstall removes these two lines.\nInclude \"~/x\""
    static let createdLines =
        "# OSMates made this file; osmates ssh-config uninstall removes these two lines and it.\n"
        + "Include \"~/x\""

    let state = Mutex(State())

    var terminals: [String] { state.withLock { $0.terminals } }
    var editors: [(host: String, home: String)] { state.withLock { $0.editors } }
    var installs: Int { state.withLock { $0.installs } }

    func setInstallFailure(_ error: (any Error)?) {
        state.withLock { $0.installFailure = error }
    }

    func addByHand() {
        state.withLock { $0.byHand = true }
    }

    func removeFile() {
        state.withLock { $0.hasFile = false }
    }

    func setup() -> SSHSetup {
        SSHSetup(
            includeLines: Self.includeLines, createdLines: Self.createdLines,
            backup: "~/.ssh/config.osmates-backup", command: "'/Applications/OSMates.app/Contents/Helpers/osmates'",
            includeStatus: {
                self.state.withLock { state in
                    if state.installed { return .installed }
                    if state.byHand { return .installedByHand }
                    return state.hasFile ? .notInstalled : .noFile
                }
            },
            install: {
                try self.state.withLock { state in
                    if let failure = state.installFailure { throw failure }
                    state.installed = true
                    state.hasFile = true
                    state.installs += 1
                }
            },
            uninstall: { self.state.withLock { $0.installed = false } },
            openTerminal: { machine in self.state.withLock { $0.terminals.append(machine) } },
            openVSCode: { host, home in self.state.withLock { $0.editors.append((host, home)) } },
            vsCodeAvailable: { true },
            macNetworks: {
                SSHSetup.Networks(
                    subnets: [IPv4Subnet("192.168.64.0/24")].compactMap(\.self),
                    addresses: [IPv4Address("192.168.64.1")].compactMap(\.self))
            })
    }
}
