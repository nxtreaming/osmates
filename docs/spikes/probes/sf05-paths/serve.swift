// Probe for SF-05: the Mac's side of the guest's traffic, in a process of its own so that the harness's CPU
// time is the relay's alone. Evidence, not product code.
//
//   serve <dir>   47900: the guest's control loop polls for <dir>/queue/<id>.sh and posts <dir>/results/<id>.out
//                 47902: a sink that counts and hashes what the guest sends; 47903: a source that sends
//                 <dir>/source-bytes (4 GiB by default) of a repeating pseudo-random block and hashes them; 47904:
//                 closes each connection as it takes it, for P1 (f)'s connection storms; UDP 47910: the guest probe's
//                 datagrams, logged at their first, after each gap over 50 ms and every 10 s. Only peers in
//                 192.168.0.0/16 are served.
import CryptoKit
import Darwin
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
let stampFormat: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss.SSS"
    return f
}()
let sayLock = NSLock()
func say(_ s: String) {
    sayLock.lock()
    print("[\(stampFormat.string(from: Date()))] \(s)")
    fflush(stdout)
    sayLock.unlock()
}

let dir = URL(filePath: CommandLine.arguments[1])
for sub in ["queue", "sent", "results"] {
    try? FileManager.default.createDirectory(at: dir.appending(path: sub), withIntermediateDirectories: true)
}

func listen(_ port: UInt16) -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
    var a = sockaddr_in()
    a.sin_family = sa_family_t(AF_INET)
    a.sin_port = port.bigEndian
    a.sin_addr = in_addr(s_addr: INADDR_ANY)
    let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    guard r == 0, Darwin.listen(fd, 64) == 0 else {
        say("listen on \(port) failed: errno \(errno)")
        exit(1)
    }
    return fd
}

func accepting(_ port: UInt16, _ handle: @escaping (Int32, String) -> Void) {
    let fd = listen(port)
    Thread {
        while true {
            var peer = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &length) } }
            guard client >= 0 else { continue }
            let address = UInt32(bigEndian: peer.sin_addr.s_addr)
            let text = "\(address >> 24).\((address >> 16) & 0xff).\((address >> 8) & 0xff).\(address & 0xff)"
            guard address >> 16 == 0xc0a8 else {
                say("refused \(text) on \(port)")
                close(client)
                continue
            }
            var on: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            Thread { handle(client, text) }.start()
        }
    }.start()
}

func readAll(_ fd: Int32) -> Data {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 65536)
    while true {
        let n = recv(fd, &buffer, buffer.count, 0)
        if n <= 0 { break }
        data.append(contentsOf: buffer[0..<n])
    }
    return data
}

func sendAll(_ fd: Int32, _ data: Data) {
    data.withUnsafeBytes { b in
        var off = 0
        while off < b.count {
            let n = send(fd, b.baseAddress! + off, b.count - off, 0)
            if n <= 0 { break }
            off += n
        }
    }
}

let queueLock = NSLock()
accepting(47900) { fd, peer in
    defer { close(fd) }
    var line = Data()
    var byte: UInt8 = 0
    while line.count < 4096, recv(fd, &byte, 1, 0) == 1, byte != 10 { line.append(byte) }
    let words = String(decoding: line, as: UTF8.self).split(separator: " ").map(String.init)
    switch words.first {
    case "poll":
        queueLock.lock()
        let queued = ((try? FileManager.default.contentsOfDirectory(atPath: dir.appending(path: "queue").path)) ?? []).filter { $0.hasSuffix(".sh") }.sorted()
        var reply = Data("none\n".utf8)
        if let next = queued.first {
            let from = dir.appending(path: "queue/\(next)"), to = dir.appending(path: "sent/\(next)")
            let script = (try? Data(contentsOf: from)) ?? Data()
            try? FileManager.default.moveItem(at: from, to: to)
            let id = String(next.dropLast(3))
            reply = Data("\(id)\n".utf8) + script
            say("SENT \(id) to \(peer)")
        }
        queueLock.unlock()
        say("POLL \(peer) \(words.dropFirst().joined(separator: " "))")
        sendAll(fd, reply)
    case "result":
        let id = words.count > 1 ? words[1] : "unknown"
        let body = readAll(fd)
        try? body.write(to: dir.appending(path: "results/\(id).out"))
        say("RESULT \(id) \(body.count)B from \(peer)")
    default:
        say("unknown control line from \(peer): \(words)")
    }
}

func hex(_ digest: SHA256.Digest) -> String {
    digest.map { String(format: "%02x", $0) }.joined()
}

accepting(47902) { fd, peer in
    defer { close(fd) }
    let start = Date()
    var total = 0
    var hasher = SHA256()
    let size = 4 << 20
    let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16)
    defer { buffer.deallocate() }
    while true {
        let n = recv(fd, buffer, size, 0)
        if n <= 0 { break }
        hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: n))
        total += n
    }
    let seconds = Date().timeIntervalSince(start)
    say(String(format: "SINK %@ %d bytes in %.3f s = %.3f Gbit/s sha256 %@", peer, total, seconds, Double(total) * 8 / seconds / 1e9, hex(hasher.finalize())))
}

// The source repeats a block whose length is no multiple of a page or a segment size, so a lost, doubled or moved
// segment changes the hash.
let sourceBlock: [UInt8] = {
    var state: UInt64 = 0x05A7_0000_0000_0005
    return (0..<1_048_573).map { _ in
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return UInt8(truncatingIfNeeded: state >> 56)
    }
}()

accepting(47903) { fd, peer in
    defer { close(fd) }
    let want = Int((try? String(contentsOf: dir.appending(path: "source-bytes"), encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") ?? (4 << 30)
    let start = Date()
    var total = 0
    var hasher = SHA256()
    sourceBlock.withUnsafeBytes { block in
        var offset = 0
        while total < want {
            let n = send(fd, block.baseAddress! + offset, min(block.count - offset, want - total), 0)
            if n <= 0 { break }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(rebasing: block[offset..<(offset + n)]))
            total += n
            offset = (offset + n) % block.count
        }
    }
    shutdown(fd, SHUT_WR)
    var byte: UInt8 = 0
    while recv(fd, &byte, 1, 0) > 0 {}
    let seconds = Date().timeIntervalSince(start)
    say(String(format: "SOURCE %@ %d bytes in %.3f s = %.3f Gbit/s sha256 %@", peer, total, seconds, Double(total) * 8 / seconds / 1e9, hex(hasher.finalize())))
}

// Each connection closed as it is taken, on the accepting thread; a line every 1,000.
Thread {
    let fd = listen(47904)
    var taken = 0
    while true {
        var peer = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let client = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(fd, $0, &length) } }
        guard client >= 0 else { continue }
        close(client)
        taken += 1
        if taken % 1000 == 0 { say("STORM \(taken) connections taken") }
    }
}.start()


// "<label> <seq> <guest realtime> <guest monotonic>" datagrams from sf05-probe.py.
Thread {
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
    var a = sockaddr_in()
    a.sin_family = sa_family_t(AF_INET)
    a.sin_port = UInt16(47910).bigEndian
    a.sin_addr = in_addr(s_addr: INADDR_ANY)
    var size: Int32 = 4 << 20
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
    let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    guard r == 0 else {
        say("UDP bind on 47910 failed: errno \(errno)")
        return
    }
    var buffer = [UInt8](repeating: 0, count: 2048)
    var last: [String: (at: Date, text: String)] = [:]
    var counts: [String: Int] = [:]
    var report = Date().addingTimeInterval(10)
    var tv = timeval(tv_sec: 1, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    while true {
        var peer = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &length) } }
        let now = Date()
        if n > 0, UInt32(bigEndian: peer.sin_addr.s_addr) >> 16 == 0xc0a8 {
            let text = String(decoding: buffer[0..<n], as: UTF8.self)
            let label = String(text.split(separator: " ").first ?? "?")
            let address = UInt32(bigEndian: peer.sin_addr.s_addr)
            let from = "\(address >> 24).\((address >> 16) & 0xff).\((address >> 8) & 0xff).\(address & 0xff)"
            if let previous = last[label] {
                let gap = now.timeIntervalSince(previous.at)
                if gap > 0.05 { say(String(format: "UDP %@ GAP %.3f s: last [%@] next [%@] from %@", label, gap, previous.text, text, from)) }
            } else {
                say("UDP \(label) FIRST [\(text)] from \(from)")
            }
            last[label] = (now, text)
            counts[label, default: 0] += 1
        }
        if now >= report {
            if !counts.isEmpty { say("UDP counts in 10 s: \(counts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))") }
            counts = [:]
            report = now.addingTimeInterval(10)
        }
    }
}.start()
say("serving \(dir.path) on 47900, 47902, 47903, 47904 and UDP 47910")
while true { sleep(3600) }
