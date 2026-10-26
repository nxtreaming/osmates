import Darwin
import Foundation

// The bytes of a file no clone or snapshot of APFS shares, which deleting it frees (getattrlist(2),
// ATTR_CMNEXT_PRIVATESIZE). Blocks two snapshots of a machine share count for neither, so a folder's sum is a lower
// bound (ADR-0079).
enum PrivateSize {
    // Nil when the volume does not report it.
    static func of(_ file: URL) -> UInt64? {
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.forkattr = attrgroup_t(ATTR_CMNEXT_PRIVATESIZE)
        // A length, then the off_t, packed.
        var buffer = [UInt8](repeating: 0, count: MemoryLayout<UInt32>.size + MemoryLayout<off_t>.size)
        let result = buffer.withUnsafeMutableBytes { bytes in
            getattrlist(
                file.path, &request, bytes.baseAddress, bytes.count,
                UInt32(FSOPT_ATTR_CMN_EXTENDED) | UInt32(FSOPT_NOFOLLOW))
        }
        guard result == 0 else { return nil }
        let length = buffer.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        guard length >= UInt32(buffer.count) else { return nil }
        let size = buffer.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset: MemoryLayout<UInt32>.size, as: off_t.self)
        }
        return UInt64(max(size, 0))
    }

    // Over the folder's regular files, its subfolders' too.
    static func ofFiles(in folder: URL) -> UInt64? {
        guard
            let files = FileManager.default.enumerator(
                at: folder, includingPropertiesForKeys: [.isRegularFileKey], options: [])
        else { return nil }
        var total: UInt64 = 0
        for case let file as URL in files {
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
            guard let size = of(file) else { return nil }
            total += size
        }
        return total
    }
}
