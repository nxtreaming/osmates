// Evidence for ADR-0209, not product code.
import Darwin
import Dispatch
import Foundation
import XPC
import os
import vmnet

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)

let logger = Logger(subsystem: Names.probe, category: "helper")
let sessionLimit = 8
let probeMAC: [UInt8] = [0x02, 0x4f, 0x53, 0x42, 0x00, 0x01]

final class Registry: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var sessions = 0
    private var macs: Set<String> = []
    private var idle: DispatchWorkItem?

    init(limit: Int) {
        self.limit = limit
    }

    func reserve(_ mac: [UInt8]) -> Refusal? {
        lock.withLock {
            if macs.count >= limit { return .tooManySessions }
            guard macs.insert(macText(mac)).inserted else { return .macInUse }
            return nil
        }
    }

    func release(_ mac: [UInt8]) {
        _ = lock.withLock { macs.remove(macText(mac)) }
    }

    func sessionStarted() {
        lock.withLock {
            sessions += 1
            idle?.cancel()
            idle = nil
        }
    }

    func sessionEnded() {
        lock.withLock { sessions -= 1 }
        exitWhenIdle()
    }

    // launchd starts the helper again for the next session.
    func exitWhenIdle(after seconds: Double = 30) {
        let item = DispatchWorkItem { [self] in
            if lock.withLock({ sessions == 0 }) {
                logger.notice("idle for \(Int(seconds), privacy: .public) s, exiting")
                exit(0)
            }
        }
        lock.withLock {
            idle?.cancel()
            idle = item
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + seconds, execute: item)
    }
}

let registry = Registry(limit: sessionLimit)

final class Session: @unchecked Sendable {
    private let lock = NSLock()
    private var mac: [UInt8]?
    private var port: VmnetPort?
    private var pump: FramePump?
    private var socket: Int32 = -1
    private var ended = false
    private let dropped = Dropped()

    func handle(_ message: XPCDictionary) -> XPCDictionary {
        var reply = XPCDictionary()
        switch request(in: message) {
        case .failure(let refusal):
            logger.notice("refused: \(refusal.rawValue, privacy: .public)")
            reply[Key.refused] = refusal.rawValue
        case .success(.stats):
            let counts = lock.withLock { pump?.counts } ?? FramePump.Counts()
            let dropped = dropped.values
            reply[Key.toNetwork] = Int64(counts.toNetwork)
            reply[Key.toGuest] = Int64(counts.toGuest)
            reply[Key.lostToGuest] = Int64(counts.lostToGuest)
            reply[Key.droppedSource] = Int64(dropped.source)
            reply[Key.droppedSize] = Int64(dropped.size)
            reply[Key.notForGuest] = Int64(dropped.notForGuest)
        case .success(.open(let request)):
            if let refusal = open(request, into: &reply) {
                logger.notice("refused: \(refusal.rawValue, privacy: .public)")
                reply[Key.refused] = refusal.rawValue
            }
        }
        return reply
    }

    private func request(in message: XPCDictionary) -> Result<Request, Refusal> {
        var fields: [String: String] = [:]
        var refusal: Refusal?
        var count = 0
        // XPCDictionary offers no sequence to loop over.
        // swift-format-ignore: ReplaceForEachWithForLoop
        message.forEach { (key: String, value: xpc_object_t) in
            count += 1
            guard refusal == nil else { return }
            guard count <= 3 else {
                refusal = .unexpectedKey
                return
            }
            guard xpc_get_type(value) == XPC_TYPE_STRING, xpc_string_get_length(value) <= 64,
                let pointer = xpc_string_get_string_ptr(value)
            else {
                refusal = .notAString
                return
            }
            fields[key] = String(cString: pointer)
        }
        if let refusal { return .failure(refusal) }
        return parseRequest(fields)
    }

    private func open(_ request: OpenRequest, into reply: inout XPCDictionary) -> Refusal? {
        guard lock.withLock({ mac == nil && !ended }) else { return .alreadyOpen }
        guard bridgeableInterfaces().contains(request.interface) else { return .interfaceNotBridgeable }
        if let refusal = registry.reserve(request.mac) { return refusal }
        let (port, report) = startBridged(request.interface)
        logger.notice(
            "bridged on \(request.interface, privacy: .public) for \(macText(request.mac), privacy: .public): \(report, privacy: .public)"
        )
        reply[Key.report] = report
        guard let port else {
            registry.release(request.mac)
            return .vmnet
        }
        guard let (helperEnd, guestEnd) = frameSocketPair() else {
            logger.error("socketpair: errno \(errno, privacy: .public)")
            _ = port.stop()
            registry.release(request.mac)
            return .vmnet
        }
        let mac = request.mac
        let pump = bridgedPump(socket: helperEnd, port: port, mac: mac, dropped: dropped, clamp: false)
        let stillOpen = lock.withLock {
            guard !ended else { return false }
            self.mac = mac
            self.port = port
            self.pump = pump
            socket = helperEnd
            return true
        }
        guard stillOpen else {
            close(helperEnd)
            close(guestEnd)
            _ = port.stop()
            registry.release(mac)
            return .alreadyOpen
        }
        pump.start()
        reply[Key.socket] = xpc_fd_create(guestEnd)
        close(guestEnd)
        reply[Key.mtu] = Int64(port.mtu)
        reply[Key.maximumPacket] = Int64(port.maximumPacket)
        return nil
    }

    func end() {
        let (mac, port, pump, socket) = lock.withLock {
            ended = true
            defer {
                self.pump = nil
                self.port = nil
                self.socket = -1
            }
            return (self.mac, self.port, self.pump, self.socket)
        }
        pump?.stop()
        if socket >= 0 { close(socket) }
        if let port {
            let stopped = port.stop()
            logger.notice("session ended, interface stop: \(stopped, privacy: .public)")
        }
        if let mac { registry.release(mac) }
    }
}

func serve() -> Never {
    logger.notice("serving as uid \(getuid(), privacy: .public)")
    let listener: XPCListener
    do {
        listener = try XPCListener(
            service: Names.helper, requirement: .isFromSameTeam(andMatchesSigningIdentifier: Names.probe)
        ) { request in
            let session = Session()
            registry.sessionStarted()
            return request.accept(
                incomingMessageHandler: { (message: XPCDictionary) -> XPCDictionary? in session.handle(message) },
                cancellationHandler: { _ in
                    session.end()
                    registry.sessionEnded()
                })
        }
    } catch {
        logger.error("no listener: \(String(describing: error), privacy: .public)")
        exit(1)
    }
    registry.exitWhenIdle()
    withExtendedLifetime(listener) { dispatchMain() }
}

// MARK: by hand

func check() {
    let good = "02:4f:53:42:00:01"
    let requests: [(String, [String: String], String)] = [
        ("open", ["op": "open", "interface": "en0", "mac": good], "open"),
        ("stats", ["op": "stats"], "stats"),
        ("no operation", ["interface": "en0", "mac": good], "unknownOperation"),
        ("another operation", ["op": "shared"], "unknownOperation"),
        ("a mode key", ["op": "open", "interface": "en0", "mac": good, "mode": "shared"], "unexpectedKey"),
        ("stats with a key", ["op": "stats", "interface": "en0"], "unexpectedKey"),
        ("no interface", ["op": "open", "mac": good], "interfaceName"),
        ("empty interface", ["op": "open", "interface": "", "mac": good], "interfaceName"),
        ("16 bytes", ["op": "open", "interface": "en0123456789abcd", "mac": good], "interfaceName"),
        ("a path", ["op": "open", "interface": "../en0", "mac": good], "interfaceName"),
        ("a space", ["op": "open", "interface": "en 0", "mac": good], "interfaceName"),
        ("not ASCII", ["op": "open", "interface": "en０", "mac": good], "interfaceName"),
        ("no MAC", ["op": "open", "interface": "en0"], "macFormat"),
        ("five octets", ["op": "open", "interface": "en0", "mac": "02:4f:53:42:00"], "macFormat"),
        ("dashes", ["op": "open", "interface": "en0", "mac": "02-4f-53-42-00-01"], "macFormat"),
        ("not hex", ["op": "open", "interface": "en0", "mac": "02:4f:53:42:00:zz"], "macFormat"),
        ("signed octet", ["op": "open", "interface": "en0", "mac": "02:4f:53:42:00:+1"], "macFormat"),
        ("multicast", ["op": "open", "interface": "en0", "mac": "03:4f:53:42:00:01"], "macMulticast"),
        ("broadcast", ["op": "open", "interface": "en0", "mac": "ff:ff:ff:ff:ff:ff"], "macMulticast"),
        (
            "a vendor's MAC", ["op": "open", "interface": "en0", "mac": "00:1c:42:00:00:01"],
            "macNotLocallyAdministered"
        ),
    ]
    var failures = 0
    for (label, fields, expected) in requests {
        let got: String
        switch parseRequest(fields) {
        case .success(.open): got = "open"
        case .success(.stats): got = "stats"
        case .failure(let refusal): got = refusal.rawValue
        }
        if got != expected { failures += 1 }
        say("request \(label): \(got)\(got == expected ? "" : ", expected \(expected)")")
    }
    let other: [UInt8] = [0x02, 0x4f, 0x53, 0x42, 0x00, 0x02]
    func frame(to destination: [UInt8], from source: [UInt8], length: Int) -> [UInt8] {
        let head = destination + source + [0x08, 0x00]
        return head + [UInt8](repeating: 0, count: max(length - head.count, 0))
    }
    let outgoing: [(String, [UInt8], Outgoing)] = [
        ("from the session's MAC", frame(to: [0xff, 0xff, 0xff, 0xff, 0xff, 0xff], from: probeMAC, length: 60), .pass),
        ("1514 bytes", frame(to: other, from: probeMAC, length: 1514), .pass),
        ("from another MAC", frame(to: other, from: other, length: 60), .source),
        ("13 bytes", Array(frame(to: other, from: probeMAC, length: 60).prefix(13)), .size),
        ("1515 bytes", frame(to: other, from: probeMAC, length: 1515), .size),
    ]
    for (label, bytes, expected) in outgoing {
        let got = bytes.withUnsafeBytes { checkOutgoing($0, mac: probeMAC, maximum: 1514) }
        if got != expected { failures += 1 }
        say("to the network, \(label): \(got)\(got == expected ? "" : ", expected \(expected)")")
    }
    let incoming: [(String, [UInt8], Bool)] = [
        ("to the guest", frame(to: probeMAC, from: other, length: 60), true),
        ("broadcast", frame(to: [0xff, 0xff, 0xff, 0xff, 0xff, 0xff], from: other, length: 60), true),
        ("IPv4 multicast", frame(to: [0x01, 0x00, 0x5e, 0x00, 0x00, 0xfb], from: other, length: 60), true),
        ("to another MAC", frame(to: other, from: [0x02, 0, 0, 0, 0, 9], length: 60), false),
        ("10 bytes", Array(frame(to: probeMAC, from: other, length: 60).prefix(10)), false),
    ]
    for (label, bytes, expected) in incoming {
        let got = bytes.withUnsafeBytes { isForGuest($0, mac: probeMAC) }
        if got != expected { failures += 1 }
        say("to the guest, \(label): \(got)\(got == expected ? "" : ", expected \(expected)")")
    }
    func sum(_ bytes: [UInt8]) -> UInt32 {
        var total: UInt32 = 0
        for index in stride(from: 0, to: bytes.count, by: 2) {
            total += UInt32(bytes[index]) << 8 | UInt32(index + 1 < bytes.count ? bytes[index + 1] : 0)
        }
        while total >> 16 != 0 { total = (total & 0xffff) + (total >> 16) }
        return total
    }
    func syn(options: [UInt8]) -> [UInt8] {
        let segment: [UInt8] =
            [
                0xc3, 0x50, 0x14, 0x51, 0, 0, 0, 1, 0, 0, 0, 0, UInt8((20 + options.count) / 4) << 4, 0x02,
                0xff, 0xff, 0, 0, 0, 0,
            ] + options
        let source: [UInt8] = [192, 168, 1, 50]
        let destination: [UInt8] = [192, 168, 1, 1]
        let length = 20 + segment.count
        let ip: [UInt8] =
            [0x45, 0, UInt8(length >> 8), UInt8(length & 0xff), 0, 1, 0x40, 0, 64, 6, 0, 0] + source + destination
        var tcp = segment
        let pseudo = source + destination + [0, 6, UInt8(segment.count >> 8), UInt8(segment.count & 0xff)]
        let value = ~UInt16(sum(pseudo + tcp))
        tcp[16] = UInt8(value >> 8)
        tcp[17] = UInt8(value & 0xff)
        return [0x02, 0, 0, 0, 0, 1] + probeMAC + [0x08, 0x00] + ip + tcp
    }
    func mss(_ frame: [UInt8]) -> (value: Int, checksumHolds: Bool) {
        let tcp = Array(frame[34...])
        let pseudo = Array(frame[26..<34]) + [0, 6, UInt8(tcp.count >> 8), UInt8(tcp.count & 0xff)]
        var value = 0
        var index = 20
        while index + 3 < tcp.count {
            if tcp[index] == 1 {
                index += 1
                continue
            }
            if tcp[index] == 2 { value = Int(tcp[index + 2]) << 8 | Int(tcp[index + 3]) }
            index += max(Int(tcp[index + 1]), 2)
        }
        return (value, sum(pseudo + tcp) == 0xffff)
    }
    let clamps: [(String, [UInt8], Int, Int, Bool)] = [
        ("MSS 1460 on a 1506-byte link", syn(options: [2, 4, 0x05, 0xb4]), 1506, 1452, true),
        ("MSS 1460 on a 1514-byte link", syn(options: [2, 4, 0x05, 0xb4]), 1514, 1460, false),
        ("MSS 1200 on a 1506-byte link", syn(options: [2, 4, 0x04, 0xb0]), 1506, 1200, false),
        ("MSS after a NOP, odd offset", syn(options: [1, 2, 4, 0x05, 0xb4, 0, 0, 0]), 1506, 1460, false),
        ("MSS after a SACK permitted", syn(options: [4, 2, 2, 4, 0x05, 0xb4, 1, 1]), 1506, 1452, true),
    ]
    for (label, original, maximum, expected, changes) in clamps {
        var frame = original
        let changed = frame.withUnsafeMutableBytes { clampMSS($0, maximumPacket: maximum) }
        let (value, holds) = mss(frame)
        let right = changed == changes && value == expected && holds
        if !right { failures += 1 }
        say(
            "clamp \(label): MSS \(value), changed \(changed), checksum \(holds ? "holds" : "broken")\(right ? "" : ", expected \(expected)")"
        )
    }
    let book = Registry(limit: 2)
    let first = book.reserve(probeMAC)
    let again = book.reserve(probeMAC)
    let second = book.reserve(other)
    let third = book.reserve([0x02, 0x4f, 0x53, 0x42, 0x00, 0x03])
    book.release(probeMAC)
    let afterRelease = book.reserve(probeMAC)
    let sessions: [(String, Refusal?, Refusal?)] = [
        ("first MAC", first, nil), ("same MAC again", again, .macInUse), ("second MAC", second, nil),
        ("over the limit", third, .tooManySessions), ("first MAC after its release", afterRelease, nil),
    ]
    for (label, got, expected) in sessions {
        if got != expected { failures += 1 }
        say(
            "reserve \(label): \(got?.rawValue ?? "taken")\(got == expected ? "" : ", expected \(expected?.rawValue ?? "taken")")"
        )
    }
    say("check: \(failures) unexpected")
    exit(failures == 0 ? 0 : 1)
}

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "serve":
    serve()
case "list":
    say("bridgeable: \(bridgeableInterfaces().joined(separator: " "))")
case "try" where arguments.count >= 2 && isInterfaceName(arguments[1]):
    tryBridged(arguments[1], options: arguments.dropFirst(2))
case "check":
    check()
default:
    print(
        "usage: bridged-helper serve | list | try <interface> [--allocate] [--offloads] [--mode bridged|host|shared] [--unlisted] | check"
    )
    exit(2)
}
