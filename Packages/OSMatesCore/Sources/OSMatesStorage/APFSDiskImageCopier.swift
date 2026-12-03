import Foundation
import OSMatesApplication
import Synchronization
import os

// A clone, then its first 4 KiB written again with their own bytes, which gives it a data stream of its own (ADR-0053).
public struct APFSDiskImageCopier: DiskImageCopier {
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "storage")
    private static let reportedSharing = Atomic(false)

    public init() {}

    // A higher count afterwards means APFS left the source to pay on its next write.
    public func clone(_ file: URL, to copy: URL) throws -> Duration {
        let before = try DiskImageFile.fullClones(of: file)
        try DiskImageFile.cloneForcing(file, to: copy)
        let split = try ContinuousClock().measure { try DiskImageFile.split(copy) }
        if try DiskImageFile.fullClones(of: file) > before {
            Self.reportSharing(of: file)
        }
        return split
    }

    public func separate(_ file: URL) throws -> Duration? {
        do {
            guard try DiskImageFile.fullClones(of: file) > 1 else { return nil }
            let took = try ContinuousClock().measure { try DiskImageFile.split(file) }
            Self.logger.notice(
                "\(file.path, privacy: .public) shared its data with a clone; splitting it took \(took / .seconds(1), format: .fixed(precision: 1), privacy: .public) s"
            )
            if try DiskImageFile.fullClones(of: file) > 1 {
                Self.reportSharing(of: file)
            }
            return took
        } catch {
            Self.logger.error(
                "\(file.path, privacy: .public) may still share its data with a clone: \(String(describing: error), privacy: .public)"
            )
            throw error
        }
    }

    private static func reportSharing(of file: URL) {
        guard !reportedSharing.exchange(true, ordering: .relaxed) else { return }
        logger.fault(
            "APFS left \(file.path, privacy: .public)'s data shared after the split; snapshots and clones may hold its I/O again (ADR-0053)"
        )
    }
}
