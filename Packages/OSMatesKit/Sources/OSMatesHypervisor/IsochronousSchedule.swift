import Foundation

// When the xHCI moves an isochronous TD (xHCI 1.2, 4.11.2.5, 4.14.2.1, 6.4.1.3), in microframes of the guest's counter
// counted from Run/Stop, which never wrap here; MFINDEX shows their low 14 bits (ADR-0099).
enum IsochronousSchedule {
    // HCSPARAMS2's IST: two frames, so a TD rung now may go from the third frame on.
    static let threshold = 16
    // The latest frame a Frame ID may name, after the current one.
    static let horizon = 895
    // TDs one endpoint holds judged at once, and a TD's TRBs, Link TRBs aside.
    static let judgedLimit = 896
    static let trbsPerTD = 8
    // TRBs one wake of the scheduler moves at most, and fetches at most to judge, Link TRBs among those.
    static let trbsPerWake = 1024
    // MFINDEX counts 14 bits.
    static let wrap: Int64 = 1 << 14

    enum Placement: Codable, Equatable, Sendable {
        // The microframe its data moves in.
        case at(Int64)
        // Its time is outside the window, or another TD took its interval: it gets Missed Service.
        case missed
        // It breaks a bound: TRB Error, and its endpoint goes to Error.
        case invalid
    }

    // `last` is nil at a stream's start and after an empty ring; `rung` is the microframe the TD was found in.
    static func place(isSIA: Bool, frameID: Int, last: Int64?, rung: Int64, interval: Int) -> Placement {
        let interval = Int64(interval)
        if isSIA {
            if let last { return .at(last + interval) }
            return .at(roundUp(rung + Int64(threshold), to: interval))
        }
        let current = rung / 8
        let earliest = current + Int64(threshold / 8) + 1
        let latest = current + Int64(horizon)
        // The first frame from the earliest one whose low 11 bits are the Frame ID.
        let frame = earliest + (Int64(frameID & 0x7FF) - earliest % 2048 + 2048) % 2048
        guard frame <= latest else { return .missed }
        let target = frame * 8
        if let last, target <= last { return .missed }
        return .at(target)
    }

    // The service interval, in microframes: the context's, never shorter than the descriptor's.
    static func interval(context: Int, descriptor: Int) -> Int {
        max(context, descriptor, 1)
    }

    // A TD's bytes at most: its Max ESIT Payload and the device's packet, whichever is smaller.
    static func byteLimit(maxPayload: Int, packetSize: Int) -> Int {
        min(maxPayload, packetSize)
    }

    // The microframe of the next MFINDEX wrap after `now`, and of the last one at or before it.
    static func nextWrap(after now: Int64) -> Int64 {
        (now / wrap + 1) * wrap
    }

    static func lastWrap(atOrBefore now: Int64) -> Int64 {
        now / wrap * wrap
    }

    private static func roundUp(_ value: Int64, to interval: Int64) -> Int64 {
        (value + interval - 1) / interval * interval
    }
}
