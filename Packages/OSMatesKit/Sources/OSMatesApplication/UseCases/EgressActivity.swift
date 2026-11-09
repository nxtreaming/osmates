import Foundation
import OSMatesDomain

// What a run's filter decided, as the worker keeps it: the last 1,000 records for Network Activity, the refusals as
// coalesced events, and which records reach the log (ADR-0086 decision 16).
public struct EgressActivity: Sendable {
    public static let kept = 1_000
    static let perDestination: TimeInterval = 30
    static let perMinute = 20
    // Destinations the guest picks, so held-back refusals past this many fold into one block of their own.
    static let unsentLimit = 1_000
    static let otherDestinations = "other destinations"

    public private(set) var recent: [EgressRecord] = []
    public private(set) var lastRefusal: EgressBlock?
    private var seq: UInt64 = 0
    private var lastEvent: [String: Date] = [:]
    private var unsent: [String: EgressBlock] = [:]
    private var overflow: EgressBlock?
    private var eventTimes: [Date] = []

    public init() {}

    // The records numbered in order, kept, and split: the refusals that become events now, and what the log takes.
    // Loopback refusals and the credential proxy's records are logged in every mode (ADR-0153 point 12, ADR-0160).
    public mutating func take(_ records: [EgressRecord], at now: Date, logsTraffic: Bool)
        -> (events: [EgressBlock], logged: [EgressRecord])
    {
        var events: [EgressBlock] = []
        var logged: [EgressRecord] = []
        lastEvent = lastEvent.filter { now.timeIntervalSince($0.value) < Self.perDestination }
        for var record in records {
            seq += 1
            record.seq = seq
            recent.append(record)
            if record.type == .policy || record.type == .credential || logsTraffic
                || (record.decision == .refused && record.reason == .loopback)
            {
                logged.append(record)
            }
            guard record.decision == .refused, let reason = record.reason else { continue }
            let block = EgressBlock(
                destination: record.name ?? record.address ?? "", port: record.port,
                transport: record.transport.flatMap(EgressTransport.init(rawValue:)), reason: reason,
                count: record.count ?? 1)
            lastRefusal = block
            if let event = coalesce(block, at: now) {
                events.append(event)
            }
        }
        if recent.count > Self.kept {
            recent.removeFirst(recent.count - Self.kept)
        }
        eventTimes.removeAll { now.timeIntervalSince($0) >= 60 }
        if let folded = overflow, eventTimes.count < Self.perMinute {
            overflow = nil
            eventTimes.append(now)
            events.append(folded)
        }
        return (events, logged)
    }

    // The first refusal of a destination goes at once; after it at most one a destination every 30 seconds, and 20 a
    // minute in all. A refusal held back counts in the next event of its destination.
    mutating func coalesce(_ block: EgressBlock, at now: Date) -> EgressBlock? {
        let key = "\(block.transport?.rawValue ?? "") \(block.destination) \(block.port.map(String.init) ?? "")"
        var pending =
            unsent[key].map { held -> EgressBlock in
                var merged = held
                merged.count += block.count
                merged.reason = block.reason
                return merged
            } ?? block
        eventTimes.removeAll { now.timeIntervalSince($0) >= 60 }
        if let last = lastEvent[key], now.timeIntervalSince(last) < Self.perDestination {
            holdBack(pending, key: key)
            return nil
        }
        guard eventTimes.count < Self.perMinute else {
            holdBack(pending, key: key)
            return nil
        }
        unsent[key] = nil
        lastEvent[key] = now
        eventTimes.append(now)
        pending.count = max(pending.count, 1)
        return pending
    }

    private mutating func holdBack(_ block: EgressBlock, key: String) {
        guard unsent[key] == nil, unsent.count >= Self.unsentLimit else {
            unsent[key] = block
            return
        }
        var folded = overflow ?? EgressBlock(destination: Self.otherDestinations, reason: block.reason, count: 0)
        folded.count += block.count
        folded.reason = block.reason
        overflow = folded
    }

    public mutating func reset() {
        recent = []
        lastRefusal = nil
    }
}
