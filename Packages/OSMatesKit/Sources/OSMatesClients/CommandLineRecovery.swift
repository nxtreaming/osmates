import Foundation
import OSMatesDomain

// A failure as the command line prints it (ADR-0104): `osmates: <problem>`, with the guest's words escaped and cut
// (ADR-0102), the suggestion, then `To <purpose>: <command>` per action, with `<placeholders>` for what the reader
// gives, and the exit status its kind gives.
public enum CommandLineRecovery {
    // sysexits(3): EX_DATAERR, the input data was incorrect; EX_TEMPFAIL, the request can be tried again later.
    public static let wrongInput: Int32 = 65
    public static let temporary: Int32 = 75
    public static let failed: Int32 = 1
    // As timeout(1): a command that runs a program fails itself with 125, apart from the program's status (ADR-0071).
    public static let ownFailure: Int32 = 125

    public static func lines(for explanation: Explanation) -> [String] {
        ["osmates: \(explanation.problem)"] + [explanation.suggestion].compactMap(\.self)
            + actionLines(for: explanation)
    }

    public static func actionLines(for explanation: Explanation) -> [String] {
        explanation.actions.compactMap { action in
            command(for: action).map { "To \(action.purpose): \($0)" }
        }
    }

    public static func command(for action: RecoveryAction) -> String? {
        switch action {
        case .start(let machine, let withoutNetwork, let queue):
            "osmates vm start \(word(machine))" + (withoutNetwork ? " --no-network" : "") + (queue ? " --queue" : "")
        case .startFromDisk(let machine):
            "osmates vm stop \(word(machine)) --discard && osmates vm start \(word(machine))"
        case .shutDown(let machine): "osmates vm stop \(word(machine))"
        case .resumeCreation(let name, let file):
            "osmates vm create \(word(name)) --resume" + (file.map { " \(option(for: $0)) <file>" } ?? "")
        case .delete(let name): "osmates vm delete \(word(name))"
        case .signIn(let machine, let locked): "osmates vm sign-in \(word(machine))" + (locked ? " --locked" : "")
        case .setPassword(let machine): "osmates vm password \(word(machine))"
        case .renewHostKey(let machine): "osmates ssh \(word(machine)) --renew-host-key"
        case .snapshotWithoutMemory(let machine): "osmates snapshot create \(word(machine))"
        case .pushWorkspace(let machine): "osmates workspace push \(word(machine)) <folder>"
        case .listImages: "osmates vm images"
        case .openPage(let link): link.url.absoluteString
        // No command turns it on; the line names where the person does.
        case .openLoginItems: "turn on OSMates in System Settings > General > Login Items & Extensions."
        case .captureScreen(let machine): "osmates vm screenshot \(word(machine))"
        }
    }

    public static func exitStatus(for kind: ProblemKind) -> Int32 {
        switch kind {
        case .temporary: temporary
        case .wrongInput: wrongInput
        case .failed: failed
        }
    }

    private static func option(for file: InstallationFileKind) -> String {
        switch file {
        case .iso: "--iso"
        case .ipsw: "--ipsw"
        case .diskImage: "--image"
        }
    }

    // A name a shell takes as one word, quoted when it needs to be.
    static func word(_ name: String) -> String {
        let plain = name.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "-_.".unicodeScalars.contains($0))
        }
        return plain && !name.isEmpty ? name : "'" + name.replacing("'", with: "'\\''") + "'"
    }
}
