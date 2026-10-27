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
    func dataExtents() throws -> [Range<UInt64>] {
        var ranges: [Range<UInt64>] = []
        var position: off_t = 0
        while UInt64(position) < size {
            let data = lseek(descriptor, position, SEEK_DATA)
            guard data >= 0 else {
                if errno == ENXIO { break }
                // A file system without SEEK_DATA has one extent.
                return [0..<size]
            }
            var hole = lseek(descriptor, data, SEEK_HOLE)
            if hole < 0 { hole = off_t(size) }
            ranges.append(UInt64(data)..<UInt64(hole))
            position = hole
        }
        return ranges
    }
}
