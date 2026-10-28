import Foundation

// Why a handed Windows file cannot install Windows, as OSMates finds out after its copy (ADR-0104). Roadmap WG-06
// reads the file before the copy and adds its own reasons here.
public enum WindowsMediaProblem: Codable, Hashable, Sendable {
    // macOS mounts no volume from the copy.
    case notUDF
    // A file or folder Setup boots from, by its path on the disc.
    case missingSetupFile(String)
    // The firmware's status, as an ISO for x64 PCs gives; empty when it gave none (ADR-0051).
    case setupDidNotStart(String)

    public func explanation(file: String, creation: String) -> Explanation {
        let problem =
            switch self {
            case .notUDF:
                "\(file) is not Microsoft's ISO image of Windows: macOS finds no volume in it."
            case .missingSetupFile(let path):
                "\(file) is not Microsoft's ISO image of Windows 11 for Arm: it has no \(path), which Setup starts from."
            case .setupDidNotStart(let status) where status.isEmpty:
                "The firmware could not start Windows Setup from \(file). An ISO for x64 PCs fails this way."
            case .setupDidNotStart(let status):
                "The firmware could not start Windows Setup from \(file) (\(status)). An ISO for x64 PCs fails this way."
            }
        return Explanation(
            problem: problem,
            suggestion: "Download Windows 11 (multi-edition ISO for Arm64) from Microsoft, then resume with it.",
            actions: [.openPage(.windowsArm64Download), .resumeCreation(name: creation, file: .iso)], kind: .wrongInput)
    }
}

// An adapter throws it, which the library words with the creation and its file.
extension WindowsMediaProblem: Error {}
