import os

// A TPM's one interrupt (TCG PC Client Platform TPM Profile 6.6) on a level-triggered SPI. An event whose cause the
// guest enabled sets that cause's bit in the status register. The line stays asserted while globalIntEnable and an
// enabled cause's bit are set, so a TPM_EOI that leaves a bit set interrupts again. Each interface has its own bits.
struct TPMInterrupt: Sendable {
    struct Cause: Sendable {
        var bit: UInt32
        var name: String
    }

    static let globalEnable: UInt32 = 1 << 31
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")

    let causes: [Cause]
    let causeBits: UInt32
    // TPM_INT_ENABLE or TPM_CRB_INT_ENABLE, with the interface's own fields; the interface checks what it takes.
    var enable: UInt32
    private(set) var status: UInt32 = 0
    private(set) var isAsserted = false
    // For the log, since the device was made or reset.
    private var isOn = false
    private var assertions = 0
    private var ignoredWrite = false

    init(causes: [Cause], enable: UInt32 = 0) {
        self.causes = causes
        causeBits = causes.reduce(0) { $0 | $1.bit }
        self.enable = enable
    }

    var level: Bool {
        enable & Self.globalEnable != 0 && status & enable & causeBits != 0
    }

    // An event of `cause`, which interrupts only when the guest enabled it then.
    mutating func raise(_ cause: UInt32) {
        guard enable & Self.globalEnable != 0 else { return }
        status |= cause & enable & causeBits
    }

    // TPM_EOI: a 1 clears its bit, a 0 changes nothing.
    mutating func acknowledge(_ bits: UInt32) {
        status &= ~bits
    }

    // A saved state's, which the interface has checked.
    mutating func restore(enable: UInt32, status: UInt32) {
        self.enable = enable
        self.status = status
    }

    // Under the device's lock after each change, so that the line follows the registers in their order.
    mutating func drive(_ line: (Bool) -> Void, notice: (String) -> Void) {
        if !isOn, enable & Self.globalEnable != 0, enable & causeBits != 0 {
            isOn = true
            notice("The guest turned on the TPM's interrupt for \(names(of: enable))")
        }
        let level = self.level
        guard level != isAsserted else { return }
        isAsserted = level
        line(level)
        guard level else { return }
        assertions += 1
        if assertions == 1 {
            notice(
                "The TPM raised its interrupt for \(names(of: status & enable)), its first since the machine started "
                    + "or reset")
        }
    }

    // At a reset and a stop, once the guest has turned the interrupt on.
    mutating func report(_ notice: (String) -> Void) {
        guard isOn else { return }
        notice("The TPM raised its interrupt \(assertions) times since the guest turned it on")
        isOn = false
        assertions = 0
    }

    // The registers as at power-on; the line, still at its level, goes down at the next `drive`.
    mutating func reset(enable: UInt32 = 0, _ notice: (String) -> Void) {
        report(notice)
        self.enable = enable
        status = 0
        ignoredWrite = false
    }

    // A write of the registers that the interface does not take, logged once: a driver that writes them so never
    // turns the interrupt on.
    mutating func ignoreWrite(_ why: String, notice: (String) -> Void) {
        guard !ignoredWrite else { return }
        ignoredWrite = true
        notice("The TPM ignored the guest's write of its interrupt's registers \(why)")
    }

    private func names(of bits: UInt32) -> String {
        let names = causes.filter { bits & $0.bit != 0 }.map(\.name)
        guard let last = names.last, names.count > 1 else { return names.first ?? "nothing" }
        return names.dropLast().joined(separator: ", ") + " and " + last
    }

    static func log(_ text: String) {
        logger.notice("\(text, privacy: .public)")
    }
}
