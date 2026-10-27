import Darwin
import Foundation
import Synchronization

// A machine's RAM in a file of 1 MiB blocks (ADR-0064): a block that holds a page of data is written whole, its other
// pages from a buffer of zeros so that untouched ones are never read, and a block without data is a hole.
enum MemoryImage {
    static let threadCount = 4
    static let stripe = 64 << 20
    static let block = 1 << 20
    static let page = 16 << 10

    // pwritev(2), which tests replace to fail a write.
    typealias Writer =
        @Sendable (
            _ descriptor: Int32, _ vectors: UnsafePointer<iovec>, _ count: Int32, _ offset: off_t
        ) -> Int

    // Returns the bytes written, whole blocks; on a failure no file is left.
    static func write(
        _ memory: GuestMemory, to url: URL, using writer: @escaping Writer = { pwritev($0, $1, $2, $3) }
    ) throws -> Int {
        let size = Int(memory.size)
        let descriptor = open(url.path, O_CREAT | O_TRUNC | O_RDWR | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw writeFailure(errno, url) }
        var isComplete = false
        defer {
            close(descriptor)
            if !isComplete { unlink(url.path) }
        }
        guard fcntl(descriptor, F_NOCACHE, 1) != -1, ftruncate(descriptor, off_t(size)) == 0 else {
            throw writeFailure(errno, url)
        }
        let zeros = Zeros()
        let written = Atomic(0)
        let failure = Mutex<Int32?>(nil)
        // Each stripe's runs of blocks, which the holes are punched between: the memory stands still meanwhile.
        let runs = Mutex([[Range<Int>]](repeating: [], count: stripes(in: size)))
        DispatchQueue.concurrentPerform(iterations: threadCount) { worker in
            for stripe in stride(from: worker, to: stripes(in: size), by: threadCount) {
                let range = range(ofStripe: stripe, in: size)
                let data = dataPages(of: memory, in: range)
                let blocks = blockRuns(holding: data, in: range)
                runs.withLock { $0[stripe] = blocks }
                for run in blocks {
                    guard failure.withLock({ $0 == nil }) else { return }
                    let pieces = vectors(for: run, of: memory, data: data, in: range, zeros: zeros.pointer)
                    if let error = writeAll(descriptor, pieces, at: run.lowerBound, writer) {
                        failure.withLock { $0 = $0 ?? error }
                        return
                    }
                    written.add(run.count, ordering: .relaxed)
                }
            }
        }
        if let error = failure.withLock({ $0 }) {
            throw writeFailure(error, url)
        }
        guard fcntl(descriptor, F_FULLFSYNC) != -1 else { throw writeFailure(errno, url) }
        // A hole only saves room, as a block reads as zeros either way, so a volume without holes is no failure.
        let stripeRuns = runs.withLock { $0 }
        DispatchQueue.concurrentPerform(iterations: threadCount) { worker in
            for stripe in stride(from: worker, to: stripes(in: size), by: threadCount) {
                for hole in gaps(between: stripeRuns[stripe], in: range(ofStripe: stripe, in: size)) {
                    var punch = fpunchhole_t(
                        fp_flags: 0, reserved: 0, fp_offset: off_t(hole.lowerBound), fp_length: off_t(hole.count))
                    guard fcntl(descriptor, F_PUNCHHOLE, &punch) != -1 else { return }
                }
            }
        }
        guard fcntl(descriptor, F_FULLFSYNC) != -1 else { throw writeFailure(errno, url) }
        isComplete = true
        return written.load(ordering: .relaxed)
    }

    // A block of zeros, which every thread writes from and nothing writes to.
    private final class Zeros: @unchecked Sendable {
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: MemoryImage.block, alignment: MemoryImage.page)

        init() {
            pointer.initializeMemory(as: UInt8.self, repeating: 0, count: MemoryImage.block)
        }

        deinit {
            pointer.deallocate()
        }
    }

    // Into memory nothing has written since it was mapped, so that what the file leaves as holes reads as zeros.
    // Returns the bytes of data read.
    static func read(from url: URL, into memory: GuestMemory) throws -> Int {
        let size = Int(memory.size)
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { throw readFailure(errno, url) }
        defer { close(descriptor) }
        var status = stat()
        guard fstat(descriptor, &status) == 0, fcntl(descriptor, F_NOCACHE, 1) != -1 else {
            throw readFailure(errno, url)
        }
        guard status.st_size == off_t(size) else {
            throw HypervisorError.savedStateUnusable(
                "\(url.lastPathComponent) holds \(status.st_size) bytes, and the machine has \(size) of memory")
        }
        let pieces = stripePieces(of: try dataRegions(of: descriptor, size: size))
        let read = Atomic(0)
        let failure = Mutex<Int32?>(nil)
        DispatchQueue.concurrentPerform(iterations: threadCount) { worker in
            for index in stride(from: worker, to: pieces.count, by: threadCount) {
                guard failure.withLock({ $0 == nil }) else { return }
                if let error = readAll(descriptor, memory.pointer + pieces[index].lowerBound, pieces[index]) {
                    failure.withLock { $0 = $0 ?? error }
                    return
                }
                read.add(pieces[index].count, ordering: .relaxed)
            }
        }
        if let error = failure.withLock({ $0 }) {
            throw readFailure(error, url)
        }
        return read.load(ordering: .relaxed)
    }

    // Each region cut at the stripes' edges.
    private static func stripePieces(of regions: [Range<Int>]) -> [Range<Int>] {
        var pieces: [Range<Int>] = []
        for region in regions {
            var start = region.lowerBound
            while start < region.upperBound {
                let end = min(region.upperBound, (start / stripe + 1) * stripe)
                pieces.append(start..<end)
                start = end
            }
        }
        return pieces
    }

    private static func stripes(in size: Int) -> Int {
        (size + stripe - 1) / stripe
    }

    private static func range(ofStripe index: Int, in size: Int) -> Range<Int> {
        index * stripe..<min(size, (index + 1) * stripe)
    }

    // Whether each page in `range` holds anything but zeros. A page that is neither in memory nor paged out was never
    // touched: reading it would have the host fill it with zeros and keep it.
    private static func dataPages(of memory: GuestMemory, in range: Range<Int>) -> [Bool] {
        let touched = touchedPages(of: memory, in: range)
        return touched.indices.map { index in
            let offset = range.lowerBound + index * page
            return touched[index] && !isZero(memory.pointer + offset, count: min(page, range.upperBound - offset))
        }
    }

    private static func blockRuns(holding data: [Bool], in range: Range<Int>) -> [Range<Int>] {
        let pagesPerBlock = block / page
        var runs: [Range<Int>] = []
        var offset = range.lowerBound
        while offset < range.upperBound {
            let end = min(range.upperBound, offset + block)
            let first = (offset - range.lowerBound) / page
            if data[first..<min(data.count, first + pagesPerBlock)].contains(true) {
                if let last = runs.last, last.upperBound == offset {
                    runs[runs.count - 1] = last.lowerBound..<end
                } else {
                    runs.append(offset..<end)
                }
            }
            offset = end
        }
        return runs
    }

    // A run's pages of data from the memory, and the rest from `zeros`, a block at most each.
    private static func vectors(
        for run: Range<Int>, of memory: GuestMemory, data: [Bool], in range: Range<Int>,
        zeros: UnsafeMutableRawPointer
    ) -> [iovec] {
        var pieces: [iovec] = []
        var offset = run.lowerBound
        while offset < run.upperBound {
            let isData = data[(offset - range.lowerBound) / page]
            var end = offset
            while end < run.upperBound, data[(end - range.lowerBound) / page] == isData,
                isData || end - offset < block
            {
                end = min(run.upperBound, end + page)
            }
            pieces.append(iovec(iov_base: isData ? memory.pointer + offset : zeros, iov_len: end - offset))
            offset = end
        }
        return pieces
    }

    // By mincore(2), for each page in `range`; all of them when it fails.
    private static func touchedPages(of memory: GuestMemory, in range: Range<Int>) -> [Bool] {
        let pages = (range.count + page - 1) / page
        let hostPage = Int(getpagesize())
        var residency = [CChar](repeating: 0, count: (range.count + hostPage - 1) / hostPage)
        guard mincore(memory.pointer + range.lowerBound, range.count, &residency) == 0 else {
            return [Bool](repeating: true, count: pages)
        }
        let touched = CChar(MINCORE_INCORE | MINCORE_PAGED_OUT)
        return (0..<pages).map { index in
            let first = index * page / hostPage
            let last = (min(range.count, (index + 1) * page) - 1) / hostPage
            return residency[first...last].contains { $0 & touched != 0 }
        }
    }

    private static func gaps(between runs: [Range<Int>], in range: Range<Int>) -> [Range<Int>] {
        var gaps: [Range<Int>] = []
        var offset = range.lowerBound
        for run in runs + [range.upperBound..<range.upperBound] {
            if run.lowerBound > offset {
                gaps.append(offset..<run.lowerBound)
            }
            offset = run.upperBound
        }
        return gaps
    }

    // Every byte equals the first, which is zero.
    private static func isZero(_ bytes: UnsafeRawPointer, count: Int) -> Bool {
        bytes.load(as: UInt8.self) == 0 && memcmp(bytes, bytes + 1, count - 1) == 0
    }

    // The regions SEEK_DATA and SEEK_HOLE give, within the first `size` bytes.
    private static func dataRegions(of descriptor: Int32, size: Int) throws -> [Range<Int>] {
        var regions: [Range<Int>] = []
        var offset = 0
        while offset < size {
            let start = lseek(descriptor, off_t(offset), SEEK_DATA)
            guard start >= 0 else {
                if errno == ENXIO { break }
                throw HypervisorError.savedStateUnusable(
                    "cannot find its memory's data: \(String(cString: strerror(errno)))")
            }
            let end = lseek(descriptor, start, SEEK_HOLE)
            guard end > start else {
                throw HypervisorError.savedStateUnusable(
                    "cannot find its memory's data: \(String(cString: strerror(errno)))")
            }
            regions.append(Int(start)..<min(size, Int(end)))
            offset = Int(end)
        }
        return regions
    }

    // IOV_MAX vectors a call at most, again after a short write.
    private static func writeAll(_ descriptor: Int32, _ pieces: [iovec], at offset: Int, _ writer: Writer) -> Int32? {
        var pieces = pieces[...]
        var offset = offset
        while !pieces.isEmpty {
            let count = min(pieces.count, Int(IOV_MAX))
            let written = Array(pieces.prefix(count)).withUnsafeBufferPointer { vectors in
                vectors.baseAddress.map { writer(descriptor, $0, Int32(count), off_t(offset)) } ?? 0
            }
            guard written > 0 else { return written < 0 ? errno : EIO }
            offset += written
            var left = written
            while let first = pieces.first, left >= first.iov_len {
                left -= first.iov_len
                pieces.removeFirst()
            }
            if left > 0, let first = pieces.first {
                pieces[pieces.startIndex] = iovec(
                    iov_base: first.iov_base?.advanced(by: left), iov_len: first.iov_len - left)
            }
        }
        return nil
    }

    private static func readAll(_ descriptor: Int32, _ bytes: UnsafeMutableRawPointer, _ range: Range<Int>) -> Int32? {
        var done = 0
        while done < range.count {
            let read = pread(descriptor, bytes + done, range.count - done, off_t(range.lowerBound + done))
            guard read > 0 else { return read < 0 ? errno : EIO }
            done += read
        }
        return nil
    }

    private static func writeFailure(_ error: Int32, _ url: URL) -> HypervisorError {
        guard error != ENOSPC, error != EDQUOT else {
            return .snapshotFailed(MachineHolds.fullVolume(holding: url.path))
        }
        return .snapshotFailed("cannot write \(url.path): \(String(cString: strerror(error)))")
    }

    private static func readFailure(_ error: Int32, _ url: URL) -> HypervisorError {
        .savedStateUnusable("cannot read \(url.path): \(String(cString: strerror(error)))")
    }
}
