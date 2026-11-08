import Foundation
import OSMatesDomain
import dnssd

// The Mac's resolver, for the worker's own lookups: server names and Host values not yet bound, DNS over TCP in
// allowlist, and every query when the network's DNS proxy does not answer (ADR-0086 decision 12).
public protocol NameResolving: Sendable {
    func resolve(_ name: AskedName, type: UInt16, answer: @escaping @Sendable (NameResolution) -> Void)
}

// No DomainName holds the root, which priming queries and the agent's readiness probe ask (RFC 8109).
public enum AskedName: Hashable, Sendable {
    case root
    case name(DomainName)

    // As DNSServiceQueryRecord takes it.
    public var text: String {
        switch self {
        case .root: "."
        case .name(let name): name.text
        }
    }
}

public enum NameResolution: Hashable, Sendable {
    // Records of the type, with the CNAMEs followed to them.
    case records([ResolvedRecord])
    // DNSServiceQueryRecord gives NoSuchRecord for NXDOMAIN and NODATA alike, so both read as NODATA, `reduced`.
    case noSuchRecord
    case failed
}

public struct ResolvedRecord: Hashable, Sendable {
    // Without its final dot, as a message's names are: the root's is empty.
    public var name: String
    public var type: UInt16
    public var ttl: UInt32
    public var data: [UInt8]

    public init(name: String, type: UInt16, ttl: UInt32, data: [UInt8]) {
        self.name = name
        self.type = type
        self.ttl = ttl
        self.data = data
    }
}

// DNSServiceQueryRecord with intermediates and the system's timeout, on a serial queue, ended at 4 seconds by the
// worker itself. It never asks for a locally served name: those need the Local Network privilege and belong to the
// network (TN3179, RFC 6762 3).
public final class SystemNameResolver: NameResolving, @unchecked Sendable {
    static let deadline = DispatchTimeInterval.nanoseconds(Int(DNSLookupBudget.resolverWait / .nanoseconds(1)))

    private let queue = DispatchQueue(label: "com.osmates.egress.resolver")

    public init() {}

    public func resolve(_ name: AskedName, type: UInt16, answer: @escaping @Sendable (NameResolution) -> Void) {
        if case .name(let name) = name, name.isLocallyServed { return answer(.noSuchRecord) }
        queue.async { [queue] in
            let query = Query(type: type, answer: answer)
            var reference: DNSServiceRef?
            let context = Unmanaged.passRetained(query).toOpaque()
            let flags = DNSServiceFlags(kDNSServiceFlagsReturnIntermediates | kDNSServiceFlagsTimeout)
            let status = DNSServiceQueryRecord(
                &reference, flags, 0, name.text, type, UInt16(kDNSServiceClass_IN), Self.callback, context)
            guard status == kDNSServiceErr_NoError, let reference else {
                Unmanaged<Query>.fromOpaque(context).release()
                return answer(.failed)
            }
            query.reference = reference
            DNSServiceSetDispatchQueue(reference, queue)
            queue.asyncAfter(deadline: .now() + Self.deadline) {
                query.finish(query.records.isEmpty ? .failed : .records(query.records))
            }
        }
    }

    private final class Query: @unchecked Sendable {
        let type: UInt16
        var reference: DNSServiceRef?
        var records: [ResolvedRecord] = []
        private var answer: (@Sendable (NameResolution) -> Void)?

        init(type: UInt16, answer: @escaping @Sendable (NameResolution) -> Void) {
            self.type = type
            self.answer = answer
        }

        // Once, on the resolver's queue: the reference goes and the context's retain with it.
        func finish(_ resolution: NameResolution) {
            guard let answer else { return }
            self.answer = nil
            if let reference {
                DNSServiceRefDeallocate(reference)
                self.reference = nil
            }
            answer(resolution)
            Unmanaged.passUnretained(self).release()
        }
    }

    private static let callback: DNSServiceQueryRecordReply = {
        _, flags, _, error, fullName, type, _, length, data, ttl, context in
        guard let context else { return }
        let query = Unmanaged<Query>.fromOpaque(context).takeUnretainedValue()
        switch Int(error) {
        case kDNSServiceErr_NoError:
            if flags & DNSServiceFlags(kDNSServiceFlagsAdd) != 0, let data, length > 0 {
                let bytes = [UInt8](UnsafeRawBufferPointer(start: data, count: Int(length)))
                let name = fullName.map { String(cString: $0) } ?? ""
                query.records.append(
                    ResolvedRecord(
                        name: name.hasSuffix(".") ? String(name.dropLast()) : name, type: type, ttl: ttl, data: bytes))
            }
            // CNAMEs come first; the answer is whole once a record of the type asked came with nothing more to come.
            if flags & DNSServiceFlags(kDNSServiceFlagsMoreComing) == 0,
                query.records.contains(where: { $0.type == query.type })
            {
                query.finish(.records(query.records))
            }
        case kDNSServiceErr_NoSuchRecord, kDNSServiceErr_NoSuchName:
            query.finish(query.records.isEmpty ? .noSuchRecord : .records(query.records))
        default:
            query.finish(query.records.isEmpty ? .failed : .records(query.records))
        }
    }
}
