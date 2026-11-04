import CryptoKit
import Darwin
import Foundation
import Synchronization

// An HTTP server in the test process, on every address of the host or on one, that guests measure their network
// against: a GET of `/` gets `size` bytes of a pseudo-random stream and one of `/<count>` the first `count`, and a PUT's
// body is hashed and dropped. It serves one connection at a time. Accepting connections from a guest needs no local
// network access (TN3179).
final class ByteServer: Sendable {
    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    // A PUT body taken: its length and its SHA-256, in lowercase hex.
    struct Upload: Equatable {
        var length: Int
        var sha256: String
    }

    // The stream repeats a block whose length is no multiple of a page or a segment size.
    static let block: [UInt8] = {
        var state: UInt64 = 0x05A7_0000_0000_0001
        return (0..<1_048_573).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return UInt8(truncatingIfNeeded: state >> 56)
        }
    }()

    let port: UInt16
    let size: Int
    let uploads = Mutex<[Upload]>([])
    private let listener: Int32

    // An IPv4 address, such as a machine's gateway, takes connections on that address alone. `ipv6` listens on every
    // IPv6 address of the host instead, as the Mac's ULA on a machine's network.
    init(size: Int, address host: String? = nil, ipv6: Bool = false) throws {
        self.size = size
        if ipv6 {
            let made = try Self.listen6()
            listener = made.0
            port = made.1
            let thread = Thread { [self] in serve() }
            thread.name = "ByteServer"
            thread.start()
            return
        }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = INADDR_ANY
        if let host, inet_pton(AF_INET, host, &address.sin_addr) != 1 {
            throw Failure(description: "\(host) is not an IPv4 address")
        }
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { throw Failure(description: "socket: \(String(cString: strerror(errno)))") }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(listener, 4) == 0 else {
            close(listener)
            throw Failure(description: "bind or listen: \(String(cString: strerror(errno)))")
        }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) }
        }
        port = UInt16(bigEndian: address.sin_port)
        self.listener = listener
        let thread = Thread { [self] in serve() }
        thread.name = "ByteServer"
        thread.start()
    }

    private static func listen6() throws -> (Int32, UInt16) {
        var address = sockaddr_in6()
        address.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        address.sin6_family = sa_family_t(AF_INET6)
        address.sin6_addr = in6addr_any
        let listener = socket(AF_INET6, SOCK_STREAM, 0)
        guard listener >= 0 else { throw Failure(description: "socket: \(String(cString: strerror(errno)))") }
        var only: Int32 = 1
        setsockopt(listener, IPPROTO_IPV6, IPV6_V6ONLY, &only, socklen_t(MemoryLayout<Int32>.size))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in6>.size))
            }
        }
        guard bound == 0, Darwin.listen(listener, 4) == 0 else {
            close(listener)
            throw Failure(description: "bind or listen: \(String(cString: strerror(errno)))")
        }
        var length = socklen_t(MemoryLayout<sockaddr_in6>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &length) }
        }
        return (listener, UInt16(bigEndian: address.sin6_port))
    }

    func stop() {
        Darwin.shutdown(listener, SHUT_RDWR)
        close(listener)
    }

    // The SHA-256 of the stream's first `count` bytes, in lowercase hex.
    static func sha256(ofFirst count: Int) -> String {
        var hash = SHA256()
        var hashed = 0
        block.withUnsafeBytes { block in
            while hashed < count {
                let length = min(block.count, count - hashed)
                hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: block[0..<length]))
                hashed += length
            }
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func serve() {
        while true {
            let connection = accept(listener, nil, nil)
            guard connection >= 0 else { return }
            // A guest that goes away mid-transfer ends the transfer, not the test process.
            var on: Int32 = 1
            setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            answer(connection)
            close(connection)
        }
    }

    private func answer(_ connection: Int32) {
        var head = Data()
        var byte: UInt8 = 0
        while !head.suffix(4).elementsEqual([13, 10, 13, 10]), head.count < 16384 {
            let count = read(connection, &byte, 1)
            if count < 0, errno == EINTR { continue }
            guard count == 1 else { return }
            head.append(byte)
        }
        let lines = String(decoding: head, as: UTF8.self).lowercased().components(separatedBy: "\r\n")
        let length = lines.lazy.compactMap { line in
            line.hasPrefix("content-length:") ? Int(line.dropFirst(15).trimmingCharacters(in: .whitespaces)) : nil
        }.first
        let request = lines.first?.split(separator: " ") ?? []
        if request.first == "put" {
            if lines.contains("expect: 100-continue") { send(connection, "HTTP/1.1 100 Continue\r\n\r\n") }
            var remaining = length ?? 0
            var hash = SHA256()
            var buffer = [UInt8](repeating: 0, count: 1 << 20)
            while remaining > 0 {
                let count = buffer.withUnsafeMutableBytes { buffer in
                    let count = read(connection, buffer.baseAddress, min(buffer.count, remaining))
                    if count > 0 { hash.update(bufferPointer: UnsafeRawBufferPointer(rebasing: buffer[0..<count])) }
                    return count
                }
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { break }
                remaining -= count
            }
            let upload = Upload(
                length: (length ?? 0) - remaining, sha256: hash.finalize().map { String(format: "%02x", $0) }.joined())
            uploads.withLock { $0.append(upload) }
            send(connection, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n")
            return
        }
        let count = request.count > 1 ? Int(request[1].dropFirst()) ?? size : size
        send(connection, "HTTP/1.1 200 OK\r\nContent-Length: \(count)\r\nConnection: close\r\n\r\n")
        var sent = 0
        Self.block.withUnsafeBytes { block in
            guard let base = block.baseAddress else { return }
            while sent < count {
                let start = sent % block.count
                let written = write(connection, base + start, min(block.count - start, count - sent))
                if written < 0, errno == EINTR { continue }
                guard written > 0 else { return }
                sent += written
            }
        }
    }

    private func send(_ connection: Int32, _ text: String) {
        _ = Array(text.utf8).withUnsafeBytes { write(connection, $0.baseAddress, $0.count) }
    }
}
