import Foundation
import OSMatesDomain

public enum ImageError: Error, Equatable, Sendable {
    case checksumUnavailable(String)
    case signatureInvalid(String)
    case downloadFailed(String)
    case digestMismatch(expected: FileDigest, actual: FileDigest)
    case invalidArchive(String)
    case truncatedArchive
    case memberMissing(String)
    case writeFailed(String, String)
    case insecureSource(URL)
    case restoreImageLookupFailed(String)
    // Disk images by file or URL (ADR-0090).
    case unsupportedImage(DiskImageProblem)
    case checksumRequired(offered: URL?)
    case roomExceeded(needed: UInt64, available: UInt64)
    case responseTooLarge(URL)
    // A small file's server: a status other than 200, or no answer at all, as offline.
    case httpStatus(Int, URL)
    case unanswered(URL, String?)
    case fileChanged(String)
    case unpackerFailed(String)
    case windowsMediaUnread(String)
    // How the import's child ended, in OSMates' words only (ADR-0117).
    case importFailed(String)
    // A child of osmatesd that could not start, by its name.
    case childFailed(String, String)
}

extension ImageError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .checksumUnavailable(let reason):
            "The image's checksum could not be obtained: \(reason)"
        case .signatureInvalid(let reason):
            "The image's checksums cannot be trusted: \(reason)"
        case .downloadFailed(let reason):
            "The image could not be downloaded: \(reason)"
        case .digestMismatch(let expected, let actual):
            "The downloaded image does not match its published checksum: expected \(expected), got \(actual). "
                + "It was deleted."
        case .invalidArchive(let reason):
            "The image archive is not valid: \(reason)"
        case .truncatedArchive:
            "The image archive ends early."
        case .memberMissing(let name):
            "The image archive has no \(name)."
        case .writeFailed(let path, let reason):
            "\(path) could not be written: \(reason)"
        case .insecureSource(let url):
            "\(ImageURL.shown(url)) does not come over HTTPS."
        case .restoreImageLookupFailed(let reason):
            reason
        case .unsupportedImage(let problem):
            problem.description
        case .checksumRequired(let offered):
            MachineRequestProblem(.image, .checksumRequired(offered: offered)).description
        case .roomExceeded(let needed, let available):
            "The image needs at least \(DiskGrowth.spoken(needed)), more than the \(DiskGrowth.spoken(available)) the "
                + "creation may use."
        case .responseTooLarge(let url):
            "\(ImageURL.shown(url)) answered with more than OSMates reads of a checksum file."
        case .httpStatus(let status, let url):
            "HTTP \(status) from \(ImageURL.shown(url))"
        case .unanswered(let url, let reason):
            reason.map { "\(ImageURL.shown(url)) did not answer: \($0)" } ?? "\(ImageURL.shown(url)) did not answer"
        case .fileChanged(let name):
            "\(name) changed while OSMates read it."
        case .unpackerFailed(let reason):
            "The image could not be unpacked: \(reason)"
        case .windowsMediaUnread(let reason):
            "The Windows ISO could not be read: \(reason)"
        case .importFailed(let reason):
            "The machine's reader failed: it \(reason)."
        case .childFailed(let name, let reason):
            "OSMates could not start \(name): \(reason)."
        }
    }
}
