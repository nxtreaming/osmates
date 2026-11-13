import Foundation

// Why a file opened with OSMates or dropped on it starts nothing; the app is its only surface (ADR-0122).
public enum OpenedFileProblem: Hashable, Sendable {
    case notInstallationFile
    case notWindowsMedia
    // An ISO without Windows whose firmware would find no arm64 loader, with the reading's words (ADR-0204).
    case notBootableISO(String)
    case wrongKind(InstallationFileKind)

    public func explanation(file: String) -> Explanation {
        switch self {
        case .notInstallationFile:
            Explanation(
                problem: "\(file) is neither an ISO image nor an IPSW file.",
                suggestion:
                    "Drop Microsoft's ISO image of Windows 11 for Arm or an IPSW file of macOS, or choose a system below.",
                kind: .wrongInput)
        case .notWindowsMedia:
            Explanation(
                problem: "\(file) is not an ISO image of Windows: OSMates finds no Windows Setup in it.",
                suggestion:
                    "OSMates installs only Windows 11 for Arm from an ISO image. For Linux, choose an arm64 ISO with "
                    + "Linux from an ISO File, or a cloud image below.",
                kind: .wrongInput)
        case .notBootableISO(let reason):
            Explanation(
                problem: "\(file) holds no Windows Setup, and a Linux machine would not start from it: \(reason)",
                suggestion: "Download your distribution's ISO for arm64 (aarch64), or choose a cloud image below.",
                kind: .wrongInput)
        case .wrongKind(let kind):
            Explanation(
                problem: "\(file) is not \(kind.article).", suggestion: Self.source(of: kind), kind: .wrongInput)
        }
    }

    private static func source(of kind: InstallationFileKind) -> String {
        switch kind {
        case .iso: "Windows installs from Microsoft's ISO image of Windows 11 for Arm."
        case .ipsw: "macOS installs from an IPSW file."
        case .diskImage: "Linux from a Disk Image takes a qcow2, RAW or ASIF file."
        case .machine: "From Another App takes the machine's folder or one of its disk files."
        }
    }
}
