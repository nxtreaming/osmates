// What a running machine on the Hypervisor.framework engine did over its last few seconds (ADR-0076).
public struct MachineActivity: Codable, Hashable, Sendable {
    // How long the figures cover.
    public var elapsed: Milliseconds
    public var guestCPUs: Int
    // The share of its vCPUs' time the guest did not spend waiting, from 0 to 1; nil where this Mac's macOS does not
    // count the time at WFI, before macOS 27 (ADR-0221).
    public var guestBusy: Double?
    // The machine's process's CPU time per second on the Mac, where 1 is one core, as Activity Monitor counts it.
    public var macCPU: Double
    // What the machine's process draws on the Mac; nil when the Mac does not tell.
    public var watts: Double?

    public init(elapsed: Milliseconds, guestCPUs: Int, guestBusy: Double?, macCPU: Double, watts: Double?) {
        self.elapsed = elapsed
        self.guestCPUs = guestCPUs
        self.guestBusy = guestBusy
        self.macCPU = macCPU
        self.watts = watts
    }
}
