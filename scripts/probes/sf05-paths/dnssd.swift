// Network path probe: what DNSServiceQueryRecord gives for negative answers, CNAMEs and cached records, and when
// its Timeout flag ends a query. Evidence, not product code.
//
//   dnssd <label> <name> <type number> <flags: ri|t|ri,t|none> [interface: any|local] [max seconds]
import Darwin
import Foundation
import dnssd


setvbuf(stdout, nil, _IOLBF, 0)

final class Collector {
    let start: Date
    let lock = NSLock()
    var last: Date
    init() {
        start = Date()
        last = start
    }
    var finished = false
    func log(_ s: String) {
        lock.lock()
        last = Date()
        print(String(format: "  +%7.1f ms ", Date().timeIntervalSince(start) * 1000) + s)
        lock.unlock()
    }
}

let flagNames: [(UInt32, String)] = [
    (0x1, "MoreComing"), (0x2, "Add"), (0x1000, "ReturnIntermediates"), (0x10000, "Timeout"),
    (0x200000, "Validate"), (0x40000000, "AnsweredFromCache"), (0x80000000, "ExpiredAnswer"),
]
func describe(_ flags: DNSServiceFlags) -> String {
    let known = flagNames.filter { flags & $0.0 != 0 }.map(\.1)
    let rest = flags & ~flagNames.reduce(0) { $0 | $1.0 }
    return String(format: "0x%x", flags) + "[" + known.joined(separator: ",") + (rest != 0 ? String(format: ",other 0x%x", rest) : "") + "]"
}
func errorName(_ e: DNSServiceErrorType) -> String {
    switch Int(e) {
    case kDNSServiceErr_NoError: "NoError"
    case kDNSServiceErr_NoSuchName: "NoSuchName"
    case kDNSServiceErr_NoSuchRecord: "NoSuchRecord"
    case kDNSServiceErr_Timeout: "Timeout"
    case kDNSServiceErr_ServiceNotRunning: "ServiceNotRunning"
    case kDNSServiceErr_DefunctConnection: "DefunctConnection"
    case kDNSServiceErr_PolicyDenied: "PolicyDenied"
    case kDNSServiceErr_NoAuth: "NoAuth"
    default: "\(e)"
    }
}
func rdataText(_ type: UInt16, _ rdata: UnsafeRawPointer?, _ length: UInt16) -> String {
    guard let rdata, length > 0 else { return "-" }
    let b = UnsafeRawBufferPointer(start: rdata, count: Int(length))
    switch type {
    case 1 where length == 4: return b.map { String($0) }.joined(separator: ".")
    case 28 where length == 16:
        var a = in6_addr()
        withUnsafeMutableBytes(of: &a) { $0.copyBytes(from: b) }
        var out = [CChar](repeating: 0, count: 64)
        inet_ntop(AF_INET6, &a, &out, 64)
        return String(cString: out)
    case 5, 2, 12:
        var labels: [String] = []
        var i = 0
        while i < b.count, b[i] != 0, b[i] & 0xc0 == 0 {
            let n = Int(b[i])
            guard i + 1 + n <= b.count else { break }
            labels.append(String(decoding: b[(i + 1)...(i + n)], as: UTF8.self))
            i += 1 + n
        }
        return labels.joined(separator: ".") + "."
    default: return "\(length) bytes"
    }
}

let arguments = CommandLine.arguments
guard arguments.count >= 5 else {
    print("usage: dnssd <label> <name> <type> <ri|t|ri,t|none> [any|local] [max seconds]")
    exit(2)
}
let label = arguments[1], name = arguments[2], type = UInt16(arguments[3])!
var flags: DNSServiceFlags = 0
if arguments[4].contains("ri") { flags |= DNSServiceFlags(kDNSServiceFlagsReturnIntermediates) }
if arguments[4].split(separator: ",").contains("t") { flags |= DNSServiceFlags(kDNSServiceFlagsTimeout) }
let interface: UInt32 = arguments.count > 5 && arguments[5] == "local" ? UInt32(bitPattern: -1) : 0
let maxSeconds = arguments.count > 6 ? Double(arguments[6])! : 20
print("== \(label): \(name) type \(type) flags \(describe(flags)) interface \(interface == 0 ? "any" : "local-only")")

let collector = Collector()
let reply: DNSServiceQueryRecordReply = { _, flags, interface, error, fullname, rrtype, _, rdlen, rdata, ttl, context in
    let c = Unmanaged<Collector>.fromOpaque(context!).takeUnretainedValue()
    let n = fullname.map { String(cString: $0) } ?? "-"
    c.log("flags=\(describe(flags)) if=\(interface) error=\(errorName(error)) name=\(n) type=\(rrtype) rdlen=\(rdlen) rdata=\(rdataText(rrtype, rdata, rdlen)) ttl=\(ttl)")
    if error != kDNSServiceErr_NoError && error != kDNSServiceErr_NoSuchRecord && error != kDNSServiceErr_NoSuchName {
        c.lock.lock()
        c.finished = true
        c.lock.unlock()
    }
}
var ref: DNSServiceRef?
let queue = DispatchQueue(label: "s9.dnssd")
let status = DNSServiceQueryRecord(
    &ref, flags, interface, name, type, UInt16(kDNSServiceClass_IN), reply, Unmanaged.passUnretained(collector).toOpaque())
guard status == kDNSServiceErr_NoError, let ref else {
    print("  DNSServiceQueryRecord returned \(errorName(status))")
    exit(1)
}
DNSServiceSetDispatchQueue(ref, queue)
// Ends at an error, after 3 s without a callback once one came, or at the limit.
while true {
    usleep(50_000)
    collector.lock.lock()
    let done = collector.finished
    let quiet = Date().timeIntervalSince(collector.last)
    let elapsed = Date().timeIntervalSince(collector.start)
    let any = collector.last > collector.start
    collector.lock.unlock()
    if done { break }
    if any && quiet > 3 && !arguments[4].split(separator: ",").contains("t") { break }
    if elapsed > maxSeconds {
        print(String(format: "  +%7.1f ms limit reached with no end", elapsed * 1000))
        break
    }
}
queue.sync { DNSServiceRefDeallocate(ref) }
