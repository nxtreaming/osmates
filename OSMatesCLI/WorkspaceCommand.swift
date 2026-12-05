import ArgumentParser
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP

// A folder of the Mac copied into a machine, whose changes come back as a git patch and a report (ADR-0082).
struct WorkspaceCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "workspace",
        abstract: "Copy a folder into a machine, and take the guest's changes to it back as a git patch.",
        subcommands: [Push.self, Diff.self])

    struct Push: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Copy a folder of the Mac into a running machine as its workspace.",
            discussion: """
                A git work tree's top goes in with its tracked files and the untracked ones no rule ignores, with \
                its submodules, and a .git of its objects, refs, index, hooks and a configuration OSMates writes, \
                without credentials or the Mac's settings. Any other folder goes in whole. The Mac's git runs with no \
                fsmonitor and reads only. A folder that is, holds or is inside a share a machine can write is \
                refused, as are the folders OSMates keeps. The guest path is the account's home and \
                the folder's name unless --to names another, which must not exist or be an empty folder. A machine \
                has one workspace; --replace forgets the one it had, whose copy stays in the guest.
                """)

        @Argument(help: MachineArgument.help)
        var machine: String

        @Argument(help: "The folder on the Mac.", completion: .directory)
        var folder: String

        @Option(name: .customLong("to"), help: "Where it goes in the guest.")
        var guestPath: String?

        @Flag(help: "Forget the machine's workspace first.")
        var replace = false

        @OptionGroup var output: OutputOptions<WorkspaceRecord>

        func run() async throws {
            let service = makeService()
            let job = try await service.startJob(
                .workspacePush(
                    machine: machine,
                    request: WorkspaceRequest(
                        folder: VirtualMachineCommand.Copy.absolute(folder), guestPath: guestPath),
                    replace: replace))
            guard case .workspace(let record) = try result(of: try await follow(job, in: service)) else { return }
            if output.json {
                try output.printJSON(record)
                return
            }
            print(VirtualMachineToolbox.describe(record, of: machine))
            for item in record.leftOut {
                print("Left out \(item.path): \(item.reason).")
            }
            print("Take the guest's changes with `osmates workspace diff \(ShellWords.machine(machine))`.")
        }
    }

    struct Diff: AsyncParsableCommand, JSONCommand {
        static let configuration = CommandConfiguration(
            abstract: "Take what the guest changed in the machine's workspace as a git patch and a report.",
            discussion: """
                The patch applies with `git apply` to the folder as it was pushed; the report beside it, a .json of \
                the same name, lists every change, the files that can run something on the Mac once applied (hooks, \
                agent settings, CI, build scripts and toolchains, editor tasks), links, executables, what was left \
                out and why, and names that are one file on the Mac's volumes. Diffs are against the push, so a later \
                one holds an earlier one's changes too. OSMates applies nothing. A machine kept with its workspace \
                after its stop starts without a window for it, and an ephemeral one is deleted after.
                """)

        @Argument(help: MachineArgument.help)
        var machine: String

        @Option(
            name: .customLong("output"),
            help: "Where the patch goes. Default: <host name>-<time>.patch in the current folder.")
        var destination: String?

        @OptionGroup var output: OutputOptions<WorkspaceDiffResult>

        func run() async throws {
            let service = makeService()
            var path = destination ?? ""
            if destination == nil {
                let info = try await service.info(of: machine)
                path = WorkspaceDiffResult.defaultName(for: info.configuration?.hostName ?? info.status.id.description)
            }
            path = VirtualMachineCommand.Copy.absolute(path)
            let job = try await service.startJob(.workspaceDiff(machine: machine, output: path))
            guard case .workspaceDiff(let diff) = try result(of: try await follow(job, in: service)) else { return }
            if output.json {
                try output.printJSON(diff)
                return
            }
            print(VirtualMachineToolbox.describe(diff))
        }
    }
}
