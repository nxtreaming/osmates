import CoreServices
import Foundation
import Synchronization

struct GuestFileQuarantine: Sendable {
    // LaunchServices loses a quarantine's event when another thread of the process writes one at the same time.
    private static let writing = Mutex(())

    static let system = GuestFileQuarantine(
        write: { properties, url in
            var url = url
            var values = URLResourceValues()
            values.quarantineProperties = properties
            try writing.withLock { _ in try url.setResourceValues(values) }
        },
        read: { url in
            try URL(filePath: url.path(percentEncoded: false)).resourceValues(forKeys: [.quarantinePropertiesKey])
                .quarantineProperties
        })

    let write: @Sendable (_ properties: [String: Any], _ url: URL) throws -> Void
    let read: @Sendable (_ url: URL) throws -> [String: Any]?

    // LSQuarantine.h's keys. Both names are given, so the worker and osmatesd write the same agent.
    static var properties: [String: Any] {
        [
            kLSQuarantineAgentNameKey as String: "OSMates",
            kLSQuarantineAgentBundleIdentifierKey as String: "com.osmates.OSMates",
            kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String,
        ]
    }

    func start(at root: URL, for destination: String) throws -> Mark {
        let properties = Self.properties
        let readBack: [String: Any]?
        do {
            try write(properties, root)
            readBack = try read(root)
        } catch {
            throw HostFileError.unwritable(
                destination,
                "its volume does not take a quarantine (\(Self.reason(error))), so files from a guest are not copied "
                    + "there; copy them to a folder on this Mac's disk")
        }
        guard let readBack else {
            throw HostFileError.unwritable(
                destination,
                "its volume keeps no quarantine, so files from a guest are not copied there; copy them to a folder on "
                    + "this Mac's disk")
        }
        var fallback = properties
        fallback[kLSQuarantineTimeStampKey as String] = readBack[kLSQuarantineTimeStampKey as String]
        return Mark(quarantine: self, readBack: readBack, fallback: fallback, destination: destination)
    }

    // The root's read-back on every item makes the copy one quarantine event, as ditto's unpacking does.
    struct Mark {
        let quarantine: GuestFileQuarantine
        let readBack: [String: Any]
        let fallback: [String: Any]
        let destination: String

        func apply(to url: URL) throws {
            do {
                try quarantine.write(readBack, url)
            } catch {
                do {
                    try quarantine.write(fallback, url)
                } catch {
                    throw HostFileError.unwritable(
                        destination,
                        "\(url.lastPathComponent) cannot be quarantined: \(GuestFileQuarantine.reason(error))")
                }
            }
        }
    }

    static func reason(_ error: any Error) -> String {
        let error = error as NSError
        if let posix = error.userInfo[NSUnderlyingErrorKey] as? NSError, posix.domain == NSPOSIXErrorDomain {
            return String(cString: strerror(Int32(posix.code)))
        }
        return error.localizedDescription
    }
}
