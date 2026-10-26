import Foundation

public enum AcknowledgmentsError: Error, Equatable, CustomStringConvertible {
    case missingDocument(String)
    case unreadableDocument(String)
    case unsupportedVersion(String)
    case invalidNoticePath(String)
    case missingNotice(String)

    public var description: String {
        switch self {
        case .missingDocument(let path):
            "The app has no acknowledgments at \(path)."
        case .unreadableDocument(let reason):
            "The acknowledgments cannot be read: \(reason)"
        case .unsupportedVersion(let version):
            "The acknowledgments are \(version), not \(SPDXDocument.version)."
        case .invalidNoticePath(let path):
            "The notice \(path) is outside the acknowledgments' folder."
        case .missingNotice(let path):
            "The notice \(path) is missing from the acknowledgments."
        }
    }
}
