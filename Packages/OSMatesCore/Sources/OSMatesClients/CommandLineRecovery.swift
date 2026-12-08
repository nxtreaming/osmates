import Foundation
import OSMatesApplication
import OSMatesDomain

// A failure as the command line prints it (ADR-0104): `osmates: <problem>`, with the guest's words escaped and cut
// (ADR-0102), the suggestion, then `To <purpose>: <command>` per action, with `<placeholders>` for what the reader
// gives, and the exit status its kind gives. With --json, one line instead: the error object (ADR-0130).
public enum CommandLineRecovery {
    // Standard error's lines and the status. A failed check printed its result, which says what failed.
    public static func render(_ failure: CommandLineFailure, json: Bool) -> (lines: [String], status: Int32) {
        if json {
            let line = (try? CommandLineJSON.line(error(for: failure))).map { String(decoding: $0, as: UTF8.self) }
            return ([line ?? #"{"error":{"actions":[],"kind":"failed","message":"osmates failed."}}"#], failure.status)
        }
        if case .checkFailed = failure {
            return ([], failure.status)
        }
        let steps = failure.steps.map { "To \($0.purpose): \($0.command)" }
        return (lines(for: failure.explanation) + steps, failure.status)
    }

    public static func error(for failure: CommandLineFailure) -> CommandLineError {
        let steps = failure.steps.map {
            CommandLineError.Action(purpose: $0.purpose, destructive: false, command: $0.command)
        }
        var body = body(for: failure.explanation)
        body.actions += steps
        return CommandLineError(error: body)
    }

    public static func body(for explanation: Explanation) -> CommandLineError.Body {
        CommandLineError.Body(
            code: explanation.code, kind: explanation.kind, message: explanation.text.description,
            actions: explanation.actions.map(action(for:)))
    }

    // How the command line's JSON writes an explanation wherever an output holds one: its error object (ADR-0169).
    public struct Form: ExplanationForm {
        public init() {}

        public func encode(_ explanation: Explanation, to encoder: any Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(CommandLineRecovery.body(for: explanation))
        }
    }

    // A page is its URL and Login Items is where the purpose says; anything else is a command.
    public static func action(for action: RecoveryAction) -> CommandLineError.Action {
        switch action {
        case .openPage(let link):
            CommandLineError.Action(
                purpose: action.purpose, destructive: action.isDestructive, url: link.url.absoluteString)
        case .openLoginItems:
            CommandLineError.Action(purpose: action.purpose, destructive: action.isDestructive)
        default:
            CommandLineError.Action(
                purpose: action.purpose, destructive: action.isDestructive, command: command(for: action))
        }
    }

    public static func lines(for explanation: Explanation) -> [String] {
        ["osmates: \(explanation.problem)"] + [explanation.suggestion].compactMap(\.self)
            + actionLines(for: explanation)
    }

    public static func actionLines(for explanation: Explanation) -> [String] {
        actionLines(for: explanation.actions)
    }

    public static func actionLines(for actions: [RecoveryAction]) -> [String] {
        actions.compactMap { action in
            command(for: action).map { "To \(action.purpose): \($0)" }
        }
    }

    public static func command(for action: RecoveryAction) -> String? {
        switch action {
        case .start(let machine, let withoutNetwork, let queue):
            "osmates vm start \(word(machine))" + (withoutNetwork ? " --no-network" : "") + (queue ? " --queue" : "")
        case .startFromDisk(let machine, let inRecovery):
            "osmates vm stop \(word(machine)) --discard && osmates vm start \(word(machine))"
                + (inRecovery ? " --recovery" : "")
        case .shutDown(let machine): "osmates vm stop \(word(machine))"
        case .resumeCreation(let name, .machine?):
            "osmates vm import --resume \(word(name)) <path>"
        case .resumeCreation(let name, let file):
            "osmates vm create \(word(name)) --resume" + (file.map { " \(option(for: $0)) <file>" } ?? "")
        case .delete(let name): "osmates vm delete \(word(name))"
        case .signIn(let machine, let locked): "osmates vm sign-in \(word(machine))" + (locked ? " --locked" : "")
        case .setPassword(let machine): "osmates vm password \(word(machine))"
        case .renewHostKey(let machine): "osmates ssh \(word(machine)) --renew-host-key"
        case .snapshotWithoutMemory(let machine): "osmates snapshot create \(word(machine))"
        case .pushWorkspace(let machine): "osmates workspace push \(word(machine)) <folder>"
        case .listImages: "osmates vm images"
        case .accountSettings: "osmates account"
        case .openPage(let link): link.url.absoluteString
        // No command turns it on; the line names where the person does.
        case .openLoginItems: "turn on OSMates in System Settings > General > Login Items & Extensions."
        case .captureScreen(let machine): "osmates vm screenshot \(word(machine))"
        case .changeDiscAnyway(let machine, .eject(let drive, _)):
            "osmates vm disc eject \(word(machine))" + driveOption(drive) + " --force"
        case .changeDiscAnyway(let machine, .insert(let disc, let drive, _)):
            "osmates vm disc insert \(word(machine)) \(word(disc.path(percentEncoded: false)))" + driveOption(drive)
                + " --force"
        case .insertDisc(let machine): "osmates vm disc insert \(word(machine)) <iso>"
        case .updateFirmwareWithoutAgent(let machine): "osmates vm update-firmware \(word(machine)) --without-agent"
        case .revert(let machine, let snapshot):
            "osmates snapshot revert \(word(machine)) \(snapshot.id.uuidString)"
        case .compactDisk(let machine): "osmates vm stop \(word(machine)) && osmates vm compact \(word(machine))"
        case .goAheadWhileRunning(let machine, .snapshot(let name, let memory)):
            "osmates snapshot create \(word(machine))" + (name.map { " --name \(word($0))" } ?? "")
                + (memory ? " --memory" : "") + " --force"
        case .goAheadWhileRunning(let machine, .clone(let name)):
            "osmates vm clone \(word(machine)) \(word(name)) --force"
        case .goAheadWhileRunning(let machine, .deleteSnapshot(let snapshot)):
            "osmates snapshot delete \(word(machine)) \(word(snapshot)) --force"
        }
    }

    // Drive 1 is the default.
    private static func driveOption(_ drive: Int) -> String {
        drive == 1 ? "" : " --drive \(drive)"
    }

    public static func exitStatus(for kind: ProblemKind) -> Int32 {
        switch kind {
        case .temporary: ExitStatus.temporary.status
        case .wrongInput: ExitStatus.wrongInput.status
        case .failed: ExitStatus.failed.status
        }
    }

    private static func option(for file: InstallationFileKind) -> String {
        switch file {
        case .iso: "--iso"
        case .ipsw: "--ipsw"
        case .diskImage: "--image"
        case .machine: "--path"
        }
    }

    // The commands for a refusal no RecoveryAction covers: each credential's revoke, before the machine goes Open
    // (ADR-0160 point 4).
    public static func steps(for error: ServiceError) -> [CommandLineStep] {
        guard case .openAccessWithCredentials(let machine, let credentials) = error else { return [] }
        return credentials.map {
            CommandLineStep(purpose: "revoke \($0)", command: "osmates credential revoke \(word($0)) \(word(machine))")
        }
    }

    // A name a shell takes as one word, quoted when it needs to be.
    static func word(_ name: String) -> String {
        ShellWords.word(name, plain: "-_.")
    }
}
