import Darwin
import Foundation
import OSMatesDomain

// Read with pread; only dataExtents and the xz path move the offset a handed file shares (ADR-0047).
struct ImageInput {
    let descriptor: Int32
    let size: UInt64

    init(_ handle: FileHandle) throws {
        descriptor = handle.fileDescriptor
        var status = stat()
        guard fstat(descriptor, &status) == 0 else {
            throw ImageError.unpackerFailed("the image cannot be read: \(String(cString: strerror(errno)))")
        }
        guard status.st_mode & S_IFMT == S_IFREG else {
            throw ImageError.unpackerFailed("the image is not a regular file")
        }
        size = UInt64(max(status.st_size, 0))
    }

    // Up to `count` bytes: fewer at the end of the file.
    func read(at offset: UInt64, count: Int) throws -> Data {
        guard offset < size, count > 0 else { return Data() }
        let length = Int(min(UInt64(count), size - offset))
        var data = Data(count: length)
        var done = 0
        try data.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
            guard let base = buffer.baseAddress else { return }
            while done < length {
                let result = pread(descriptor, base + done, length - done, off_t(offset) + off_t(done))
                if result < 0, errno == EINTR { continue }
                guard result >= 0 else {
                    throw ImageError.unpackerFailed("the image cannot be read: \(String(cString: strerror(errno)))")
                }
                if result == 0 { break }
                done += result
            }
        }
        return data.prefix(done)
    }

    func read(exactly count: Int, at offset: UInt64) throws -> Data {
        let data = try read(at: offset, count: count)
        guard data.count == count else { throw ImageError.unsupportedImage(.truncated) }
        return data
    }

    // The bytes of the file's data extents, an upper bound of what its copy allocates.
    func dataExtents() -> [Range<UInt64>] {
        var ranges: [Range<UInt64>] = []
        while let extent = nextExtent(from: ranges.last?.upperBound ?? 0) {
            ranges.append(extent)
        }
        return ranges
    }

    // The first bytes of a data extent at or after `offset`; nil past the last.
    func nextExtent(from offset: UInt64) -> Range<UInt64>? {
        guard offset < size else { return nil }
        let data = lseek(descriptor, off_t(offset), SEEK_DATA)
        // A file system without SEEK_DATA has one extent.
        guard data >= 0 else { return errno == ENXIO ? nil : offset..<size }
        let hole = lseek(descriptor, data, SEEK_HOLE)
        let end = hole > data ? UInt64(hole) : size
        return UInt64(data) < end ? UInt64(data)..<end : nil
    }
}
