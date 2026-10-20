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
    case unsupportedRestoreImage(String)
    case restoreImageLookupFailed(String)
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
            "\(url.absoluteString) does not come over HTTPS."
        case .unsupportedRestoreImage(let build):
            "This Mac cannot run macOS \(build)."
        case .restoreImageLookupFailed(let reason):
            reason
        }
    }
}
