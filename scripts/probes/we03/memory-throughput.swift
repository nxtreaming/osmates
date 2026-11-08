// Memory throughput probe: guest memory written to a file and read back the way MemoryImage does it, with F_NOCACHE,
// 64 MiB stripes and F_FULLFSYNC, on 1, 4 and 8 threads. The sparse passes leave half the 1 MiB blocks zero and a
// quarter of the 16 KiB pages of the others, skip zero runs of a whole unit (16 KiB, then 1 MiB), and show what APFS
// keeps as holes, before and after the runs are punched.
//
// Usage: memory-throughput <folder> [GiB]
import Darwin
import Dispatch
import Foundation

setvbuf(stdout, nil, _IONBF, 0)
let folder = CommandLine.arguments[1]
let gibibytes = CommandLine.arguments.count > 2 ? Int(CommandLine.arguments[2]) ?? 8 : 8
let size = gibibytes << 30
let page = 16 << 10
let block = 1 << 20
let stripe = 64 << 20

func fail(_ what: String) -> Never {
    print("\(what): \(String(cString: strerror(errno)))")
    exit(1)
}

func now() -> UInt64 { clock_gettime_nsec_np(CLOCK_UPTIME_RAW) }
func seconds(since start: UInt64) -> Double { Double(now() - start) / 1e9 }
func rate(_ bytes: Int, _ seconds: Double) -> String { String(format: "%.2f GB/s", Double(bytes) / seconds / 1e9) }
func format(_ seconds: Double) -> String { String(format: "%.2f s", seconds) }

func anonymous() -> UnsafeMutableRawPointer {
    guard let pointer = mmap(nil, size, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0), pointer != MAP_FAILED
    else { fail("mmap") }
    return pointer
}

func mix(_ value: UInt64) -> UInt64 {
    var z = value &+ 0x9E37_79B9_7F4A_7C15
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
}

func isZeroPage(at offset: Int, sparse: Bool) -> Bool {
    guard sparse else { return false }
    return mix(UInt64(offset / block) ^ 0xB10C) & 1 == 0 || mix(UInt64(offset / page) ^ 0x5EED) & 3 == 0
}

func expected(at offset: Int, sparse: Bool) -> UInt64 {
    isZeroPage(at: offset, sparse: sparse) ? 0 : mix(UInt64(offset))
}

final class Counter: @unchecked Sendable {
    private var value = 0
    private let lock = NSLock()
    func add(_ amount: Int) { lock.withLock { value += amount } }
    var total: Int { lock.withLock { value } }
}

func fill(_ memory: UnsafeMutableRawPointer, sparse: Bool) {
    let words = memory.bindMemory(to: UInt64.self, capacity: size / 8)
    DispatchQueue.concurrentPerform(iterations: size / stripe) { index in
        for word in index * stripe / 8..<(index + 1) * stripe / 8 {
            words[word] = expected(at: word * 8, sparse: sparse)
        }
    }
}

func verify(_ memory: UnsafeMutableRawPointer, sparse: Bool) -> String {
    let words = memory.bindMemory(to: UInt64.self, capacity: size / 8)
    let wrong = Counter()
    DispatchQueue.concurrentPerform(iterations: size / stripe) { index in
        for word in index * stripe / 8..<(index + 1) * stripe / 8 where words[word] != expected(at: word * 8, sparse: sparse) {
            wrong.add(1)
            return
        }
    }
    return wrong.total == 0 ? "every byte" : "WRONG BYTES in \(wrong.total) stripes"
}

func isZero(_ pointer: UnsafeRawPointer, count: Int) -> Bool {
    let words = pointer.assumingMemoryBound(to: UInt64.self)
    for index in 0..<count / 8 where words[index] != 0 { return false }
    return true
}

func writeAll(_ descriptor: Int32, _ pointer: UnsafeRawPointer, _ count: Int, _ offset: Int) {
    var done = 0
    while done < count {
        let written = pwrite(descriptor, pointer + done, count - done, off_t(offset + done))
        guard written > 0 else { fail("pwrite") }
        done += written
    }
}

func readAll(_ descriptor: Int32, _ pointer: UnsafeMutableRawPointer, _ count: Int, _ offset: Int) {
    var done = 0
    while done < count {
        let read = pread(descriptor, pointer + done, count - done, off_t(offset + done))
        guard read > 0 else { fail("pread") }
        done += read
    }
}

func allocated(_ path: String) -> Int {
    var status = stat()
    guard stat(path, &status) == 0 else { fail("stat") }
    return Int(status.st_blocks) * 512
}

// The file's data regions, as SEEK_DATA and SEEK_HOLE give them.
func regions(_ path: String) -> [Range<Int>] {
    let descriptor = open(path, O_RDONLY)
    guard descriptor >= 0 else { fail("open \(path)") }
    defer { close(descriptor) }
    var regions: [Range<Int>] = []
    var offset = 0
    while offset < size {
        let start = lseek(descriptor, off_t(offset), SEEK_DATA)
        guard start >= 0 else { break }
        let end = min(Int(lseek(descriptor, start, SEEK_HOLE)), size)
        regions.append(Int(start)..<end)
        offset = end
    }
    return regions
}

func describe(_ path: String) -> String {
    "allocated \(allocated(path) >> 20) MiB, \(regions(path).count) data regions"
}

// Writes the runs of `unit`s that are not all zero; the units of zeros between them are left unwritten.
func save(_ memory: UnsafeMutableRawPointer, to path: String, threads: Int, unit: Int) -> Int {
    let descriptor = open(path, O_CREAT | O_TRUNC | O_RDWR, 0o600)
    guard descriptor >= 0, fcntl(descriptor, F_NOCACHE, 1) != -1, ftruncate(descriptor, off_t(size)) == 0 else {
        fail("open \(path)")
    }
    defer { close(descriptor) }
    let data = Counter()
    let runs = Counter()
    let start = now()
    DispatchQueue.concurrentPerform(iterations: threads) { worker in
        for index in stride(from: worker, to: size / stripe, by: threads) {
            let end = (index + 1) * stripe
            var offset = index * stripe
            while offset < end {
                guard !isZero(memory + offset, count: unit) else {
                    offset += unit
                    continue
                }
                var runEnd = offset + unit
                while runEnd < end, !isZero(memory + runEnd, count: unit) { runEnd += unit }
                writeAll(descriptor, memory + offset, runEnd - offset, offset)
                data.add(runEnd - offset)
                runs.add(1)
                offset = runEnd
            }
        }
    }
    let written = seconds(since: start)
    let synced = now()
    guard fcntl(descriptor, F_FULLFSYNC) != -1 else { fail("F_FULLFSYNC") }
    let total = seconds(since: start)
    print(
        "  write, \(threads) threads, unit \(unit >> 10) KiB: \(format(written)) writing \(runs.total) runs, "
            + "\(format(seconds(since: synced))) F_FULLFSYNC, \(format(total)) in all; \(data.total >> 20) MiB of data, "
            + "\(rate(data.total, total)) of data, \(rate(size, total)) of memory")
    return data.total
}

func punch(_ path: String, _ memory: UnsafeRawPointer, unit: Int) {
    let descriptor = open(path, O_RDWR)
    guard descriptor >= 0 else { fail("open \(path)") }
    defer { close(descriptor) }
    let start = now()
    var offset = 0
    var punched = 0
    while offset < size {
        guard isZero(memory + offset, count: unit) else {
            offset += unit
            continue
        }
        var end = offset + unit
        while end < size, isZero(memory + end, count: unit) { end += unit }
        var hole = fpunchhole_t(fp_flags: 0, reserved: 0, fp_offset: off_t(offset), fp_length: off_t(end - offset))
        guard fcntl(descriptor, F_PUNCHHOLE, &hole) != -1 else { fail("F_PUNCHHOLE") }
        punched += 1
        offset = end
    }
    guard fcntl(descriptor, F_FULLFSYNC) != -1 else { fail("F_FULLFSYNC") }
    print("  punched \(punched) runs of zero units in \(format(seconds(since: start)))")
}

// Reads every data region into memory nothing has written, as a restore does.
func load(from path: String, threads: Int) -> UnsafeMutableRawPointer {
    let memory = anonymous()
    let start = now()
    let descriptor = open(path, O_RDONLY)
    guard descriptor >= 0, fcntl(descriptor, F_NOCACHE, 1) != -1 else { fail("open \(path)") }
    defer { close(descriptor) }
    var pieces: [Range<Int>] = []
    for region in regions(path) {
        var offset = region.lowerBound
        while offset < region.upperBound {
            let end = min(region.upperBound, (offset / stripe + 1) * stripe)
            pieces.append(offset..<end)
            offset = end
        }
    }
    let list = pieces
    let data = Counter()
    DispatchQueue.concurrentPerform(iterations: threads) { worker in
        for index in stride(from: worker, to: list.count, by: threads) {
            readAll(descriptor, memory + list[index].lowerBound, list[index].count, list[index].lowerBound)
            data.add(list[index].count)
        }
    }
    let total = seconds(since: start)
    print(
        "  read, \(threads) threads: \(format(total)) for \(list.count) pieces, \(data.total >> 20) MiB of data, "
            + "\(rate(data.total, total)) of data, \(rate(size, total)) of memory")
    return memory
}

print("\(gibibytes) GiB in \(folder), stripes of \(stripe >> 20) MiB")
var memory = anonymous()
fill(memory, sparse: false)
for threads in [1, 4, 8] {
    let path = "\(folder)/memory-\(threads).bin"
    _ = save(memory, to: path, threads: threads, unit: page)
    print("  \(describe(path))")
    munmap(memory, size)
    memory = load(from: path, threads: threads)
    print("  read back \(verify(memory, sparse: false))")
    unlink(path)
}
fill(memory, sparse: true)
for unit in [page, block] {
    let path = "\(folder)/memory-sparse-\(unit >> 10).bin"
    _ = save(memory, to: path, threads: 4, unit: unit)
    print("  after F_FULLFSYNC: \(describe(path))")
    if unit == page {
        sleep(35)
        print("  35 s later: \(describe(path))")
    }
    punch(path, memory, unit: unit)
    print("  after punching: \(describe(path))")
    munmap(memory, size)
    memory = load(from: path, threads: 4)
    print("  read back \(verify(memory, sparse: true))")
    unlink(path)
}
munmap(memory, size)
