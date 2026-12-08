import Foundation

// Where an input_actions call's time went, from the signposts of `osmates mcp`, osmatesd and the worker (ADR-0074
// point 16): the input's delivery to the guest's device, the first changed frame's arrival in the worker, and the
// verify's return to the caller.
struct InputLatency: CustomStringConvertible {
    var call: Double
    // From the call's begin to the end of the worker's last synthesize in it.
    var delivered: Double
    // From that end to the end of the worker's display wait, which the first changed frame ends.
    var frameArrived: Double?
    // From the display wait's end to the call's end, through osmatesd and `osmates mcp`.
    var returned: Double?

    // The worker is the process that synthesized input in the call; osmatesd's requests carry the same names.
    init?(call: SignpostStream.Interval, among intervals: [SignpostStream.Interval]) {
        let inside = SignpostStream.within(call, intervals)
        let synthesizes = inside.filter { $0.phase == "synthesize" }
        let workers = Set(synthesizes.map(\.processID))
        let wait = inside.last {
            workers.contains($0.processID) && $0.phase == "request" && $0.message == "waitForDisplay"
        }
        let delivery = synthesizes.filter { wait == nil || $0.processID == wait?.processID }
        guard let synthesize = delivery.max(by: { $0.end < $1.end }) else { return nil }
        self.call = call.milliseconds
        delivered = Self.milliseconds(from: call.begin, to: synthesize.end)
        frameArrived = wait.map { Self.milliseconds(from: synthesize.end, to: max($0.end, synthesize.end)) }
        returned = wait.map { Self.milliseconds(from: $0.end, to: call.end) }
    }

    private static func milliseconds(from begin: UInt64, to end: UInt64) -> Double {
        Double(end - begin) / 1_000_000
    }

    var description: String {
        func spoken(_ value: Double) -> String { String(format: "%.1f ms", value) }
        let frame =
            frameArrived.map { "the changed frame in the worker \(spoken($0)) later" }
            ?? "no display wait of the worker's in the call"
        let back = returned.map { ", the call's end \(spoken($0)) after that" } ?? ""
        return "call \(spoken(call)): the input delivered at \(spoken(delivered)), \(frame)\(back)"
    }
}
