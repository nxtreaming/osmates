import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Signatures of running processes and of files, as tests script them.
public final class FakeCodeIdentity: CodeIdentityReader {
    private let state = Mutex<
        (running: [MachineOwner: CodeSignature], files: [String: CodeSignature], commandLine: Set<MachineOwner>)
    >(([:], [:], []))

    public init() {}

    public func sign(_ process: MachineOwner, as signature: CodeSignature) {
        state.withLock { $0.running[process] = signature }
    }

    public func sign(file path: String, as signature: CodeSignature) {
        state.withLock { $0.files[path] = signature }
    }

    // OSMates' command-line tool, as `osmates mcp` is.
    public func markCommandLineTool(_ process: MachineOwner) {
        state.withLock { _ = $0.commandLine.insert(process) }
    }

    public func signature(of process: MachineOwner) -> CodeSignature? {
        state.withLock { $0.running[process] }
    }

    public func isCommandLineTool(_ process: MachineOwner) -> Bool {
        state.withLock { $0.commandLine.contains(process) }
    }

    public func signature(ofExecutable path: String) throws -> CodeSignature {
        guard let signature = state.withLock({ $0.files[path] }) else { throw CocoaError(.fileNoSuchFile) }
        return signature
    }

    // Signatures as Security reads them from this Mac's programs.
    public static func team(
        _ path: String, identifier: String, team: String, organization: String, bundleName: String? = nil
    ) -> CodeSignature {
        CodeSignature(
            executable: path, identifier: identifier, teamIdentifier: team,
            designatedRequirement:
                "identifier \"\(identifier)\" and anchor apple generic and certificate leaf[subject.OU] = \(team)",
            codeDirectoryHash: String(repeating: "a", count: 40), organization: organization,
            signer: "Developer ID Application: \(organization) (\(team))", bundleName: bundleName)
    }

    public static func platform(_ path: String) -> CodeSignature {
        CodeSignature(
            executable: path, identifier: "com.apple.\((path as NSString).lastPathComponent)", isPlatform: true,
            isApple: true, designatedRequirement: "identifier \"com.apple.zsh\" and anchor apple")
    }

    public static func adHoc(_ path: String, hash: String = String(repeating: "b", count: 40)) -> CodeSignature {
        CodeSignature(
            executable: path, identifier: (path as NSString).lastPathComponent, isAdHoc: true, codeDirectoryHash: hash)
    }
}
