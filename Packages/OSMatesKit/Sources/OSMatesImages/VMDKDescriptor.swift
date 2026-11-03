import Foundation
import OSMatesDomain

// A VMDK's text descriptor by the VMDK 5.0 technical note and QEMU's block/vmdk.c, from an untrusted file within the
// bounds of ADR-0117: its createType, its chain's CIDs and parent, and its extents. `ddb.*` lines are not read, and
// `encryption.*` lines are only noted.
struct VMDKDescriptor: Equatable {
    enum ExtentType: String, Equatable {
        case sparse = "SPARSE"
        case flat = "FLAT"
        case vmfs = "VMFS"
        case zero = "ZERO"
    }

    struct Extent: Equatable {
        var sectors: UInt64
        var type: ExtentType
        // nil for ZERO.
        var file: String?
        // A FLAT or VMFS extent's first sector in its file.
        var offset: UInt64
    }

    static let largestDescriptor = 64 << 10
    static let longestLine = 4096
    static let mostExtents = 1024
    static let noParent: UInt32 = 0xFFFF_FFFF

    var createType: String
    var cid: UInt32?
    var parentCID: UInt32
    var parentHint: String?
    var extents: [Extent]
    var encrypted: Bool

    var capacity: UInt64 { extents.reduce(0) { $0 + $1.sectors } }

    var format: ImportFormat {
        switch createType.lowercased() {
        case "monolithicsparse": .vmdkSparse
        case "monolithicflat": .vmdkFlat
        case "twogbmaxextentsparse", "2gbmaxextentsparse": .vmdkSplitSparse
        case "twogbmaxextentflat", "2gbmaxextentflat": .vmdkSplitFlat
        case "streamoptimized": .vmdkStream
        default: .vmdkVMFS
        }
    }

    // Text that may be a descriptor: no NUL before its end, and a createType line.
    static func isDescriptor(_ data: Data) -> Bool {
        guard data.count <= largestDescriptor else { return false }
        let text = data.prefix { $0 != 0 }
        return String(decoding: text, as: UTF8.self).range(of: "createType", options: .caseInsensitive) != nil
    }

    init(_ data: Data) throws(ImportProblem) {
        guard data.count <= Self.largestDescriptor else { throw .malformed(.vmdkDescriptor) }
        // An embedded descriptor ends at its first NUL.
        let bytes = Array(data.prefix { $0 != 0 })
        var createType: String?
        var cid: UInt32?
        var parentCID = Self.noParent
        var parentHint: String?
        var extents: [Extent] = []
        var encrypted = false
        for line in bytes.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false) {
            guard line.count <= Self.longestLine else { throw .malformed(.vmdkDescriptor) }
            var text = String(decoding: line, as: UTF8.self)
            if text.hasSuffix("\r") { text.removeLast() }
            text = text.trimmingCharacters(in: .whitespaces)
            if text.isEmpty || text.hasPrefix("#") { continue }
            if let extent = try Self.extent(text) {
                extents.append(extent)
                guard extents.count <= Self.mostExtents else { throw .malformed(.vmdkDescriptor) }
                continue
            }
            guard let equals = text.firstIndex(of: "=") else { throw .malformed(.vmdkDescriptor) }
            let key = text[..<equals].trimmingCharacters(in: .whitespaces).lowercased()
            let value = Self.unquoted(text[text.index(after: equals)...].trimmingCharacters(in: .whitespaces))
            switch key {
            case "createtype": createType = value
            case "cid": cid = value.isASCIIHex(count: 1..., allowingUppercase: true) ? UInt32(value, radix: 16) : nil
            case "parentcid":
                guard value.isASCIIHex(count: 1..., allowingUppercase: true), let parsed = UInt32(value, radix: 16)
                else { throw .malformed(.vmdkDescriptor) }
                parentCID = parsed
            case "parentfilenamehint": parentHint = value.isEmpty ? nil : value
            default:
                if key.hasPrefix("encryption.") { encrypted = true }
            }
        }
        guard let createType else { throw .malformed(.vmdkDescriptor) }
        switch createType.lowercased() {
        case "monolithicsparse", "monolithicflat", "twogbmaxextentsparse", "2gbmaxextentsparse",
            "twogbmaxextentflat", "2gbmaxextentflat", "streamoptimized", "vmfs":
            break
        case "vmfssparse", "vmfsthin": throw .unsupported(.vmfsSparse)
        case "sesparse": throw .unsupported(.seSparse)
        case "vmfsraw", "vmfsrawdevicemap", "vmfspassthroughrawdevicemap": throw .unsupported(.rawDeviceMap)
        case "custom", "fulldevice", "partitioneddevice": throw .unsupported(.customDevice)
        default: throw .malformed(.vmdkDescriptor)
        }
        guard !extents.isEmpty else { throw .malformed(.vmdkDescriptor) }
        var capacity: UInt64 = 0
        for extent in extents {
            let (sum, overflow) = capacity.addingReportingOverflow(extent.sectors)
            guard !overflow else { throw .malformed(.extentSizes) }
            capacity = sum
        }
        let (bytesTotal, overflow) = capacity.multipliedReportingOverflow(by: 512)
        guard !overflow, bytesTotal <= SparseFileWriter.largestDisk else {
            throw .tooLarge(overflow ? .max : bytesTotal)
        }
        self.createType = createType
        self.cid = cid
        self.parentCID = parentCID
        self.parentHint = parentHint
        self.extents = extents
        self.encrypted = encrypted
    }

    // `RW 4192256 SPARSE "disk.vmdk"`, `RW 2048 FLAT "disk-flat.vmdk" 0` or `RW 2048 ZERO`; nil for another line.
    private static func extent(_ line: String) throws(ImportProblem) -> Extent? {
        let words = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
        guard let access = words.first, ["RW", "RDONLY", "NOACCESS"].contains(access) else { return nil }
        guard access != "NOACCESS" else { throw .unsupported(.noAccessExtent) }
        guard words.count >= 3, words[1].isASCIIDigits(), let sectors = UInt64(words[1]), sectors > 0,
            sectors <= 1 << 32
        else {
            throw .malformed(.vmdkDescriptor)
        }
        let typeName = String(words[2])
        let type: ExtentType
        switch typeName {
        case "SPARSE", "FLAT", "VMFS", "ZERO": type = ExtentType(rawValue: typeName) ?? .zero
        case "SESPARSE": throw .unsupported(.seSparse)
        case "VMFSSPARSE": throw .unsupported(.vmfsSparse)
        case "VMFSRDM", "VMFSRAW": throw .unsupported(.rawDeviceMap)
        default: throw .malformed(.vmdkDescriptor)
        }
        guard type != .zero else { return Extent(sectors: sectors, type: .zero, file: nil, offset: 0) }
        guard words.count == 4 else { throw .malformed(.vmdkDescriptor) }
        let rest = words[3]
        guard rest.first == "\"", let close = rest.dropFirst().firstIndex(of: "\"") else {
            throw .malformed(.vmdkDescriptor)
        }
        let file = String(rest[rest.index(after: rest.startIndex)..<close])
        let tail = rest[rest.index(after: close)...].trimmingCharacters(in: .whitespaces)
        guard !file.isEmpty else { throw .malformed(.vmdkDescriptor) }
        var offset: UInt64 = 0
        if !tail.isEmpty {
            guard type != .sparse, tail.isASCIIDigits(), let parsed = UInt64(tail) else {
                throw .malformed(.vmdkDescriptor)
            }
            offset = parsed
        }
        return Extent(sectors: sectors, type: type, file: file, offset: offset)
    }

    private static func unquoted(_ value: String) -> String {
        guard value.count >= 2, value.first == "\"", value.last == "\"" else { return value }
        return String(value.dropFirst().dropLast())
    }
}
