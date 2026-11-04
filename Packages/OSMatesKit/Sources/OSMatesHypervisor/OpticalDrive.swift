import Darwin
import Foundation

// What a SCSI command leaves its transport to do before the status.
enum SCSIOutcome: Codable, Equatable, Sendable {
    case good
    // GOOD after the unit sends this.
    case data(Data)
    // GOOD after the unit sends these bytes of its medium, which the transport reads as it goes.
    case medium(offset: UInt64, count: Int)
    // The unit takes this many bytes of parameters, and `OpticalDrive.receive` gives the status.
    case parameters(Int)
    case checkCondition

    // The bytes the unit sends.
    var count: Int {
        switch self {
        case .data(let data): data.count
        case .medium(_, let count): count
        case .good, .parameters, .checkCondition: 0
        }
    }
}

// A slot-loading DVD-ROM drive whose disc, an image of 2048-byte sectors, comes and goes while the machine runs: the
// DVD-ROM profile of MMC-6, whose section numbers these are, over SPC-3 (ADR-0023, ADR-0152). Its owner serializes the
// calls.
final class OpticalDrive {
    static let blockSize = 2048
    // What GET PERFORMANCE names as the drive's speed, 16 times a DVD's 1385 kB/s; nothing holds reads to it.
    static let performance: UInt32 = 16 * 1385
    private(set) var disc: OpticalDisc?
    private let serial: String
    private let now: () -> ContinuousClock.Instant
    private var state: State
    // The disc the guest's START STOP UNIT took out, which the owner tells of outside its lock.
    private var ejectedByGuest: OpticalDisc?

    struct Sense: Codable, Equatable, Sendable {
        var key: UInt8
        var code: UInt8
        var qualifier: UInt8 = 0

        static let unrecoveredReadError = Sense(key: 0x3, code: 0x11)
        static let parameterListLengthError = Sense(key: 0x5, code: 0x1A)
        static let invalidCommand = Sense(key: 0x5, code: 0x20)
        static let outOfRange = Sense(key: 0x5, code: 0x21)
        static let invalidField = Sense(key: 0x5, code: 0x24)
        static let invalidParameter = Sense(key: 0x5, code: 0x26)
        static let savingNotSupported = Sense(key: 0x5, code: 0x39)
        static let removalPrevented = Sense(key: 0x5, code: 0x53, qualifier: 0x02)
        static let mediumMayHaveChanged = Sense(key: 0x6, code: 0x28)
        static let reset = Sense(key: 0x6, code: 0x29)
        static let noMedium = Sense(key: 0x2, code: 0x3A, qualifier: 0x01)
    }

    // The media events of GET EVENT STATUS NOTIFICATION (6.6.2.4).
    enum MediaEvent: UInt8 {
        case ejectRequest = 1
        case newMedia = 2
        case mediaRemoval = 3
    }

    // What the person's eject did.
    enum Ejection: Equatable {
        case ejected
        // The guest prevents removal: it got an Eject Request, as from a drive's button.
        case askedGuest
        case empty
    }

    // The power states of 4.1.10, by their codes in a Power Management event.
    enum Power: UInt8, Codable, Sendable {
        case active = 1
        case idle, standby
    }

    // The event classes of GET EVENT STATUS NOTIFICATION that the drive's features need.
    private enum EventClass: UInt8, CaseIterable {
        case operationalChange = 1
        case power = 2
        case media = 4
        case deviceBusy = 6
    }

    private struct ModePage {
        var code: UInt8
        // The bytes after the page's code and length.
        var values: [UInt8]
        // Ones where MODE SELECT may change a bit.
        var changeable: [UInt8]
    }

    private struct State {
        // What the last command failed with, for REQUEST SENSE.
        var sense: Sense?
        // The unit attention conditions a reset leaves, in the order 4.1.10 has them reported: the medium's only with
        // a disc in.
        var attentions: [Sense]
        var removalPrevented = false
        var persistentPrevent = false
        // A reset leaves the drive in Standby, with that and a disc in to report (6.6.2.4, 4.1.7).
        var power = Power.standby
        var events: [EventClass: UInt8]
        var idleSince: ContinuousClock.Instant
        var standbySince: ContinuousClock.Instant
        var pages = OpticalDrive.defaultPages
        // The MODE SELECT whose parameter list is yet to come.
        var selecting: [UInt8]?

        init(hasDisc: Bool, at time: ContinuousClock.Instant) {
            attentions = hasDisc ? [.reset, .mediumMayHaveChanged] : [.reset]
            events = hasDisc ? [.power: 1, .media: MediaEvent.newMedia.rawValue] : [.power: 1]
            idleSince = time
            standbySince = time
        }
    }

    init(disc: OpticalDisc?, serial: String, now: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.disc = disc
        self.serial = serial
        self.now = now
        state = State(hasDisc: disc != nil, at: now())
    }

    // A power-on or hard reset (4.1.5): mode pages, locks and the power state return to their defaults; the disc stays.
    func reset() {
        state = State(hasDisc: disc != nil, at: now())
    }

    // MARK: - The disc (ADR-0152)

    // A disc in, or another in place of the one in: New Media, and a unit attention unless one waits already.
    func insert(_ disc: OpticalDisc) {
        self.disc = disc
        state.events[.media] = MediaEvent.newMedia.rawValue
        if !state.attentions.contains(.mediumMayHaveChanged) {
            state.attentions.append(.mediumMayHaveChanged)
        }
    }

    // The person's eject: a disc the guest prevents the removal of stays, and the guest gets an Eject Request; `force`
    // takes it out and leaves the guest's lock as the guest set it.
    func eject(force: Bool) -> Ejection {
        guard disc != nil else { return .empty }
        if isRemovalPrevented, !force {
            state.events[.media] = MediaEvent.ejectRequest.rawValue
            return .askedGuest
        }
        remove()
        return .ejected
    }

    var isRemovalPrevented: Bool {
        state.removalPrevented || state.persistentPrevent
    }

    // Once a command's outcome is in: the disc the guest's START STOP UNIT took out, if it did.
    func takeGuestEjection() -> OpticalDisc? {
        defer { ejectedByGuest = nil }
        return ejectedByGuest
    }

    private func remove() {
        disc = nil
        state.events[.media] = MediaEvent.mediaRemoval.rawValue
    }

    // MARK: - Saved state (ADR-0064)

    // The timers as the time they had run, which goes on from there; the disc as its sectors, nil for none.
    struct SavedState: Codable, Equatable, Sendable {
        var disc: UInt64?
        var sense: Sense?
        var attentions: [Sense]
        var removalPrevented: Bool
        var persistentPrevent: Bool
        var power: Power
        var events: [UInt8: UInt8]
        var idleFor: Duration
        var standbyFor: Duration
        var pages: [[UInt8]]
        var selecting: [UInt8]?
    }

    var saved: SavedState {
        let time = now()
        return SavedState(
            disc: disc?.blocks, sense: state.sense, attentions: state.attentions,
            removalPrevented: state.removalPrevented,
            persistentPrevent: state.persistentPrevent, power: state.power,
            events: Dictionary(uniqueKeysWithValues: state.events.map { ($0.key.rawValue, $0.value) }),
            idleFor: time - state.idleSince, standbyFor: time - state.standbySince,
            pages: state.pages.map(\.values), selecting: state.selecting)
    }

    // Mode pages that differ from the defaults only where MODE SELECT changes bits. The disc the drive has now is never
    // a reason to refuse: one of the saved size is the saved disc, one gone is a removal, and another a change.
    func restore(_ saved: SavedState) throws {
        let name = "a DVD-ROM drive"
        guard saved.pages.count == Self.defaultPages.count, saved.attentions.count <= 8,
            saved.selecting.map({ $0.count <= 16 }) ?? true, saved.idleFor >= .zero, saved.standbyFor >= .zero,
            saved.events.keys.allSatisfy({ EventClass(rawValue: $0) != nil })
        else { throw DeviceState.invalid(name, "has a state it cannot be in") }
        var pages = Self.defaultPages
        for (index, values) in saved.pages.enumerated() {
            let page = pages[index]
            guard values.count == page.values.count,
                zip(values, zip(page.values, page.changeable)).allSatisfy({ ($0 ^ $1.0) & ~$1.1 == 0 })
            else { throw DeviceState.invalid(name, "has mode page \(page.code) changed where it cannot be") }
            pages[index].values = values
        }
        let time = now()
        var restored = State(hasDisc: false, at: time)
        restored.idleSince = time - saved.idleFor
        restored.standbySince = time - saved.standbyFor
        restored.sense = saved.sense
        restored.attentions = saved.attentions
        restored.removalPrevented = saved.removalPrevented
        restored.persistentPrevent = saved.persistentPrevent
        restored.power = saved.power
        restored.events = Dictionary(
            uniqueKeysWithValues: saved.events.compactMap { key, value in EventClass(rawValue: key).map { ($0, value) }
            })
        restored.pages = pages
        restored.selecting = saved.selecting
        state = restored
        if saved.disc != disc?.blocks {
            if let disc {
                insert(disc)
            } else {
                remove()
            }
        }
    }

    var power: Power {
        elapse()
        return state.power
    }

    // MARK: - Commands

    // `command` is the command descriptor block; the drive reads the fields a shorter one lacks as zero.
    func execute(_ command: [UInt8]) -> SCSIOutcome {
        let cdb = command + [UInt8](repeating: 0, count: max(0, 16 - command.count))
        let operation = cdb[0]
        state.selecting = nil
        // These answer during a unit attention condition and leave it pending (4.1.6.1; SPC-3 for REPORT LUNS).
        let answersAlways: Set<UInt8> = [0x03, 0x12, 0x46, 0x4A, 0xA0]
        if !state.attentions.isEmpty, !answersAlways.contains(operation) {
            return fail(state.attentions.removeFirst())
        }
        if operation != 0x03 {
            state.sense = nil
        }
        elapse()
        // The commands that read the disc, TEST UNIT READY among them, without one (6.36).
        let needsDisc: Set<UInt8> = [0x00, 0x25, 0x28, 0x43, 0x51, 0xA8, 0xAC, 0xAD, 0xB6]
        if needsDisc.contains(operation), disc == nil {
            return fail(.noMedium)
        }
        switch operation {
        case 0x00:
            touch()
            return .good
        case 0x03: return requestSense(cdb)
        case 0x12: return inquiry(cdb)
        case 0x15: return modeSelect(length: Int(cdb[4]), cdb)
        case 0x1A: return modeSense(cdb, header: 4, limit: Int(cdb[4]))
        case 0x1B: return startStop(cdb)
        case 0x1E: return preventAllow(cdb)
        case 0x25: return readCapacity()
        case 0x28: return read(first: Self.be32(cdb, 2), count: UInt32(Self.be16(cdb, 7)))
        case 0x43: return readTOC(cdb)
        case 0x46: return getConfiguration(cdb)
        case 0x4A: return getEventStatus(cdb)
        case 0x51: return readDiscInformation(cdb)
        case 0x55: return modeSelect(length: Self.be16(cdb, 7), cdb)
        case 0x5A: return modeSense(cdb, header: 8, limit: Self.be16(cdb, 7))
        case 0xA0: return reportLUNs(cdb)
        case 0xA8:
            // A Stream playback read may not also force access to the medium (6.15).
            guard cdb[10] & 0x80 == 0 || cdb[1] & 0x08 == 0 else { return fail(.invalidField) }
            return read(first: Self.be32(cdb, 2), count: Self.be32(cdb, 6))
        case 0xAC: return getPerformance(cdb)
        case 0xAD: return readDiscStructure(cdb)
        case 0xB6: return setStreaming(cdb)
        case 0xBD: return send([UInt8](repeating: 0, count: 8), limit: Self.be16(cdb, 8))
        default: return fail(.invalidCommand)
        }
    }

    // The parameter list of the command that asked for one; whether its status is GOOD.
    func receive(_ parameters: Data) -> Bool {
        guard let cdb = state.selecting else { return false }
        state.selecting = nil
        let outcome = cdb[0] == 0xB6 ? stream([UInt8](parameters)) : select([UInt8](parameters), cdb)
        return outcome == .good
    }

    // The transport gave up on the command whose parameter list it owed.
    func abandon() {
        state.selecting = nil
    }

    // A READ's data phase that did not end with its bytes: the disc could not give them, or left or changed meanwhile.
    // The host's REQUEST SENSE reads why.
    func readFailed(_ sense: Sense = .unrecoveredReadError) {
        state.sense = sense
    }

    private func fail(_ sense: Sense) -> SCSIOutcome {
        state.sense = sense
        return .checkCondition
    }

    // What a command sends, cut to the allocation length of its CDB.
    private func send(_ bytes: [UInt8], limit: Int) -> SCSIOutcome {
        let count = min(bytes.count, limit)
        return count == 0 ? .good : .data(Data(bytes[..<count]))
    }

    // Fixed format sense data, whatever the DESC bit asks for (6.30).
    private func requestSense(_ cdb: [UInt8]) -> SCSIOutcome {
        var sense = Sense(key: 0, code: 0)
        if let failure = state.sense {
            sense = failure
        } else if !state.attentions.isEmpty {
            sense = state.attentions.removeFirst()
        }
        state.sense = nil
        return send(
            [0x70, 0, sense.key, 0, 0, 0, 0, 10, 0, 0, 0, 0, sense.code, sense.qualifier, 0, 0, 0, 0],
            limit: Int(cdb[4]))
    }

    // Standard INQUIRY data as 6.8 has it for a USB drive, and the vital product data pages of SPC-3.
    private func inquiry(_ cdb: [UInt8]) -> SCSIOutcome {
        let limit = Self.be16(cdb, 3)
        let vendor = Self.ascii(DeviceIdentifiers.t10Vendor, count: 8)
        let product = Self.ascii("DVD-ROM Drive", count: 16)
        guard cdb[1] & 1 != 0 else {
            guard cdb[2] == 0 else { return fail(.invalidField) }
            // A removable CD/DVD device of SPC-3, whose version descriptors name MMC-6 and SPC-3.
            let descriptors: [UInt8] = [0x04, 0xE0, 0x03, 0x00] + [UInt8](repeating: 0, count: 12)
            return send(
                [0x05, 0x80, 0x05, 0x02, 69, 0, 0, 0] + vendor + product + Self.ascii("1.0", count: 4)
                    + [UInt8](repeating: 0, count: 22) + descriptors, limit: limit)
        }
        let page: [UInt8]
        switch cdb[2] {
        case 0x00: page = [0x00, 0x80, 0x83]
        case 0x80: page = Array(serial.utf8)
        // The T10 vendor identification, the product and the serial number in ASCII, as the designator of the
        // logical unit and as that of the SCSI target device, which 6.8 asks for.
        case 0x83:
            let identifier = vendor + product + Array(serial.utf8)
            page = [0x01, 0x21].flatMap { [0x02, $0, 0, UInt8(identifier.count)] + identifier }
        default: return fail(.invalidField)
        }
        return send([0x05, cdb[2]] + Self.be16(page.count) + page, limit: limit)
    }

    private func reportLUNs(_ cdb: [UInt8]) -> SCSIOutcome {
        // Logical unit 0 is the only one; it is not a well known one, which is what select report 1 asks for.
        let units: [UInt8]
        switch cdb[2] {
        case 0, 2: units = [UInt8](repeating: 0, count: 8)
        case 1: units = []
        default: return fail(.invalidField)
        }
        return send(Self.be32(UInt32(units.count)) + [0, 0, 0, 0] + units, limit: Int(Self.be32(cdb, 6)))
    }

    // MARK: - Medium

    // With a disc in: `execute` refuses the others.
    private var blocks: UInt64 {
        disc?.blocks ?? 0
    }

    private func readCapacity() -> SCSIOutcome {
        touch()
        return .data(Data(Self.be32(UInt32(blocks - 1)) + Self.be32(UInt32(Self.blockSize))))
    }

    private func read(first: UInt32, count: UInt32) -> SCSIOutcome {
        touch()
        guard UInt64(first) + UInt64(count) <= blocks else { return fail(.outOfRange) }
        guard count > 0 else { return .good }
        return .medium(offset: UInt64(first) * UInt64(Self.blockSize), count: Int(count) * Self.blockSize)
    }

    // MARK: - Configuration and events

    // The features of the DVD-ROM profile (5.4.7): code, version, data. Those of the disc are current only while one is
    // in, and not persistent (5.2.2).
    private static let features: [(code: Int, version: UInt8, data: [UInt8])] = [
        // Profile List: DVD-ROM, current while a disc is in.
        (0x0000, 0, [0x00, 0x10, 0x01, 0x00]),
        // Core: a USB device that validates INQUIRY as SPC-3 has it and reports Device Busy events.
        (0x0001, 2, [0, 0, 0, 8, 0x03, 0, 0, 0]),
        // Morphing: operational change events, polled only.
        (0x0002, 1, [0x02, 0, 0, 0]),
        // Removable Medium: a slot that locks and ejects on command, and does not load.
        (0x0003, 2, [0x09, 0, 0, 0]),
        // Random Readable: 2048-byte blocks in units of 16, with the Read/Write Error Recovery page.
        (0x0010, 0, be32(UInt32(blockSize)) + [0x00, 0x10, 0x01, 0x00]),
        // DVD Read.
        (0x001F, 2, [0, 0, 0, 0]),
        // Power Management.
        (0x0100, 0, []),
        // Timeout, without the Group 3 one.
        (0x0105, 1, [0, 0, 0, 0]),
        // Real-Time Streaming, for reading only.
        (0x0107, 5, [0, 0, 0, 0]),
    ]

    // RT 1 asks for the current features only.
    private func getConfiguration(_ cdb: [UInt8]) -> SCSIOutcome {
        let start = Self.be16(cdb, 2)
        let hasDisc = disc != nil
        let chosen: [(code: Int, version: UInt8, data: [UInt8])]
        switch cdb[1] & 0b11 {
        case 0: chosen = Self.features.filter { $0.code >= start }
        case 1: chosen = Self.features.filter { $0.code >= start && (hasDisc || !Self.discFeatures.contains($0.code)) }
        case 2: chosen = Self.features.filter { $0.code == start }
        default: return fail(.invalidField)
        }
        let descriptors = chosen.flatMap { feature in
            var data = feature.data
            if feature.code == 0x0000, !hasDisc {
                data[2] = 0
            }
            let flags: UInt8 = Self.discFeatures.contains(feature.code) ? (hasDisc ? 0b01 : 0) : 0b11
            return Self.be16(feature.code) + [feature.version << 2 | flags, UInt8(data.count)] + data
        }
        let header = Self.be32(UInt32(4 + descriptors.count)) + [0, 0] + (hasDisc ? [0x00, 0x10] : [0, 0])
        return send(header + descriptors, limit: Self.be16(cdb, 7))
    }

    // Random Readable, DVD Read and Real-Time Streaming, which need the disc.
    private static let discFeatures: Set<Int> = [0x0010, 0x001F, 0x0107]

    // Polled only (6.6): the event of the most urgent class asked for that has one, or that class's No Change.
    private func getEventStatus(_ cdb: [UInt8]) -> SCSIOutcome {
        guard cdb[1] & 1 != 0 else { return fail(.invalidField) }
        let limit = Self.be16(cdb, 7)
        let supported = EventClass.allCases.reduce(UInt8(0)) { $0 | 1 << $1.rawValue }
        let asked = EventClass.allCases.filter { cdb[4] & 1 << $0.rawValue != 0 }
        guard let first = asked.first else { return send([0, 0, 0x80, supported], limit: limit) }
        let reported = asked.first { state.events[$0] != nil } ?? first
        let event = state.events[reported] ?? 0
        // An allocation length that leaves no room for the event does not report it (6.6.1.4).
        if limit > 4 {
            state.events[reported] = nil
        }
        let information: [UInt8]
        switch reported {
        case .operationalChange: information = [state.persistentPrevent ? 0x80 : 0, 0, 0]
        case .power: information = [state.power.rawValue, 0, 0]
        // Media Present while a disc is in; a slot has no door to open.
        case .media: information = [disc == nil ? 0 : 0x02, 0, 0]
        case .deviceBusy: information = [0, 0, 0]
        }
        return send([0, 4, reported.rawValue, supported, event] + information, limit: limit)
    }

    // MARK: - Power and the tray

    // The Idle and Standby timers of the Power Condition page, in the 100 ms units it counts in.
    private func elapse() {
        guard let page = state.pages.first(where: { $0.code == 0x1A }) else { return }
        let time = now()
        func expired(_ enabled: UInt8, timer: Int, since: ContinuousClock.Instant) -> Bool {
            let limit = Duration.milliseconds(100 * Int64(Self.be32(page.values, timer)))
            return page.values[1] & enabled != 0 && time - since >= limit
        }
        if state.power == .active, expired(0b10, timer: 2, since: state.idleSince) {
            enter(.idle)
        }
        if state.power != .standby, expired(0b01, timer: 6, since: state.standbySince) {
            enter(.standby)
        }
    }

    // Every change of power state is an event (6.42.3.2), and so is a request for the state the drive is in.
    private func enter(_ power: Power) {
        state.power = power
        state.events[.power] = 1
    }

    // A command that reads the disc reloads both timers and needs the drive Active (Annex H).
    private func touch() {
        state.idleSince = now()
        state.standbySince = state.idleSince
        if state.power != .active {
            enter(.active)
        }
    }

    private func startStop(_ cdb: [UInt8]) -> SCSIOutcome {
        let condition = cdb[4] >> 4
        guard condition == 0 else {
            switch condition {
            case 2:
                state.standbySince = now()
                enter(.idle)
                return .good
            case 3:
                enter(.standby)
                return .good
            // A USB device cannot take its own power away, so the request to sleep fails (6.42.3.2).
            case 5:
                state.events[.power] = 2
                return fail(.invalidField)
            default:
                return fail(.invalidField)
            }
        }
        // No format layers to choose from (6.42.2.6).
        guard cdb[3] & 0b11 == 0, cdb[4] & 0b100 == 0 else { return fail(.invalidField) }
        if cdb[4] & 0b10 != 0 {
            // A slot does not load; an eject takes the disc out unless the guest prevents it (6.42.2.5).
            guard cdb[4] & 1 == 0 else { return fail(.invalidField) }
            guard !isRemovalPrevented else { return fail(.removalPrevented) }
            if let disc {
                remove()
                ejectedByGuest = disc
            }
            return .good
        }
        if cdb[4] & 1 != 0 {
            touch()
        }
        return .good
    }

    private func preventAllow(_ cdb: [UInt8]) -> SCSIOutcome {
        state.standbySince = now()
        if cdb[4] & 0b10 != 0 {
            state.persistentPrevent = cdb[4] & 1 != 0
        } else {
            state.removalPrevented = cdb[4] & 1 != 0
        }
        return .good
    }

    // MARK: - Mode pages

    private static let defaultPages = [
        // Read/Write Error Recovery (7.3): no retries; the bits a Random Readable drive must take change.
        ModePage(
            code: 0x01, values: [UInt8](repeating: 0, count: 10),
            changeable: [0x37] + [UInt8](repeating: 0, count: 9)),
        // Power Condition (SPC-3): both timers off until the host turns them on.
        ModePage(
            code: 0x1A, values: [UInt8](repeating: 0, count: 10),
            changeable: [0, 0b11] + [UInt8](repeating: 0xFF, count: 8)),
        // Timeout and Protect (7.8): 30 s for a Group 1 command and 60 s for a Group 2 one. The host may ask for
        // timeouts as errors and for write protection, neither of which changes what the drive does.
        ModePage(
            code: 0x1D, values: [0, 0, 0, 0, 0, 30, 0, 60, 0, 0],
            changeable: [0, 0, 0x05] + [UInt8](repeating: 0, count: 7)),
    ]

    private func modeSense(_ cdb: [UInt8], header: Int, limit: Int) -> SCSIOutcome {
        let control = cdb[2] >> 6
        let code = cdb[2] & 0x3F
        guard control != 3 else { return fail(.savingNotSupported) }
        let source = control == 2 ? Self.defaultPages : state.pages
        let pages = source.filter { code == 0x3F || $0.code == code }
        guard !pages.isEmpty else { return fail(.invalidField) }
        let body = pages.flatMap { [$0.code, UInt8($0.values.count)] + (control == 1 ? $0.changeable : $0.values) }
        // No block descriptors (7.2).
        let lead = header == 8 ? Self.be16(6 + body.count) + [0, 0, 0, 0, 0, 0] : [UInt8(3 + body.count), 0, 0, 0]
        return send(lead + body, limit: limit)
    }

    private func modeSelect(length: Int, _ cdb: [UInt8]) -> SCSIOutcome {
        // Pages in the format of this standard, which the drive cannot save.
        guard cdb[1] & 0x10 != 0, cdb[1] & 0x01 == 0 else { return fail(.invalidField) }
        guard length > 0 else { return .good }
        state.selecting = cdb
        return .parameters(length)
    }

    private func select(_ list: [UInt8], _ cdb: [UInt8]) -> SCSIOutcome {
        let header = cdb[0] == 0x55 ? 8 : 4
        guard list.count >= header else { return fail(.parameterListLengthError) }
        guard (header == 8 ? Self.be16(list, 6) : Int(list[3])) == 0 else { return fail(.invalidParameter) }
        var pages = state.pages
        var offset = header
        while offset < list.count {
            guard offset + 2 <= list.count, offset + 2 + Int(list[offset + 1]) <= list.count else {
                return fail(.parameterListLengthError)
            }
            let values = Array(list[offset + 2..<offset + 2 + Int(list[offset + 1])])
            // A page the drive has, of the length it has, that differs only where the page may change (7.2).
            guard let index = pages.firstIndex(where: { $0.code == list[offset] & 0x3F }),
                values.count == pages[index].values.count
            else { return fail(.invalidParameter) }
            let page = pages[index]
            guard values.indices.allSatisfy({ (values[$0] ^ page.values[$0]) & ~page.changeable[$0] == 0 }) else {
                return fail(.invalidParameter)
            }
            pages[index].values = values
            offset += 2 + values.count
        }
        // Timers that changed start from now (Annex H).
        let timers = { (pages: [ModePage]) in pages.first { $0.code == 0x1A }?.values }
        if timers(pages) != timers(state.pages) {
            state.idleSince = now()
            state.standbySince = state.idleSince
        }
        state.pages = pages
        return .good
    }

    // MARK: - Disc structures

    private func readTOC(_ cdb: [UInt8]) -> SCSIOutcome {
        touch()
        let time = cdb[1] & 0b10 != 0
        func address(_ block: UInt64) -> [UInt8] {
            time ? Self.msf(block) : Self.be32(UInt32(min(block, 0xFFFF_FFFF)))
        }
        let track = cdb[6]
        var body: [UInt8]
        // Software for older drives puts the format in the top of the control byte instead (Annex E.16).
        let format = cdb[2] & 0x0F != 0 ? cdb[2] & 0x0F : cdb[9] >> 6
        // A DVD has no table of contents: the drive makes up one session with one data track (6.25).
        switch format {
        case 0:
            guard track <= 1 || track == 0xAA else { return fail(.invalidField) }
            body = [1, 1]
            if track <= 1 {
                body += [0, 0x14, 1, 0] + address(0)
            }
            body += [0, 0x14, 0xAA, 0] + address(blocks)
        case 1:
            body = [1, 1, 0, 0x14, 1, 0] + address(0)
        default:
            return fail(.invalidField)
        }
        return send(Self.be16(body.count) + body, limit: Self.be16(cdb, 7))
    }

    // Minutes, seconds and frames of 75 a second, 2 seconds after the start of the disc.
    private static func msf(_ block: UInt64) -> [UInt8] {
        let frames = min(block + 150, 255 * 60 * 75 + 59 * 75 + 74)
        return [0, UInt8(frames / 75 / 60), UInt8(frames / 75 % 60), UInt8(frames % 75)]
    }

    private func readDiscInformation(_ cdb: [UInt8]) -> SCSIOutcome {
        touch()
        guard cdb[1] & 0b111 == 0 else { return fail(.invalidField) }
        // A complete disc of one session with one track, which cannot be erased.
        var information = [UInt8](repeating: 0, count: 32)
        information[0] = 0x0E
        information[1] = 1
        information[2] = 1
        information[3] = 1
        information[4] = 1
        information[5] = 0x20
        return send(Self.be16(information.count) + information, limit: Self.be16(cdb, 7))
    }

    private func readDiscStructure(_ cdb: [UInt8]) -> SCSIOutcome {
        touch()
        // Structures of a DVD, whose one layer is layer 0.
        guard cdb[1] & 0x0F == 0 else { return fail(.invalidField) }
        let format = cdb[7]
        guard cdb[6] == 0 || ![0x00, 0x01, 0x04].contains(format) else { return fail(.invalidField) }
        let structure: [UInt8]
        switch format {
        case 0x00:
            // A 120 mm DVD-ROM of one embossed layer at 10.08 Mbps, whose data starts at physical sector 030000h.
            let end = UInt32(min(0x03_0000 + blocks - 1, 0xFF_FFFF))
            structure =
                [0x01, 0x02, 0x01, 0x00] + Self.be32(0x03_0000) + Self.be32(end) + Self.be32(0)
                + [UInt8](repeating: 0, count: 2048 - 16)
        // No copyright protection, and every region plays the disc.
        case 0x01: structure = [0, 0, 0, 0]
        // The manufacturing information of the lead-in, which an image lacks.
        case 0x04: structure = [UInt8](repeating: 0, count: 2048)
        // The structures the drive reads, none of which it writes, without their obsolete lengths.
        case 0xFF: structure = [0x00, 0x01, 0x04, 0xFF].flatMap { [$0, 0x40, 0, 0] }
        // Among the rest is the burst cutting area, 03h, which the disc lacks.
        default: return fail(.invalidField)
        }
        return send(Self.be16(structure.count + 2) + [0, 0] + structure, limit: Self.be16(cdb, 8))
    }

    // MARK: - Streaming

    private func getPerformance(_ cdb: [UInt8]) -> SCSIOutcome {
        touch()
        // Performance data for reading, at the one tolerance there is (6.7).
        let exceptions = cdb[1] & 0b11
        guard cdb[10] == 0, cdb[1] >> 3 & 0b11 == 0b10, cdb[1] & 0b100 == 0, exceptions != 0b11 else {
            return fail(.invalidField)
        }
        // One speed from the first block to the last, and no exceptions to it.
        let speed = Self.be32(Self.performance)
        let nominal = exceptions == 0 ? Self.be32(0) + speed + Self.be32(UInt32(blocks - 1)) + speed : []
        let header = Self.be32(UInt32(4 + nominal.count)) + [exceptions == 0 ? 0 : 1, 0, 0, 0]
        return .data(Data(header + (Self.be16(cdb, 8) > 0 ? nominal : [])))
    }

    private func setStreaming(_ cdb: [UInt8]) -> SCSIOutcome {
        touch()
        guard cdb[8] == 0 else { return fail(.invalidField) }
        let length = Self.be16(cdb, 9)
        guard length > 0 else { return .good }
        state.selecting = cdb
        return .parameters(length)
    }

    // The performance descriptor of SET STREAMING (6.41). Nothing holds the drive to a rate, so it keeps no setting.
    private func stream(_ descriptor: [UInt8]) -> SCSIOutcome {
        guard descriptor.count >= 28 else { return fail(.parameterListLengthError) }
        // Restore Drive Defaults leaves the other fields without meaning.
        guard descriptor[0] & 0b100 == 0 else { return .good }
        // No write rotation control but the default.
        guard descriptor[0] >> 3 & 0b11 == 0 else { return fail(.invalidParameter) }
        // An exact request holds only for blocks of the disc at no more than the speed GET PERFORMANCE names.
        if descriptor[0] & 0b10 != 0 {
            let first = UInt64(Self.be32(descriptor, 4))
            let last = UInt64(Self.be32(descriptor, 8))
            let kilobytes = UInt64(Self.be32(descriptor, 12))
            let milliseconds = UInt64(Self.be32(descriptor, 16))
            guard first <= last, last < blocks, milliseconds > 0,
                kilobytes * 1000 <= UInt64(Self.performance) * milliseconds
            else { return fail(.invalidParameter) }
        }
        return .good
    }

    // MARK: - Helpers

    private static func ascii(_ text: String, count: Int) -> [UInt8] {
        Array((Array(text.utf8) + [UInt8](repeating: 0x20, count: count)).prefix(count))
    }

    private static func be16(_ value: Int) -> [UInt8] {
        [UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)]
    }

    private static func be32(_ value: UInt32) -> [UInt8] {
        withUnsafeBytes(of: value.bigEndian) { Array($0) }
    }

    private static func be16(_ bytes: [UInt8], _ offset: Int) -> Int {
        Int(bytes[offset]) << 8 | Int(bytes[offset + 1])
    }

    private static func be32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        bytes[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) }
    }
}
