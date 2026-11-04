import Darwin
import Foundation
import OSMatesApplication

// A disc in a drive: the image the worker opened, read in 2048-byte sectors. A read holds the disc it reads, so an
// eject never closes the descriptor under the reader thread (ADR-0152).
final class OpticalDisc: Sendable {
    let image: OpenedDisc
    // READ CAPACITY names the last block in 32 bits.
    let blocks: UInt64
    // pread(2), which tests replace to hold or fail a read.
    private let readImage: @Sendable (Int32, UnsafeMutableRawPointer, Int, off_t) -> Int

    init(
        _ image: OpenedDisc,
        readImage: @escaping @Sendable (Int32, UnsafeMutableRawPointer, Int, off_t) -> Int = { pread($0, $1, $2, $3) }
    ) {
        self.image = image
        self.readImage = readImage
        blocks = min(image.size / UInt64(OpticalDrive.blockSize), 1 << 32)
    }

    // Fills `buffer` with the disc's bytes from `offset`; false when a read fails or the file ends first, as when the
    // person's file shrank, which the drive reports as a medium error.
    func read(at offset: UInt64, into buffer: UnsafeMutableRawBufferPointer) -> Bool {
        guard let base = buffer.baseAddress else { return true }
        var position = 0
        while position < buffer.count {
            let got = readImage(
                image.descriptor, base + position, buffer.count - position, off_t(offset) + off_t(position))
            if got <= 0 { return false }
            position += got
        }
        return true
    }
}
