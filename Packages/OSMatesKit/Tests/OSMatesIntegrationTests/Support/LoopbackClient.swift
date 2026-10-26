import CryptoKit
import Darwin
import Foundation
import Synchronization

// A program on the Mac that reaches a forward at 127.0.0.1 or ::1, with blocking BSD sockets that time out (ADR-0084).
final class LoopbackClient {
    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    let descriptor: Int32

    // "127.0.0.1" or "::1".
    init(_ address: String, port: UInt16, type: Int32 = SOCK_STREAM, timeout: Int = 30) throws {
        let family = address.contains(":") ? AF_INET6 : AF_INET
        descriptor = socket(family, type, 0)
        guard descriptor >= 0 else { throw Self.failure("socket") }
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var limit = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        guard Self.withAddress(address, port, { Darwin.connect(descriptor, $0, $1) }) == 0 else {
            let failure = Self.failure("connect to \(address):\(port)")
            close(descriptor)
            throw failure
        }
    }

    deinit {
        close(descriptor)
    }

    private static func failure(_ what: String) -> Failure {
        Failure(description: "\(what): \(String(cString: strerror(errno)))")
    }

    static func withAddress<Result>(
        _ address: String, _ port: UInt16, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Result
    ) -> Result {
        if address.contains(":") {
            var socket = sockaddr_in6()
            socket.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            socket.sin6_family = sa_family_t(AF_INET6)
            socket.sin6_port = port.bigEndian
            inet_pton(AF_INET6, address, &socket.sin6_addr)
            return withUnsafePointer(to: &socket) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    body($0, socklen_t(MemoryLayout<sockaddr_in6>.size))
                }
            }
        }
        var socket = sockaddr_in()
        socket.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        socket.sin_family = sa_family_t(AF_INET)
        socket.sin_port = port.bigEndian
        inet_pton(AF_INET, address, &socket.sin_addr)
        return withUnsafePointer(to: &socket) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { body($0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
    }

    // Whether a TCP connect to the address is refused, as when nothing listens there.
    static func refuses(_ address: String, port: UInt16) -> Bool {
        do {
            _ = try LoopbackClient(address, port: port, timeout: 5)
            return false
        } catch {
            return String(describing: error).contains("refused")
        }
    }

    func send(_ data: Data) throws {
        var offset = 0
        while offset < data.count {
            let written = data[offset...].withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
            guard written > 0 else { throw Self.failure("write") }
            offset += written
        }
    }

    // shutdown(SHUT_WR): the guest's side reads its end, and may still write.
    func finish() {
        shutdown(descriptor, SHUT_WR)
    }

    // Up to `count` bytes, nil at the end.
    func receive(upTo count: Int = 65_536) throws -> Data? {
        var buffer = [UInt8](repeating: 0, count: count)
        let read = Darwin.read(descriptor, &buffer, count)
        guard read >= 0 else { throw Self.failure("read") }
        return read == 0 ? nil : Data(buffer.prefix(read))
    }

    func receiveAll() throws -> Data {
        var data = Data()
        while let chunk = try receive() {
            data.append(chunk)
        }
        return data
    }

    // What a read ends with: 0 for the end, else the error, such as ECONNRESET for a reset.
    func ending() -> Int32 {
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let read = Darwin.read(descriptor, &buffer, buffer.count)
            if read < 0 { return errno }
            if read == 0 { return 0 }
        }
    }

    // Sends the file and closes its writing while a thread hashes what comes back; the SHA-256, in lowercase hex, and
    // how long the round took.
    func echo(_ file: URL) throws -> (sha256: String, bytes: Int, took: Duration) {
        let reader = FileHandle(forReadingAtPath: file.path)
        guard let reader else { throw Failure(description: "cannot read \(file.path)") }
        defer { try? reader.close() }
        let started = ContinuousClock.now
        let hashed = Hashed(descriptor)
        while let chunk = try reader.read(upToCount: 1 << 20), !chunk.isEmpty {
            try send(chunk)
        }
        finish()
        let (sha256, bytes) = try hashed.wait()
        return (sha256, bytes, ContinuousClock.now - started)
    }

    func echo(_ data: Data) throws -> Data {
        let collected = Collected(descriptor)
        try send(data)
        finish()
        return try collected.wait()
    }

    // MARK: - UDP

    func sendDatagram(_ data: Data) throws {
        let sent = data.withUnsafeBytes { Darwin.send(descriptor, $0.baseAddress, $0.count, 0) }
        guard sent == data.count else { throw Self.failure("send of \(data.count) bytes") }
    }

    func receiveDatagram() throws -> Data {
        var buffer = [UInt8](repeating: 0, count: 70_000)
        let read = recv(descriptor, &buffer, buffer.count, 0)
        guard read >= 0 else { throw Self.failure("recv") }
        return Data(buffer.prefix(read))
    }

    func setSendBuffer(_ size: Int32) {
        var size = size
        setsockopt(descriptor, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
    }
}

// What a thread reads until the end, hashed as it comes.
private final class Hashed: Sendable {
    private let result = Mutex<Result<(String, Int), LoopbackClient.Failure>>(.failure(.init(description: "not read")))
    private let done = DispatchSemaphore(value: 0)

    init(_ descriptor: Int32) {
        Thread {
            var hash = SHA256()
            var total = 0
            var buffer = [UInt8](repeating: 0, count: 1 << 20)
            while true {
                let read = Darwin.read(descriptor, &buffer, buffer.count)
                if read < 0 {
                    let reason = String(cString: strerror(errno))
                    self.result.withLock { $0 = .failure(.init(description: "read: \(reason)")) }
                    break
                }
                if read == 0 {
                    let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
                    self.result.withLock { $0 = .success((digest, total)) }
                    break
                }
                hash.update(data: buffer[..<read])
                total += read
            }
            self.done.signal()
        }.start()
    }

    func wait() throws -> (String, Int) {
        done.wait()
        return try result.withLock { $0 }.get()
    }
}

private final class Collected: Sendable {
    private let result = Mutex<Result<Data, LoopbackClient.Failure>>(.failure(.init(description: "not read")))
    private let done = DispatchSemaphore(value: 0)

    init(_ descriptor: Int32) {
        Thread {
            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 1 << 20)
            while true {
                let read = Darwin.read(descriptor, &buffer, buffer.count)
                if read < 0 {
                    let reason = String(cString: strerror(errno))
                    self.result.withLock { $0 = .failure(.init(description: "read: \(reason)")) }
                    break
                }
                if read == 0 {
                    let collected = data
                    self.result.withLock { $0 = .success(collected) }
                    break
                }
                data.append(contentsOf: buffer.prefix(read))
            }
            self.done.signal()
        }.start()
    }

    func wait() throws -> Data {
        done.wait()
        return try result.withLock { $0 }.get()
    }
}

// What lsof says the processes listen on or have bound for UDP, as "127.0.0.1:18000" or "[::1]:18000".
enum Listening {
    static func addresses(of processes: [Int32]) throws -> [String] {
        let pids = processes.map(String.init).joined(separator: ",")
        var found: [String] = []
        for selection in [["-iTCP", "-sTCP:LISTEN"], ["-iUDP"]] {
            let output =
                (try? IntegrationEnvironment.run(
                    URL(filePath: "/usr/sbin/lsof"), ["-nP", "-a", "-p", pids] + selection + ["-Fn"])) ?? ""
            found += output.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("n") }.map {
                String($0.dropFirst())
            }
        }
        return found
    }

    static func isLoopback(_ name: String) -> Bool {
        name.hasPrefix("127.") || name.hasPrefix("[::1]:") || name.hasPrefix("localhost:")
    }
}
