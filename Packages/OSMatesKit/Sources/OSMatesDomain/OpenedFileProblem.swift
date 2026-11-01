import Foundation

// Why a file opened with OSMates or dropped on it starts nothing; the app is its only surface (ADR-0122).
public enum OpenedFileProblem: Hashable, Sendable {
    case notInstallationFile
    case notWindowsMedia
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
                    "OSMates installs only Windows 11 for Arm from an ISO image. For Linux, choose a cloud image below, "
                    + "or Linux from a Disk Image with your distribution's arm64 cloud image.",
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
        case .machine: "Windows from Another App takes the machine's folder or one of its disk files."
        }
    }
}
