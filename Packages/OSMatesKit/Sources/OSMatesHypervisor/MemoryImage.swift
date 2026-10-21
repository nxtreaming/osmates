import Darwin
import Foundation
import Synchronization

// A machine's RAM in a file (ADR-0064). Four threads write it in 64 MiB stripes without the page cache. They leave out
// the 16 KiB pages of zeros, without reading those the guest never touched, and punch their runs into holes, which APFS
// otherwise fills now and then. A restore reads the file's data regions back with as many threads into memory nothing
// has written, so the holes stay zero there.
enum MemoryImage {
    static let threadCount = 4
    static let stripe = 64 << 20
    static let page = 16 << 10

    // pwrite(2), which tests replace to fail a write.
    typealias Writer = @Sendable (_ descriptor: Int32, _ bytes: UnsafeRawPointer, _ count: Int, _ offset: off_t) -> Int

    // Returns the bytes of data written; on a failure no file is left.
    static func write(
        _ memory: GuestMemory, to url: URL, using writer: @escaping Writer = { pwrite($0, $1, $2, $3) }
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
        let written = Atomic(0)
        let failure = Mutex<Int32?>(nil)
        // Each stripe's runs of data, which the holes are punched between: the memory stands still meanwhile.
        let runs = Mutex([[Range<Int>]](repeating: [], count: stripes(in: size)))
        DispatchQueue.concurrentPerform(iterations: threadCount) { worker in
            for stripe in stride(from: worker, to: stripes(in: size), by: threadCount) {
                let data = dataRuns(of: memory, in: range(ofStripe: stripe, in: size))
                runs.withLock { $0[stripe] = data }
                for run in data {
                    guard failure.withLock({ $0 == nil }) else { return }
                    if let error = writeAll(descriptor, memory.pointer + run.lowerBound, run, writer) {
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
        // A hole only saves room, as a run reads as zeros either way, so a volume without holes is no failure.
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

    // The runs of pages in `range` that hold anything but zeros. A page that is neither in memory nor paged out was
    // never touched: reading it would have the host fill it with zeros and keep it.
    private static func dataRuns(of memory: GuestMemory, in range: Range<Int>) -> [Range<Int>] {
        let touched = touchedPages(of: memory, in: range)
        var runs: [Range<Int>] = []
        var offset = range.lowerBound
        while offset < range.upperBound {
            let end = min(range.upperBound, offset + page)
            if touched[(offset - range.lowerBound) / page], !isZero(memory.pointer + offset, count: end - offset) {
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

    private static func writeAll(
        _ descriptor: Int32, _ bytes: UnsafeRawPointer, _ range: Range<Int>, _ writer: Writer
    ) -> Int32? {
        var done = 0
        while done < range.count {
            let written = writer(descriptor, bytes + done, range.count - done, off_t(range.lowerBound + done))
            guard written > 0 else { return written < 0 ? errno : EIO }
            done += written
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
