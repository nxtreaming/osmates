import Foundation
import OSMatesDomain

// Export Disk…'s choices beside the save panel's name: the format, and which disk for a machine whose import brought
// others. The file's extension follows the format, as `osmates vm export` names none for the person (ADR-0147 point 8).
public struct DiskExportChoice: Hashable, Sendable {
    public var format: DiskExportFormat
    public var disk: Int
    public let disks: ClosedRange<Int>

    public init(diskCount: Int) {
        format = .raw
        disk = 1
        disks = 1...min(max(diskCount, 1), DiskExportRequest.disks.upperBound)
    }

    public static func fileExtension(of format: DiskExportFormat) -> String {
        switch format {
        case .raw: "img"
        case .qcow2: "qcow2"
        }
    }

    // The name the panel starts with.
    public func suggestedName(for machine: String) -> String {
        "\(machine).\(Self.fileExtension(of: format))"
    }

    // The panel's name once the format changed: the other format's extension becomes this one's, and a name with
    // another extension or none gains it.
    public func renamed(_ name: String) -> String {
        let known = DiskExportFormat.allCases.map(Self.fileExtension(of:))
        let wanted = Self.fileExtension(of: format)
        let current = (name as NSString).pathExtension.lowercased()
        if current == wanted { return name }
        let base = known.contains(current) ? (name as NSString).deletingPathExtension : name
        return "\(base).\(wanted)"
    }
}
