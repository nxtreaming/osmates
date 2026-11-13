import Foundation
import OSMatesDomain

// What an export takes from the trail: a range by time, or the records after the last export's, and its filters.
public struct AuditExportRequest: Hashable, Sendable {
    public var since: Date?
    // The export's own start when nil, so records written while it runs wait for the next one.
    public var until: Date?
    public var machine: String?
    public var client: String?
    // The end of the export before, which the schedule goes on from.
    public var after: AuditChainPoint?

    public init(
        since: Date? = nil, until: Date? = nil, machine: String? = nil, client: String? = nil,
        after: AuditChainPoint? = nil
    ) {
        self.since = since
        self.until = until
        self.machine = machine
        self.client = client
        self.after = after
    }
}

// An export written: where, how many of the trail's lines it holds, and what the chain check found.
public struct AuditExportResult: Codable, Hashable, Sendable {
    public var file: String
    public var records: Int
    public var chain: AuditChainSummary

    public init(file: String, records: Int, chain: AuditChainSummary) {
        self.file = file
        self.records = records
        self.chain = chain
    }
}

// Writes a range of the trail as an export, checking the range's chain as it reads it (ADR-0196). It reads through
// `auditRecords`, as `audit show` does, so the command line and osmatesd's schedule share it; neither decodes and
// encodes a line again.
public struct AuditExporter: Sendable {
    private let audit: any AuditService
    private let version: String
    private let now: @Sendable () -> Date

    public init(audit: any AuditService, version: String, now: @escaping @Sendable () -> Date = { .now }) {
        self.audit = audit
        self.version = version
        self.now = now
    }

    // A failure leaves nothing of the export but what a writer to standard output already wrote.
    public func export(_ request: AuditExportRequest, to writer: any AuditExportWriter) async throws
        -> AuditExportResult
    {
        do {
            let result = try await write(request, to: writer)
            try writer.finish()
            return result
        } catch {
            writer.discard()
            throw error
        }
    }

    private func write(_ request: AuditExportRequest, to writer: any AuditExportWriter) async throws
        -> AuditExportResult
    {
        let started = now()
        let until = request.until ?? started
        let machines = request.machine == nil ? [] : try await audit.auditMachines()
        var filter = AuditExportFilter(
            machine: request.machine, client: request.client,
            machines: Dictionary(machines.map { ($0.id, $0.names) }, uniquingKeysWith: +))
        let header = AuditExportHeader(
            exported: started, since: request.since, until: until, after: request.after?.seq,
            machine: request.machine, client: request.client, version: version)
        try writer.write(try AuditExport.line(header))
        var check = AuditChainCheck(after: request.after)
        var records = 0
        // The first line of the range by its time or seq; from it on every line, records or not, up to `until`.
        var query = AuditQuery(since: request.since, until: until, limit: 1)
        if let after = request.after {
            query.seqs = (after.seq + 1)...UInt64.max
        }
        while true {
            try Task.checkCancellation()
            let page = try await audit.auditRecords(query)
            var batch = Data()
            for entry in page.entries {
                let line = Data(entry.text.utf8)
                let record = check.take(line, file: entry.file, line: entry.line)
                // A line that is no record belongs to no machine or client.
                guard record.map({ filter.takes($0) }) ?? filter.isEmpty else { continue }
                batch.append(line)
                batch.append(0x0A)
                records += 1
            }
            if !batch.isEmpty {
                try writer.write(batch)
            }
            guard let next = page.next else { break }
            query = AuditQuery(until: until, after: next)
        }
        let (chain, _) = check.finish()
        try writer.write(try AuditExport.line(AuditExportEnd(records: records, chain: chain)))
        return AuditExportResult(file: writer.path, records: records, chain: chain)
    }
}
