import CoreServices
import Darwin
import Foundation

public enum QuarantineReading {
    public static func properties(of url: URL) -> [String: Any]? {
        try? URL(filePath: url.path(percentEncoded: false)).resourceValues(forKeys: [.quarantinePropertiesKey])
            .quarantineProperties
    }

    public static func isFromAGuest(_ url: URL) -> Bool {
        guard let properties = properties(of: url) else { return false }
        return properties[kLSQuarantineAgentNameKey as String] as? String == "OSMates"
            && properties[kLSQuarantineAgentBundleIdentifierKey as String] as? String == "com.osmates.OSMates"
            && properties[kLSQuarantineTypeKey as String] as? String == kLSQuarantineTypeOtherDownload as String
    }

    public static func attributeNames(of url: URL) -> [String] {
        let path = url.path(percentEncoded: false)
        let size = listxattr(path, nil, 0, XATTR_NOFOLLOW)
        guard size > 0 else { return [] }
        var buffer = [CChar](repeating: 0, count: size)
        guard listxattr(path, &buffer, size, XATTR_NOFOLLOW) == size else { return [] }
        return buffer.split(separator: 0).map { String(decoding: $0.map(UInt8.init(bitPattern:)), as: UTF8.self) }
    }

    public static func isLink(_ url: URL) -> Bool {
        var status = stat()
        return lstat(url.path(percentEncoded: false), &status) == 0 && status.st_mode & S_IFMT == S_IFLNK
    }
}
