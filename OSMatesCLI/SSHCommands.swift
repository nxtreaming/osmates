import ArgumentParser
import Darwin
import Foundation
import OSMatesApplication
import OSMatesClients
import OSMatesDomain
import OSMatesSSH
import OSMatesXPC

// `osmates ssh`, ssh's hidden `osmates ssh-proxy`, and `osmates ssh-config` (ADR-0056).
struct SSHCommand: AsyncParsableCommand, CommandExitStatuses {
    static let exitStatuses = [ExitStatus.ssh]

    static let configuration = CommandConfiguration(
        commandName: "ssh",
        abstract: "Open a shell in a machine with ssh, or run a command there.",
        discussion: """
            Runs /usr/bin/ssh with the OSMates configuration alone, so it offers the machine's key and no other. \
            Arguments after -- go to ssh.

            The machine must be running. Linux from the library always takes ssh. macOS needs Remote Login, and \
            Windows needs OpenSSH Server, whose install commands the error gives.

            The guest's host key is pinned at the first connection. When ssh can't reach the guest directly, as \
            behind a firewall or a VPN, it goes through the guest agent and says so.

            Keys, accounts and forwards: https://osmates.com/docs/ssh

            Examples:
            $ osmates ssh dev
            $ osmates ssh dev -- uname -a
            $ osmates ssh dev --user other
            """
    )

    @Argument(help: MachineArgument.help)
    var machine: String

    @Option(
        help: ArgumentHelp(
            "The account to log in as. Default: the machine's account.",
            discussion: """
                Another account needs its name each time: --user other, or ssh other@dev through the Include of \
                `osmates ssh-config install`. On Windows, the key opens administrators' accounts only.
                """))
    var user: String?

    @Flag(
        help: ArgumentHelp(
            "Pin the host keys the guest reports now, after they changed in the guest.",
            discussion: "Until then, a different host key is refused."))
    var renewHostKey = false

    @Argument(parsing: .postTerminator, help: "Arguments for ssh, after --.")
    var sshArguments: [String] = []

    func run() async throws {
        let endpoint = try await makeService().sshEndpoint(of: machine, user: user, renewHostKey: renewHostKey)
        if renewHostKey {
            printError("osmates: the pinned host keys of \(endpoint.name) are now those its guest agent reads.")
        }
        var pointers = Self.arguments(to: endpoint, user: user, sshArguments).map { strdup($0) } + [nil]
        execv("/usr/bin/ssh", &pointers)
        let reason = String(cString: strerror(errno))
        for pointer in pointers { free(pointer) }
        throw CommandLineFailure.explained(Explanation(problem: "/usr/bin/ssh could not be run: \(reason)."))
    }

    // ssh's own arguments: OSMates' configuration only, then the machine's host name and the rest.
    static func arguments(to endpoint: SSHEndpoint, user: String?, _ rest: [String]) -> [String] {
        ["ssh", "-F", endpoint.configuration.path] + (user.map { ["-l", $0] } ?? []) + [endpoint.hostName] + rest
    }
}

struct SSHProxyCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ssh-proxy",
        abstract: "ssh's ProxyCommand for your machines, with ProxyUseFdpass.",
        shouldDisplay: false
    )

    @Argument var machine: String
    @Argument var port: UInt16
    @Argument var user: String

    func run() async throws {
        var status = stat()
        guard fstat(STDOUT_FILENO, &status) == 0, status.st_mode & S_IFMT == S_IFSOCK else {
            throw ValidationError("ssh-proxy is ssh's ProxyCommand; run `osmates ssh <machine>` instead.")
        }
        let service = makeService()
        let endpoint = try await service.sshEndpoint(of: machine, user: user, renewHostKey: false)
        let path: SSHProxyRoute.Path
        do throws(SSHProxyRoute.Failure) {
            path = try await SSHProxyRoute.path(
                to: endpoint, port: port, networks: SSHDialer.macNetworks(),
                dial: { candidates, port throws(SSHDialer.DialFailure) in
                    try await SSHDialer().dial(candidates, port: port)
                },
                openStream: { [machine, port] () throws(SSHProxyRoute.StreamFailure) in
                    do {
                        return try await service.openGuestStream(of: machine, port: port)
                    } catch ServiceError.guestConnectFailed(.refused, _) {
                        throw .refused
                    } catch {
                        throw .failed(String(describing: error))
                    }
                })
        } catch {
            throw CommandLineFailure.explained(Explanation(problem: error.message))
        }
        if let note = path.note {
            printError("osmates: \(note)")
        }
        try hand(path.connection.fileDescriptor)
    }

    private func hand(_ socket: Int32) throws {
        do {
            try SSHDialer.send(socket, over: STDOUT_FILENO)
        } catch {
            throw CommandLineFailure.explained(
                Explanation(problem: "The connection could not be handed to ssh: \(error)."))
        }
    }
}

struct SSHConfigCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "ssh-config",
        abstract: "Show, add or remove the Include that lets ssh reach your machines by host name.",
        discussion: """
            With the Include in ~/.ssh/config, ssh, scp, rsync and editors reach a library machine as <host name> \
            and <host name>.osmates. A host name your ssh configuration already matches, localhost or this Mac's \
            own is reached only as <host name>.osmates. The Include comes first in the file, so its machines' \
            options win over your Host *; it forwards no agent and no X11, and offers the machine's key.
            """,
        subcommands: [Show.self, Install.self, Uninstall.self],
        defaultSubcommand: Show.self
    )

    struct Show: AsyncParsableCommand {
        // Named, so that --experimental-dump-help gives it as the default subcommand.
        static let configuration = CommandConfiguration(
            commandName: "show",
            abstract: "Say whether the Include is in ~/.ssh/config, and each machine's names.")

        func run() async throws {
            let editor = makeEditor()
            switch editor.status() {
            case .installed:
                print("\(abbreviated(editor.file)) includes OSMates' machines: ssh <machine> reaches them.")
            case .installedByHand:
                print(
                    "\(abbreviated(editor.file)) includes OSMates' machines on a line of yours: ssh <machine> reaches "
                        + "them.")
            case .notInstalled, .noFile:
                print(
                    "\(abbreviated(editor.file)) does not include OSMates' machines. Add them with `osmates "
                        + "ssh-config install`, or use `osmates ssh <machine>`.")
            case .unreadable(let reason):
                print(reason)
            }
            try await printNames(from: makeService())
        }
    }

    struct Install: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Add the Include for your machines at the top of ~/.ssh/config.",
            discussion: """
                Copies the file to ~/.ssh/config.osmates-backup first, and makes ~/.ssh and the file when they are \
                missing. --dry-run shows the two lines and changes nothing.
                """
        )

        @Flag(help: "Show the change without making it.")
        var dryRun = false

        func run() async throws {
            let service = makeService()
            // osmatesd writes its file when it starts, so the Include never names a missing one.
            _ = try await service.library()
            let editor = makeEditor()
            guard let change = try editor.planInstall() else {
                print("\(abbreviated(editor.file)) includes OSMates' machines already.")
                return
            }
            guard try perform(change, dryRun: dryRun, with: editor) else { return }
            if let backup = change.backup {
                print("The previous file is in \(abbreviated(backup)).")
            }
            print("ssh <machine> now reaches OSMates' machines; `osmates ssh-config uninstall` removes the lines.")
            try await printNames(from: service)
        }
    }

    struct Uninstall: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Remove the Include for your machines from ~/.ssh/config.",
            discussion: """
                Removes exactly the lines install added, and the file when install made it and it holds nothing \
                else. The backup install made stays. An Include you wrote yourself stays too, and the error names it.
                """
        )

        @Flag(help: "Show the change without making it.")
        var dryRun = false

        func run() async throws {
            let editor = makeEditor()
            guard let change = try editor.planUninstall() else {
                print("\(abbreviated(editor.file)) does not include OSMates' machines.")
                return
            }
            if try perform(change, dryRun: dryRun, with: editor) {
                print("Removed OSMates' machines from \(abbreviated(editor.file)).")
            }
        }
    }
}

private func makeEditor() -> SSHConfigEditor {
    SSHConfigEditor(
        home: FileManager.default.homeDirectoryForCurrentUser, includedFile: SSHConfigEditor.defaultIncludedFile)
}

private func perform(_ change: ConfigurationChange, dryRun: Bool, with editor: SSHConfigEditor) throws -> Bool {
    print(abbreviated(change.file))
    print(change.diff)
    if change.deletesFile {
        print("Delete \(abbreviated(change.file)), which install made.")
    }
    guard !dryRun else {
        print("Dry run: nothing was changed.")
        return false
    }
    try editor.apply(change)
    return true
}

// Each library machine's names as osmatesd serves them, and why a bare one is not.
private func printNames(from service: XPCVirtualMachineService) async throws {
    let machines = try await service.library().machines.compactMap { machine in
        machine.ssh.map { (name: machine.status.name, names: $0) }
    }
    guard !machines.isEmpty else { return }
    var rows = [["MACHINE", "NAMES"]]
    for (name, names) in machines {
        let why: String? =
            switch names.withheld {
            case .pattern(let pattern)?: "\(names.hostName) matches \(pattern) in your ssh configuration"
            case .reserved?: "\(names.hostName) is this Mac's or localhost"
            case .madeByAgent?: "an agent made it"
            case nil: nil
            }
        rows.append([name, names.served.joined(separator: ", ") + (why.map { " (\($0))" } ?? "")])
    }
    let width = rows.map { $0[0].count }.max() ?? 0
    print("")
    for row in rows {
        print(row[0].padding(toLength: width, withPad: " ", startingAt: 0) + "  " + row[1])
    }
}

private func abbreviated(_ file: URL) -> String {
    (file.path as NSString).abbreviatingWithTildeInPath
}
