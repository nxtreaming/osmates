import Darwin
import Foundation
import OSMatesApplication

@testable import OSMatesHypervisor

// Disc images in the temporary folder, each block starting with its number, low byte first; opened as the worker opens
// one (ADR-0152).
enum TestDiscs {
    static func image(blocks: Int, numberedFrom first: Int = 0) throws -> URL {
        let image = FileManager.default.temporaryDirectory.appending(path: "osmates-disc-\(UUID().uuidString).iso")
        var contents = Data(count: blocks * OpticalDrive.blockSize)
        for block in 0..<blocks {
            contents[block * OpticalDrive.blockSize] = UInt8(truncatingIfNeeded: first + block)
            contents[block * OpticalDrive.blockSize + 1] = UInt8(truncatingIfNeeded: (first + block) >> 8)
        }
        try contents.write(to: image)
        return image
    }

    static func open(_ image: URL) throws -> OpenedDisc {
        let descriptor = Darwin.open(image.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var status = stat()
        fstat(descriptor, &status)
        return OpenedDisc(descriptor: descriptor, size: UInt64(status.st_size), path: image)
    }

    static func disc(
        _ image: URL,
        readImage: @escaping @Sendable (Int32, UnsafeMutableRawPointer, Int, off_t) -> Int = { pread($0, $1, $2, $3) }
    ) throws -> OpticalDisc {
        OpticalDisc(try open(image), readImage: readImage)
    }
}

extension OpticalDrive {
    // A drive with the image's disc in, as most tests have it.
    convenience init(
        image: URL, serial: String, now: @escaping () -> ContinuousClock.Instant = { .now },
        readImage: @escaping @Sendable (Int32, UnsafeMutableRawPointer, Int, off_t) -> Int = { pread($0, $1, $2, $3) }
    ) throws {
        self.init(disc: try TestDiscs.disc(image, readImage: readImage), serial: serial, now: now)
    }
}
