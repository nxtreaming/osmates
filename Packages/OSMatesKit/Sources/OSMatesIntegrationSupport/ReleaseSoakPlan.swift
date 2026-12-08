import Foundation
import OSMatesDomain

// The release soak of Windows on the engine: its phases and bounds, how it judges each boot, what it keeps between runs
// of one night and what it writes at the end (ADR-0118). ReleaseSoakRun in the integration tests drives it.
public enum ReleaseSoakPlan {
    public enum Kind: String, Codable, Hashable, Sendable {
        case restarts, coldBoots, featureUpdate, cumulativeUpdate, displays, end
    }

    public struct Phase: Codable, Hashable, Sendable {
        public var id: String
        public var kind: Kind
        public var count: Int

        public init(_ id: String, _ kind: Kind, count: Int = 1) {
            self.id = id
            self.kind = kind
            self.count = count
        }
    }

    // Each update is followed by boots of the updated system; the feature update comes while the clone and the ISO are
    // the same build. The display sizes of three kinds of machine come before the end checks (ADR-0245).
    public static let phases = [
        Phase("restarts-1", .restarts, count: 50),
        Phase("cold-boots-1", .coldBoots, count: 10),
        Phase("feature-update", .featureUpdate),
        Phase("restarts-2", .restarts, count: 50),
        Phase("cumulative-update", .cumulativeUpdate),
        Phase("cold-boots-2", .coldBoots, count: 10),
        Phase("displays", .displays),
        Phase("end", .end),
    ]

    public enum SelectionError: Error, Hashable, CustomStringConvertible {
        case unknownPhase(String)
        case tooMany(String, asked: Int, most: Int)
        case notACount(String)

        public var description: String {
            switch self {
            case .unknownPhase(let id):
                "OSMATES_SOAK_ONLY names \(id), which is not a phase; the phases are "
                    + ReleaseSoakPlan.phases.map(\.id).joined(separator: ", ")
            case .tooMany(let id, let asked, let most):
                "OSMATES_SOAK_ONLY asks \(asked) cycles of \(id), which has \(most)"
            case .notACount(let item): "OSMATES_SOAK_ONLY's \(item) does not end in a count of 1 or more"
            }
        }
    }

    // OSMATES_SOAK_ONLY: phase ids with optional counts, such as `restarts-1:3,cold-boots-1:2`, in the table's order.
    public static func select(_ text: String?) throws -> [Phase] {
        guard let text, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return phases }
        var asked: [String: Int] = [:]
        for item in text.split(separator: ",").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            let parts = item.split(separator: ":", maxSplits: 1).map(String.init)
            guard let phase = phases.first(where: { $0.id == parts.first }) else {
                throw SelectionError.unknownPhase(parts.first ?? item)
            }
            var count = phase.count
            if parts.count == 2 {
                guard let number = Int(parts[1]), number > 0 else { throw SelectionError.notACount(item) }
                guard number <= phase.count else {
                    throw SelectionError.tooMany(phase.id, asked: number, most: phase.count)
                }
                count = number
            }
            asked[phase.id] = count
        }
        return phases.compactMap { phase in asked[phase.id].map { Phase(phase.id, phase.kind, count: $0) } }
    }

    // A run of fewer phases or cycles than the table's never becomes a release's record.
    public static func isPartial(_ selection: [Phase]) -> Bool {
        selection != phases
    }

    public enum Bounds {
        public static let bootManager = Duration.seconds(120)
        public static let agent = Duration.seconds(300)
        public static let loginScreen = Duration.seconds(300)
        // A Windows restart's event waits for the runner's read of the last frame, up to 30 s after the restart.
        public static let restartedEvent = Duration.seconds(60)
        public static let stop = Duration.seconds(28)
        public static let workerExit = Duration.seconds(30)
        public static let clock = 2.0
        public static let daemonRestart = Duration.seconds(60)
        public static let isoCopy = Duration.seconds(3600)
        public static let setupScan = Duration.seconds(30 * 60)
        public static let featureUpdate = Duration.seconds(180 * 60)
        public static let cumulativeUpdate = Duration.seconds(60 * 60)
        // A Windows that shows it works on its shutdown gets as long as `vm stop` gives it (ADR-0060).
        public static let servicingStop = Duration.seconds(2 * 3600)
    }

    // One guest at a time on a 24 GiB Mac that is in use by day.
    public static let guestMemory: UInt64 = 6 << 30
    // A clone smaller than this grows to it before its first start (ADR-0088).
    public static let diskSize: UInt64 = 64 << 30
    public static let markerBytes = 64 << 20
    public static let fetchBytes = 16 << 20
    public static let minimumMemory: UInt64 = 16 << 30
    // Beside the base, the ISO and the update, on the library's volume.
    public static let minimumFreeBytes: Int64 = 60_000_000_000
    public static let interruptBelowBytes: Int64 = 10_000_000_000
    public static let maximumDiagnostics = 5
    public static let plannedDaemonRestarts = [
        "restarts-1": 25, "restarts-2": 25, "cold-boots-1": 5, "cold-boots-2": 5,
    ]

    public static func signsIn(kind: Kind, index: Int) -> Bool {
        switch kind {
        case .restarts: index % 10 == 0
        case .coldBoots: index % 5 == 0
        case .featureUpdate, .cumulativeUpdate, .displays, .end: false
        }
    }

    public static func daemonRestartKey(phase: String) -> String {
        "\(phase)#\(plannedDaemonRestarts[phase] ?? 0)"
    }

    // Once each, and never late: a resume past the cycle does not make it up.
    public static func restartsTheDaemon(phase: String, cycle: Int, done: [String]) -> Bool {
        plannedDaemonRestarts[phase] == cycle && !done.contains(daemonRestartKey(phase: phase))
    }

    // MARK: - The console

    // The firmware's line for each start of Windows Boot Manager.
    public static func bootManagerLines(in console: String) -> Int {
        console.split(whereSeparator: \.isNewline).count {
            $0.contains("BdsDxe: starting Boot") && $0.contains("\"Windows Boot Manager\"")
        }
    }

    // A worker's console starts empty (FileConsoleLog), so a restart adds a line to its own and a cold boot writes one
    // in the new worker's.
    public static func bootManagerStarted(kind: Kind, before: Int, after: Int) -> Bool {
        kind == .coldBoots ? after >= 1 : after > before
    }

    public static func judgeWorker(kind: Kind, before: Int32?, after: Int32?) -> Finding? {
        guard let after else { return Finding(.worker, "no worker runs the machine") }
        if kind == .coldBoots {
            return after == before ? Finding(.worker, "the cold boot kept worker \(after)") : nil
        }
        return after == before ? nil : Finding(.worker, "worker \(before.map(String.init) ?? "none") became \(after)")
    }

    // Once a worker: the peak is lifetime, so a passed earlier reading already failed (ADR-0149 point 7).
    public static func judgeMemory(_ memory: MachineMemory?, worker: Int32?, after cycles: [Cycle]) -> Finding? {
        guard let memory, memory.peak > memory.budget.bytes else { return nil }
        if let worker, let last = cycles.last(where: { $0.footprintPeak != nil }), last.worker == worker,
            let peak = last.footprintPeak, peak > memory.budget.bytes
        {
            return nil
        }
        let (peak, budget) = (MachineMemory.spoken(memory.peak), MachineMemory.spoken(memory.budget.bytes))
        let now = MachineMemory.spoken(memory.footprint)
        return Finding(.memory, "the worker's peak \(peak) passed its \(budget) budget; it takes \(now) now")
    }

    // MARK: - Findings

    public enum Check: String, Codable, Hashable, Sendable, CaseIterable {
        case bootManager, agent, loginScreen, worker, restarted, recovery, signIn, stop, display, network, disk, clock,
            devices, identity, events, bugcheck, daemon, crash, keepAwake, update, end, audit, host, memory
        // The displays phase's (ADR-0245).
        case displaySize
        // The week's soak's own (ADR-0211).
        case growth, stall, copy, share, pause
    }

    public struct Finding: Codable, Hashable, Sendable, CustomStringConvertible {
        public var check: Check
        public var detail: String

        public init(_ check: Check, _ detail: String) {
            self.check = check
            self.detail = detail
        }

        public var description: String { "\(check.rawValue): \(detail)" }
    }

    // MARK: - The probe after every boot

    // What the probe's PowerShell prints, one JSON object; strings are cut to 300 characters and the events to 50 kinds.
    public struct Probe: Codable, Hashable, Sendable {
        public struct Display: Codable, Hashable, Sendable {
            public var found: Bool
            public var status: String
            public var code: Int
            public var width: Int
            public var height: Int

            public init(found: Bool, status: String, code: Int, width: Int, height: Int) {
                self.found = found
                self.status = status
                self.code = code
                self.width = width
                self.height = height
            }
        }

        public struct Address: Codable, Hashable, Sendable {
            public var address: String
            public var origin: String

            public init(address: String, origin: String) {
                self.address = address
                self.origin = origin
            }
        }

        public struct Network: Codable, Hashable, Sendable {
            public var found: Bool
            public var status: String
            public var mac: String
            public var addresses: [Address]
            public var gateway: String
            public var fetched: Int64

            public init(
                found: Bool, status: String, mac: String, addresses: [Address], gateway: String, fetched: Int64
            ) {
                self.found = found
                self.status = status
                self.mac = mac
                self.addresses = addresses
                self.gateway = gateway
                self.fetched = fetched
            }
        }

        // marker.bin's hash, and that of marker.next, which the run moves into its place once its checkpoint has it.
        public struct Marker: Codable, Hashable, Sendable {
            public var found: String?
            public var written: String

            public init(found: String?, written: String) {
                self.found = found
                self.written = written
            }
        }

        public struct Device: Codable, Hashable, Sendable {
            public var id: String
            public var name: String
            public var code: Int
            public var present: Bool

            public init(id: String, name: String, code: Int, present: Bool) {
                self.id = id
                self.name = name
                self.code = code
                self.present = present
            }
        }

        // A log's oldest and newest EventRecordID when the probe read it, and the id above which it read.
        public struct LogRange: Codable, Hashable, Sendable {
            public var oldest: UInt64
            public var newest: UInt64
            public var from: Int64

            public init(oldest: UInt64, newest: UInt64, from: Int64) {
                self.oldest = oldest
                self.newest = newest
                self.from = from
            }
        }

        // Events of one log, provider, id, level and first property, the newest first.
        public struct EventGroup: Codable, Hashable, Sendable {
            public var log: String
            public var provider: String
            public var id: Int
            public var level: Int
            public var count: Int
            public var message: String
            public var properties: [String]

            public init(
                log: String, provider: String, id: Int, level: Int, count: Int = 1, message: String = "",
                properties: [String] = []
            ) {
                self.log = log
                self.provider = provider
                self.id = id
                self.level = level
                self.count = count
                self.message = message
                self.properties = properties
            }
        }

        public struct Events: Codable, Hashable, Sendable {
            public var system: LogRange
            public var application: LogRange
            public var groups: [EventGroup]
            // More than 50 kinds of events; the rest, which the probe sorts after the first list's, were not read.
            public var cut: Bool

            public init(system: LogRange, application: LogRange, groups: [EventGroup], cut: Bool) {
                self.system = system
                self.application = application
                self.groups = groups
                self.cut = cut
            }
        }

        // The guest's UTC at the script's start and its boot, in milliseconds since 1970; seconds from that read to the
        // script's end.
        public var utc: Int64
        public var elapsed: Double
        public var boot: Int64
        public var build: String
        public var uuid: String
        public var display: Display
        public var network: Network
        public var marker: Marker
        public var devices: [Device]
        public var events: Events
        public var minidumps: [String]
        public var memoryDump: Int64?

        public init(
            utc: Int64, elapsed: Double, boot: Int64, build: String, uuid: String, display: Display,
            network: Network, marker: Marker, devices: [Device], events: Events, minidumps: [String],
            memoryDump: Int64?
        ) {
            self.utc = utc
            self.elapsed = elapsed
            self.boot = boot
            self.build = build
            self.uuid = uuid
            self.display = display
            self.network = network
            self.marker = marker
            self.devices = devices
            self.events = events
            self.minidumps = minidumps
            self.memoryDump = memoryDump
        }
    }

    public struct EventIDs: Codable, Hashable, Sendable {
        public var system: UInt64
        public var application: UInt64

        public init(system: UInt64, application: UInt64) {
            self.system = system
            self.application = application
        }
    }

    // A log whose newest record is below the last one read was cleared, as an upgrade may do: read it from its oldest.
    public static func nextRead(after last: UInt64, in range: Probe.LogRange) -> (from: UInt64, reset: Bool) {
        range.newest < last ? (range.oldest > 0 ? range.oldest - 1 : 0, true) : (last, false)
    }

    // nil for an id the next probe's script could not take as an Int64.
    public static func nextIDs(after probe: Probe) -> EventIDs? {
        let (system, application) = (probe.events.system.newest, probe.events.application.newest)
        guard Int64(exactly: system) != nil, Int64(exactly: application) != nil else { return nil }
        return EventIDs(system: system, application: application)
    }

    // What the checkpoint expects of marker.bin while marker.next replaces it: the marker the probe found, if it was an
    // expected one, or else still the expected one, so a redone cycle fails as the cut one did; or the new one.
    public static func markersBeforeTheMove(_ probed: Probe.Marker, marker: String?, pending: String?) -> (
        marker: String?, pending: String?
    ) {
        let expected = [marker, pending].compactMap { $0 }
        let found = expected.isEmpty || expected.contains { $0 == probed.found }
        return (found ? probed.found : marker, probed.written)
    }

    // The host's screenshot after a Shift key and two seconds.
    public struct Screenshot: Hashable, Sendable {
        public var width: Int
        public var height: Int
        public var isOneColour: Bool

        public init(width: Int, height: Int, isOneColour: Bool) {
            self.width = width
            self.height = height
            self.isOneColour = isOneColour
        }
    }

    // What the probe of one boot is held to: the previous probe's boot, marker and event ids, nil on a run's first.
    public struct Expectation: Hashable, Sendable {
        public var kind: Kind
        public var bootTime: Int64?
        public var macAddress: String
        public var marker: String?
        // The marker the last probe wrote, while its move into place may have been cut.
        public var pendingMarker: String?
        public var uuid: String?
        public var events: EventIDs?
        public var dumps: [String]
        public var memoryDump: Int64?
        public var sent: Date
        public var received: Date
        public var screenshot: Screenshot?
        public var knownErrors: [KnownError]
        // The restart or stop before this boot ended a signed-in session: the cycle signed in, or it is a run's first,
        // which ends the session the clone's first start signed in to.
        public var endedASession: Bool

        public init(
            kind: Kind, bootTime: Int64?, macAddress: String, marker: String?, pendingMarker: String? = nil,
            uuid: String?, events: EventIDs?, dumps: [String] = [], memoryDump: Int64? = nil, sent: Date,
            received: Date, screenshot: Screenshot?, knownErrors: [KnownError] = ReleaseSoakPlan.knownErrors,
            endedASession: Bool = false
        ) {
            self.kind = kind
            self.bootTime = bootTime
            self.macAddress = macAddress
            self.marker = marker
            self.pendingMarker = pendingMarker
            self.uuid = uuid
            self.events = events
            self.dumps = dumps
            self.memoryDump = memoryDump
            self.sent = sent
            self.received = received
            self.screenshot = screenshot
            self.knownErrors = knownErrors
            self.endedASession = endedASession
        }
    }

    public struct Judgement: Hashable, Sendable {
        public var findings: [Finding] = []
        // Other errors a known error matched, and what an update phase or another program logged.
        public var known: [String] = []
        public var recorded: [String] = []
        public var notes: [String] = []

        public init() {}
    }

    public static let virtioGPU = "PCI\\VEN_1AF4&DEV_1050"
    public static let virtioNet = "PCI\\VEN_1AF4&DEV_1041"

    public static func judge(_ probe: Probe, against expected: Expectation) -> Judgement {
        var judgement = Judgement()
        func fail(_ check: Check, _ detail: String) {
            judgement.findings.append(Finding(check, detail))
        }
        if let before = expected.bootTime, probe.boot == before {
            fail(.restarted, "LastBootUpTime did not change")
        }
        let display = probe.display
        if !display.found {
            fail(.display, "no present \(virtioGPU) controller")
        } else if display.status != "OK" || display.code != 0 {
            fail(.display, "\(virtioGPU) is \(display.status) with code \(display.code)")
        }
        if let shot = expected.screenshot {
            if shot.width != display.width || shot.height != display.height {
                fail(
                    .display,
                    "the screenshot is \(shot.width) x \(shot.height), the guest's mode \(display.width) x \(display.height)"
                )
            }
            if shot.isOneColour {
                fail(.display, "the screenshot is one colour")
            }
        }
        judgement.findings += judgeNetwork(probe.network, macAddress: expected.macAddress)
        let markers = [expected.marker, expected.pendingMarker].compactMap { $0 }
        if !markers.isEmpty, !markers.contains(where: { $0 == probe.marker.found }) {
            fail(
                .disk,
                "the marker written before the boot reads \(probe.marker.found ?? "no file"), not "
                    + markers.joined(separator: " or "))
        }
        if let finding = judgeClock(
            guest: date(milliseconds: probe.utc), sent: expected.sent, received: expected.received,
            elapsed: probe.elapsed)
        {
            judgement.findings.append(finding)
        }
        for device in probe.devices where device.present && device.code != 0 {
            fail(.devices, "\(device.name) (\(device.id)) has problem code \(device.code)")
        }
        if let uuid = expected.uuid, probe.uuid.caseInsensitiveCompare(uuid) != .orderedSame {
            fail(.identity, "the SMBIOS UUID is \(probe.uuid), not \(uuid)")
        }
        if let last = expected.events {
            for (log, last, range) in [
                ("System", last.system, probe.events.system),
                ("Application", last.application, probe.events.application),
            ] {
                let read = nextRead(after: last, in: range)
                if read.reset {
                    judgement.notes.append("logReset: the \(log) log's newest record \(range.newest) is below \(last)")
                }
                if Int64(exactly: read.from) != range.from {
                    fail(.events, "the probe read the \(log) log above \(range.from), not \(read.from)")
                }
            }
            let events = judgeEvents(
                probe.events.groups, during: expected.kind, known: expected.knownErrors,
                endedASession: expected.endedASession)
            judgement.findings += events.findings
            judgement.known += events.known
            judgement.recorded += events.recorded
            // The probe puts the first list's events first, so during an update a cut leaves out only what is recorded.
            if probe.events.cut {
                let text = "more than 50 kinds of events since the last probe; the first 50 were judged"
                if isUpdate(expected.kind) {
                    judgement.notes.append(text)
                } else {
                    fail(.events, text)
                }
            }
        }
        for dump in probe.minidumps where !expected.dumps.contains(dump) {
            fail(.bugcheck, "a new minidump, \(dump)")
        }
        if let written = probe.memoryDump, written > (expected.memoryDump ?? 0) {
            fail(.bugcheck, "C:\\Windows\\MEMORY.DMP was written")
        }
        return judgement
    }

    public static func judgeNetwork(_ network: Probe.Network, macAddress: String) -> [Finding] {
        guard network.found else { return [Finding(.network, "no \(virtioNet) adapter")] }
        var findings: [Finding] = []
        if network.status != "Up" {
            findings.append(Finding(.network, "the adapter is \(network.status)"))
        }
        if network.mac.replacingOccurrences(of: ":", with: "-").caseInsensitiveCompare(
            macAddress.replacingOccurrences(of: ":", with: "-")) != .orderedSame
        {
            findings.append(Finding(.network, "the adapter's MAC is \(network.mac), not \(macAddress)"))
        }
        let leases = network.addresses.filter { $0.origin == "Dhcp" && !$0.address.hasPrefix("169.254.") }
        if leases.isEmpty {
            let addresses = network.addresses.map { "\($0.address) (\($0.origin))" }.joined(separator: ", ")
            findings.append(Finding(.network, "no DHCP IPv4 lease: \(addresses.isEmpty ? "no address" : addresses)"))
        }
        if network.gateway.isEmpty {
            findings.append(Finding(.network, "no default route"))
        }
        if network.fetched != Int64(fetchBytes) {
            findings.append(Finding(.network, "fetched \(network.fetched) of \(fetchBytes) bytes from the gateway"))
        }
        return findings
    }

    public static func date(milliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: Double(milliseconds) / 1000)
    }

    // The guest read its clock between the exec's send and the reply less the script's own time after the read; half
    // that span is allowed beside the bound.
    public static func clockOffset(guest: Date, sent: Date, received: Date, elapsed: Double) -> (
        offset: Double, allowed: Double
    ) {
        let span = max(0, received.timeIntervalSince(sent) - elapsed)
        let middle = sent.addingTimeInterval(span / 2)
        return (abs(guest.timeIntervalSince(middle)), Bounds.clock + span / 2)
    }

    public static func judgeClock(guest: Date, sent: Date, received: Date, elapsed: Double) -> Finding? {
        let (offset, allowed) = clockOffset(guest: guest, sent: sent, received: received, elapsed: elapsed)
        guard offset > allowed else { return nil }
        return Finding(
            .clock, String(format: "the guest's clock is %.1f s off the Mac's, %.1f s allowed", offset, allowed))
    }

    public static func isUpdate(_ kind: Kind) -> Bool {
        kind == .featureUpdate || kind == .cumulativeUpdate
    }

    // MARK: - Events

    // Events that fail a cycle at any level and any count. Providers are compared without "Microsoft-Windows-".
    public struct HardEvent: Hashable, Sendable {
        public var log: String
        public var provider: String
        // nil: any id.
        public var ids: Set<Int>?
        // The service or program the event must name; nil: any.
        public var naming: [String]?

        public init(_ log: String, _ provider: String, _ ids: Set<Int>?, naming: [String]? = nil) {
            self.log = log
            self.provider = provider
            self.ids = ids
            self.naming = naming
        }
    }

    // The agent's service (osmates-agent/src/service.rs), the share's (WindowsAnswerFile) and WinFsp's launcher, by
    // service and display name.
    public static let osmatesServices = [
        "OSMates Agent", "OSMatesAgent", "VirtioFsSvc", "VirtIO-FS Service", "WinFsp.Launcher",
    ]
    public static let agentPrograms = ["osmates-agent.exe", "virtiofs.exe"]

    public static let hardEvents = [
        HardEvent("System", "Kernel-Power", [41]),
        HardEvent("System", "EventLog", [6008]),
        HardEvent("System", "WER-SystemErrorReporting", [1001]),
        HardEvent("System", "WHEA-Logger", nil),
        HardEvent("System", "disk", [7, 51, 153]),
        HardEvent("System", "stornvme", [11, 129]),
        HardEvent("System", "Ntfs", [55, 137]),
        HardEvent("System", "volmgr", [46, 161]),
        HardEvent("System", "Display", [4101]),
        HardEvent("System", "Service Control Manager", [7031, 7034], naming: osmatesServices),
        HardEvent("Application", "Application Error", [1000], naming: agentPrograms),
        HardEvent("Application", "Application Hang", [1002], naming: agentPrograms),
        HardEvent("Application", "Windows Error Reporting", [1001], naming: agentPrograms),
    ]

    // The list as the probe's script matches an event, which reads System warnings of it only and sorts it first:
    // "log|provider|id", or "log|provider" for any id, lowercased, and the names one of which the event must contain.
    public static var probeKeys: [(key: String, naming: [String])] {
        hardEvents.flatMap { hard in
            let stem = "\(hard.log.lowercased())|\(provider(hard.provider))"
            return (hard.ids.map { $0.sorted().map { "\(stem)|\($0)" } } ?? [stem]).map { ($0, hard.naming ?? []) }
        }
    }

    // An Error or Critical event of the System log that is Windows' own, with the reason: a Microsoft page, the base's
    // clone logging it with the engine idle, or, where neither is had, what the runs saw of it. Each entry is reviewed
    // as any change.
    public struct KnownError: Codable, Hashable, Sendable {
        // What the event's first or second property may be.
        public enum Subject: Codable, Hashable, Sendable {
            // The whole property: a service's name or an error code.
            case named(String)
            // A packaged COM server, `<package full name>!<entry>`, of any package of this publisher ID.
            case publisher(String)
            // A COM class or AppID as DistributedCOM names one, `{8-4-4-4-12}`.
            case guid
            // Any per-user service's display name, `<name>_<the session's LUID in hex>`.
            case perUser
        }

        // Another event of the same read that says the cause: each of its groups has this first property.
        public struct Witness: Codable, Hashable, Sendable {
            public var provider: String
            public var id: Int
            public var subject: String

            public init(provider: String, id: Int, subject: String) {
                self.provider = provider
                self.id = id
                self.subject = subject
            }
        }

        public var provider: String
        public var id: Int
        // nil: any first property.
        public var subjects: [Subject]?
        // What the second property may be, nil for any: Service Control Manager's error, `%%` and the code, or the
        // service a 7009 names.
        public var seconds: [Subject]?
        public var witness: Witness?
        // Only after a restart or stop that ended a signed-in session (Expectation.endedASession).
        public var atASessionsEnd: Bool
        public var reason: String

        public init(
            provider: String, id: Int, subjects: [Subject]? = nil, seconds: [Subject]? = nil, witness: Witness? = nil,
            atASessionsEnd: Bool = false, reason: String
        ) {
            self.provider = provider
            self.id = id
            self.subjects = subjects
            self.seconds = seconds
            self.witness = witness
            self.atASessionsEnd = atASessionsEnd
            self.reason = reason
        }
    }

    public static let knownErrors: [KnownError] = [
        // The clone's C: holds device encryption's clear key, so ErrorCode reads 0x2000000, then 0. With a TPM
        // protector it reads 0x2000880, which stays a finding.
        KnownError(
            provider: "BitLocker-Driver", id: 24641, subjects: [.named("33554432"), .named("0")],
            reason: "BitLocker's start report on C: with device encryption's clear key, which the base's clone logs at "
                + "every start with the engine idle, cold, restarted or first, and with a TPM protector whose unlock "
                + "works (ADR-0118)"),
        KnownError(
            provider: "TPM-WMI", id: 1040, witness: .init(provider: "TPM-WMI", id: 1041, subject: "EkCertIsAvailable"),
            reason: "Windows' pre-attestation check fails only on its required endorsement key certificate, which the "
                + "TPM has none of (ADR-0051 point 9); the TCG log matches the PCRs"),
        KnownError(
            provider: "DistributedCOM", id: 10010, subjects: sessionServers, atASessionsEnd: true,
            reason: "a COM server of Windows or of a Microsoft app that the session started had not registered when "
                + "the restart or stop ended the session; Microsoft's page for 10010 puts the cause in the server"),
        // 0x8024001E as the probe prints the Int32.
        KnownError(
            provider: "WindowsUpdateClient", id: 20, subjects: [.named("-2145124322")],
            reason: "a restart or stop cut an install of Windows Update, Defender's security intelligence on a base's "
                + "clone some days old, with WU_E_SERVICE_STOP, which Microsoft's WUA codes give as the service or "
                + "system being shut down"),
        // 7043's first property is the service's display name, as Windows 11 gives it.
        KnownError(
            provider: "Service Control Manager", id: 7043,
            subjects: [
                .named("Windows Update"), .named("Update Orchestrator Service"), .named("Delivery Optimization"),
                .named("Background Intelligent Transfer Service"), .named("Windows Modules Installer"),
            ],
            reason: "a restart or stop came while Windows' update stack still worked, as it does after a start of a "
                + "base's clone some days old, and the service did not stop within its preshutdown time-out, after "
                + "which Windows goes on with the shutdown (Microsoft's SERVICE_PRESHUTDOWN_INFO); the service is "
                + "Windows Update, the Update Orchestrator Service, which sequences Windows Update's downloads and "
                + "installs (Microsoft's Windows Update log files), Delivery Optimization, which Windows Update "
                + "downloads with (Microsoft's How Windows Update works), BITS, which Windows Update depends on to "
                + "download, or the Windows Modules Installer, which installs Windows updates (both Microsoft's "
                + "security guidelines for system services in Windows Server 2016)"),
        // Any service and any boot: every restart or stop is a shutdown, signed in or not.
        KnownError(
            provider: "DistributedCOM", id: 10005, subjects: [.named("1115")],
            reason: "DCOM asked for a service's start to run a COM server while a restart or stop shut Windows down, "
                + "and got 1115, which Microsoft's system error codes give as ERROR_SHUTDOWN_IN_PROGRESS, a system "
                + "shutdown is in progress; the service control manager answers with it as the system shuts down "
                + "(Microsoft's ControlService)"),
        // 7024's second property is the service's own exit code, `%%` and the code: 1115, or its HRESULT 0x8007045B,
        // which the log writes signed.
        KnownError(
            provider: "Service Control Manager", id: 7024,
            subjects: [.named("Background Intelligent Transfer Service")],
            seconds: [.named("%%1115"), .named("%%-2147023781"), .named("%%2147943515")],
            reason: "BITS ended with the service-specific error 1115, which Microsoft's system error codes give as "
                + "ERROR_SHUTDOWN_IN_PROGRESS, a system shutdown is in progress, as a restart or stop shut Windows "
                + "down while BITS started (Microsoft's Event ID 7024, EVENT_SERVICE_EXIT_FAILED_SPECIFIC)"),
        // 0x8007045B as the probe prints the UInt32.
        KnownError(
            provider: "Bits-Client", id: 16392, subjects: [.named("2147943515")],
            reason: "BITS failed to start with 0x8007045B, HRESULT_FROM_WIN32 of 1115, which Microsoft's system error "
                + "codes give as ERROR_SHUTDOWN_IN_PROGRESS, as a restart or stop shut Windows down (Microsoft's "
                + "Event ID 16392, BITS_EV_FAILED_TO_START)"),
        KnownError(
            provider: "Service Control Manager", id: 7023, subjects: [.named("SysMain")], seconds: [.named("%%6")],
            reason: "SysMain ended with ERROR_INVALID_HANDLE, which no Microsoft page explains for it, once: at the "
                + "second restart of a fresh clone, which ended no signed-in session; earlier clones' runs, about 200 "
                + "restarts and cold boots, never logged it, nor has the base's clone with the engine idle"),
        // 0x80040154 as the log writes it, unsigned or signed.
        KnownError(
            provider: "Service Control Manager", id: 7023, subjects: [.perUser],
            seconds: [.named("%%2147746132"), .named("%%-2147221164")], atASessionsEnd: true,
            reason: "a per-user service, which Windows creates at a sign-in and deletes at its sign-out (Microsoft's "
                + "Per-user services in Windows), ended with REGDB_E_CLASSNOTREG, class not registered, as the restart "
                + "or stop ended its session; OSMates registers no COM class and no per-user service in the guest"),
        // 7009's first property is the wait in milliseconds and its second the service.
        KnownError(
            provider: "Service Control Manager", id: 7009, subjects: [.named("30000")], seconds: [.perUser],
            atASessionsEnd: true,
            reason: "a per-user service, which Windows creates at a sign-in and deletes at its sign-out (Microsoft's "
                + "Per-user services in Windows), did not connect to the service control manager within 30 s as the "
                + "restart or stop ended its session; OSMates puts no per-user service in the guest"),
        KnownError(
            provider: "Service Control Manager", id: 7030, subjects: [.named("Printer Extensions and Notifications")],
            reason: "Windows marks its Printer Extensions and Notifications service interactive, and no service may "
                + "run interactively since NoInteractiveServices defaults to 1; services cannot interact with a user "
                + "as of Windows Vista (Microsoft's Interactive Services), so the service control manager says so as "
                + "it starts the service"),
    ]

    // Packages of Microsoft's two publishers, Microsoft Windows and Microsoft Corporation, and any CLSID or AppID. The
    // event names no file, and on the base's clone only Windows and Microsoft's apps register COM servers: OSMates'
    // drivers, agent, virtiofs and WinFsp register none (ADR-0118).
    public static let sessionServers: [KnownError.Subject] = [
        .publisher("cw5n1h2txyewy"), .publisher("8wekyb3d8bbwe"), .guid,
    ]

    // The witnesses' events, which the probe reads at any level: "log|provider|id", lowercased.
    public static var witnessKeys: [String] {
        Set(knownErrors.compactMap(\.witness).map { "system|\(provider($0.provider))|\($0.id)" }).sorted()
    }

    // `<name>_<version>_<architecture>_<resource ID>_<publisher ID>!<entry>` as `<name>_<publisher ID>`.
    public static func packageFamily(ofServer server: String) -> String? {
        guard let bang = server.firstIndex(of: "!") else { return nil }
        let parts = server[..<bang].split(separator: "_", omittingEmptySubsequences: false)
        guard parts.count == 5, !parts[0].isEmpty, parts[4].count == 13,
            parts[1].split(separator: ".").count == 4, parts[1].allSatisfy({ $0.isNumber || $0 == "." })
        else { return nil }
        return "\(parts[0])_\(parts[4])"
    }

    static func provider(_ name: String) -> String {
        (name.hasPrefix("Microsoft-Windows-") ? String(name.dropFirst("Microsoft-Windows-".count)) : name).lowercased()
    }

    static func names(_ group: Probe.EventGroup, any names: [String]) -> Bool {
        names.contains { name in
            group.properties.first?.caseInsensitiveCompare(name) == .orderedSame
                || group.message.localizedCaseInsensitiveContains(name)
                || group.properties.contains { $0.localizedCaseInsensitiveContains(name) }
        }
    }

    static func isHard(_ group: Probe.EventGroup) -> Bool {
        hardEvents.contains { hard in
            hard.log == group.log && provider(hard.provider) == provider(group.provider)
                && hard.ids.map { $0.contains(group.id) } != false
                && hard.naming.map { names(group, any: $0) } != false
        }
    }

    // Kernel-Power 41's first property is the BugcheckCode in decimal; WER-SystemErrorReporting 1001's starts with it in
    // hex.
    public static func bugcheck(of group: Probe.EventGroup) -> UInt32? {
        let first = group.properties.first?.trimmingCharacters(in: .whitespaces) ?? ""
        switch (provider(group.provider), group.id) {
        case ("kernel-power", 41):
            guard let code = UInt32(first), code != 0 else { return nil }
            return code
        case ("wer-systemerrorreporting", 1001):
            let hex = first.lowercased().hasPrefix("0x") ? first.dropFirst(2).prefix { $0.isHexDigit } : ""
            return UInt32(hex, radix: 16)
        default:
            return nil
        }
    }

    public static func hex(_ code: UInt32) -> String {
        "0x" + String(code, radix: 16, uppercase: true)
    }

    static func line(_ group: Probe.EventGroup) -> String {
        let times = group.count == 1 ? "" : " x\(group.count)"
        // A `%%` code names the error a known entry matches on, so a miss shows it.
        let code = group.properties.dropFirst().first.flatMap { $0.hasPrefix("%%") ? ", \($0)" : nil } ?? ""
        let subject = group.properties.first.map { $0.isEmpty ? "" : " (\($0)\(code))" } ?? ""
        return "\(group.log) \(group.provider) \(group.id) level \(group.level)\(subject)\(times): "
            + String(group.message.prefix(160))
    }

    // During an update only the hard events fail; other errors are recorded.
    public static func judgeEvents(
        _ groups: [Probe.EventGroup], during kind: Kind, known: [KnownError] = knownErrors, endedASession: Bool = false
    ) -> Judgement {
        var judgement = Judgement()
        for group in groups {
            if isHard(group) {
                judgement.findings.append(Finding(.events, line(group)))
                if let code = bugcheck(of: group) {
                    judgement.findings.append(Finding(.bugcheck, "\(hex(code)) in \(group.provider) \(group.id)"))
                }
            } else if group.log == "System", (1...2).contains(group.level) {
                if isUpdate(kind) {
                    judgement.recorded.append(line(group))
                } else if let match = known.first(where: {
                    matches($0, group, among: groups, endedASession: endedASession)
                }) {
                    judgement.known.append("\(line(group)); known: \(match.reason)")
                } else {
                    let sessionless = known.contains {
                        $0.atASessionsEnd && matches($0, group, among: groups, endedASession: true)
                    }
                    judgement.findings.append(
                        Finding(
                            .events,
                            line(group) + witnesses(of: group, among: groups, known: known)
                                + (sessionless ? "; the cycle ended no signed-in session" : "")))
                }
            } else if group.log == "Application" {
                judgement.recorded.append(line(group))
            }
        }
        return judgement
    }

    static func matches(
        _ known: KnownError, _ group: Probe.EventGroup, among groups: [Probe.EventGroup], endedASession: Bool
    ) -> Bool {
        guard provider(known.provider) == provider(group.provider), known.id == group.id,
            endedASession || !known.atASessionsEnd
        else { return false }
        let first = group.properties.first ?? ""
        if let subjects = known.subjects, !subjects.contains(where: { matches($0, first) }) {
            return false
        }
        let second = group.properties.dropFirst().first ?? ""
        if let seconds = known.seconds, !seconds.contains(where: { matches($0, second) }) {
            return false
        }
        guard let witness = known.witness else { return true }
        let said = groups.filter { provider($0.provider) == provider(witness.provider) && $0.id == witness.id }
        return !said.isEmpty && said.allSatisfy { $0.properties.first == witness.subject }
    }

    static func matches(_ subject: KnownError.Subject, _ first: String) -> Bool {
        switch subject {
        case .named(let name):
            first.caseInsensitiveCompare(name) == .orderedSame
        case .publisher(let id):
            packageFamily(ofServer: first)?.lowercased().hasSuffix("_" + id.lowercased()) == true
        case .guid:
            first.count == 38 && first.hasPrefix("{") && first.hasSuffix("}")
                && UUID(uuidString: String(first.dropFirst().dropLast())) != nil
        case .perUser:
            first.lastIndex(of: "_").map { underscore in
                let luid = first[first.index(after: underscore)...]
                return underscore != first.startIndex && !luid.isEmpty && luid.allSatisfy(\.isHexDigit)
            } == true
        }
    }

    // What the witnesses of a known error of the event's provider and id said, as it did not match.
    static func witnesses(of group: Probe.EventGroup, among groups: [Probe.EventGroup], known: [KnownError]) -> String {
        let named = known.compactMap { known in
            provider(known.provider) == provider(group.provider) && known.id == group.id ? known.witness : nil
        }
        let said = named.map { witness in
            let words = groups.filter { provider($0.provider) == provider(witness.provider) && $0.id == witness.id }
                .map { $0.properties.first ?? "" }
            return words.isEmpty
                ? "no \(witness.provider) \(witness.id)"
                : "\(witness.provider) \(witness.id) says \(words.joined(separator: " and "))"
        }
        return said.isEmpty ? "" : "; " + said.joined(separator: "; ")
    }

    // MARK: - Updates

    // An image of the ISO's install.wim or install.esd, with its EditionId.
    public struct WindowsImage: Codable, Hashable, Sendable {
        public var index: Int
        public var name: String
        public var edition: String

        public init(index: Int, name: String, edition: String) {
            self.index = index
            self.name = name
            self.edition = edition
        }
    }

    public struct NoImage: Error, Hashable, CustomStringConvertible {
        public var edition: String
        public var images: [WindowsImage]

        public init(edition: String, images: [WindowsImage]) {
            self.edition = edition
            self.images = images
        }

        public var description: String {
            "the ISO has no image of edition \(edition.isEmpty ? "unread" : edition), only "
                + images.map { "\($0.name) (\($0.edition))" }.joined(separator: ", ")
        }
    }

    // The image of the EditionID Windows runs, which an upgrade that keeps apps and files needs; with several images
    // and /Quiet, Setup needs /ImageIndex (0xC1900215 otherwise).
    public static func imageIndex(in images: [WindowsImage], edition: String) throws -> Int {
        guard !edition.isEmpty,
            let image = images.first(where: { $0.edition.caseInsensitiveCompare(edition) == .orderedSame })
        else {
            throw NoImage(edition: edition, images: images)
        }
        return image.index
    }

    // What setup.exe's exit code says, as Microsoft's upgrade resolution procedures list them.
    public enum SetupResult: Hashable, Sendable, CustomStringConvertible {
        case proceeds
        // Windows will not upgrade on this machine (ADR-0118 point 9).
        case refused(code: UInt32, reason: String)
        case failed(code: UInt32, reason: String)

        public init(code: UInt32) {
            switch code {
            case 0xC190_0210: self = .proceeds
            case 0xC190_0200: self = .refused(code: code, reason: "the machine is not eligible")
            case 0xC190_0204:
                self = .refused(code: code, reason: "the upgrade that keeps apps and files is not offered")
            case 0xC190_020E: self = .failed(code: code, reason: "not enough free space")
            case 0xC190_0208: self = .failed(code: code, reason: "an incompatible app")
            case 0xC190_0215: self = .failed(code: code, reason: "no install image matches")
            case 0xC190_0107: self = .failed(code: code, reason: "a cleanup from an earlier attempt is pending")
            case 0xC190_0216: self = .failed(code: code, reason: "a rollback is pending")
            case 0xC190_0101: self = .failed(code: code, reason: "Setup rolled back")
            default: self = .failed(code: code, reason: "an unlisted code")
            }
        }

        // As the wrapper writes it: `'{0:X8}' -f $p.ExitCode`.
        public init?(hex: String) {
            let digits = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            guard
                let code = UInt32(digits.lowercased().hasPrefix("0x") ? String(digits.dropFirst(2)) : digits, radix: 16)
            else { return nil }
            self.init(code: code)
        }

        // Severity error, 0x8 to 0xF in the first of 8 digits; a success or a restart to come is not one.
        public static func isError(hex: String?) -> Bool {
            guard let digits = hex?.trimmingCharacters(in: .whitespacesAndNewlines), digits.count == 8,
                digits.allSatisfy(\.isHexDigit), let code = UInt32(digits, radix: 16)
            else { return false }
            return code & 0x8000_0000 != 0
        }

        public var code: UInt32 {
            switch self {
            case .proceeds: 0xC190_0210
            case .refused(let code, _), .failed(let code, _): code
            }
        }

        public var description: String {
            switch self {
            case .proceeds: "\(ReleaseSoakPlan.hex(code)): no compatibility issue"
            case .refused(_, let reason): "\(ReleaseSoakPlan.hex(code)): refused, \(reason)"
            case .failed(_, let reason): "\(ReleaseSoakPlan.hex(code)): \(reason)"
            }
        }
    }

    // What the upgrade's wait reads in the guest, "$u $b $c": Test-Path of the /PostOOBE and /PostRollback markers and
    // the wrapper's code.
    public struct UpgradeMarkers: Hashable, Sendable {
        public var upgraded: Bool
        public var rolledBack: Bool
        public var code: String?

        public init(_ text: String) {
            let parts = text.split(separator: " ").map(String.init)
            upgraded = parts.first == "True"
            rolledBack = parts.dropFirst().first == "True"
            code = parts.dropFirst(2).first
        }

        public var ended: Bool {
            upgraded || rolledBack || SetupResult.isError(hex: code)
        }
    }

    // `markers` is nil when OSMates turned the machine off.
    public static func upgradeOutcome(_ markers: UpgradeMarkers?, done: Bool) -> UpdateResult.Outcome {
        guard done else { return .timedOut }
        guard let markers else { return .failed }
        if markers.rolledBack { return .rolledBack }
        return markers.upgraded ? .upgraded : .failed
    }

    // One look of an update's wait. A machine in a final state, stopped as when its worker was force-quit as much as
    // failed, ends the wait without a read of its guest; a machine the daemon did not list is still read.
    public enum UpdateLook: Hashable, Sendable {
        case off, ended, going

        public var endsTheWait: Bool { self != .going }
    }

    public static func looksAtTheUpdate(_ state: VirtualMachineState?, guestEnded: () -> Bool) -> UpdateLook {
        if state?.isFinal == true { return .off }
        return guestEnded() ? .ended : .going
    }

    // How far an update came: the ISO in the guest, Setup's scan passed, the upgrade or the staged update under way.
    public enum UpdateStep: String, Codable, Hashable, Sendable {
        case copied, scanned, started
    }

    public struct UpdateResult: Codable, Hashable, Sendable {
        public enum Outcome: String, Codable, Hashable, Sendable {
            case upgraded, installed, refused, failed, rolledBack, timedOut
        }

        public var outcome: Outcome
        public var code: String?
        public var minutes: Double?
        public var restarts: Int?
        public var buildBefore: String?
        public var buildAfter: String?
        // EditionID, which the feature update must keep.
        public var editionBefore: String?
        public var editionAfter: String?
        // What the clone's disk grew on the Mac, and C: lost in the guest.
        public var growth: Int64?
        public var guestUsed: Int64?
        public var detail: String?

        public init(
            outcome: Outcome, code: String? = nil, minutes: Double? = nil, restarts: Int? = nil,
            buildBefore: String? = nil, buildAfter: String? = nil, editionBefore: String? = nil,
            editionAfter: String? = nil, growth: Int64? = nil, guestUsed: Int64? = nil, detail: String? = nil
        ) {
            self.outcome = outcome
            self.code = code
            self.minutes = minutes
            self.restarts = restarts
            self.buildBefore = buildBefore
            self.buildAfter = buildAfter
            self.editionBefore = editionBefore
            self.editionAfter = editionAfter
            self.growth = growth
            self.guestUsed = guestUsed
            self.detail = detail
        }
    }

    // MARK: - The end

    public static func auditFindings(start: [AuditProblem], end: [AuditProblem]) -> [Finding] {
        let known = Set(start.map { "\($0.kind.rawValue) \($0.file) \($0.line ?? 0)" })
        return end.filter { !known.contains("\($0.kind.rawValue) \($0.file) \($0.line ?? 0)") }.map {
            Finding(.audit, $0.description)
        }
    }

    // MARK: - Sleep, times and the host

    // The suspending clock stands still while the Mac sleeps and the continuous one does not.
    public static func slept(continuous: Duration, suspending: Duration) -> (awake: Double, slept: Double) {
        let awake = Double(suspending.components.seconds) + Double(suspending.components.attoseconds) / 1e18
        let all = Double(continuous.components.seconds) + Double(continuous.components.attoseconds) / 1e18
        return (awake, max(0, all - awake))
    }

    public struct Percentiles: Codable, Hashable, Sendable {
        public var p50: Double
        public var p95: Double
        public var max: Double

        public init(p50: Double, p95: Double, max: Double) {
            self.p50 = p50
            self.p95 = p95
            self.max = max
        }
    }

    // Nearest rank.
    public static func percentiles(of values: [Double]) -> Percentiles? {
        let sorted = values.sorted()
        guard let last = sorted.last else { return nil }
        func rank(_ fraction: Double) -> Double {
            sorted[Swift.max(0, Int((fraction * Double(sorted.count)).rounded(.up)) - 1)]
        }
        return Percentiles(p50: rank(0.5), p95: rank(0.95), max: last)
    }

    // "Apple M4 Pro" as apple-m4-pro, the record's file name.
    public static func chipSlug(_ brand: String) -> String {
        var slug = ""
        for character in brand.lowercased() {
            if character.isASCII, character.isLetter || character.isNumber {
                slug.append(character)
            } else if !slug.isEmpty, slug.last != "-" {
                slug.append("-")
            }
        }
        while slug.last == "-" { slug.removeLast() }
        return slug
    }
}

// MARK: - Cycles, checkpoints, reports and records

extension ReleaseSoakPlan {
    public enum Build: String, Codable, Hashable, Sendable {
        // The tree's Release build, which gates a release.
        case release
        // A published release on another Mac, which documents its chip.
        case installed
    }

    public struct Cycle: Codable, Hashable, Sendable {
        public var phase: String
        public var index: Int
        public var kind: Kind
        public var started: Date
        // Seconds the Mac was awake from the request to each mark.
        public var bootManager: Double?
        public var agent: Double?
        public var loginScreen: Double?
        public var awake: Double
        public var slept: Double
        public var load: Double?
        public var swapUsed: UInt64?
        public var free: Int64?
        public var thermal: String?
        public var signedIn: Bool
        public var resumed: Bool
        // The worker, its footprint and its lifetime peak after the boot, from `vm info --json` (ADR-0149).
        public var worker: Int32?
        public var footprint: UInt64?
        public var footprintPeak: UInt64?
        public var findings: [Finding]
        public var notes: [String]

        public init(phase: String, index: Int, kind: Kind, started: Date, resumed: Bool = false) {
            self.phase = phase
            self.index = index
            self.kind = kind
            self.started = started
            awake = 0
            slept = 0
            signedIn = false
            self.resumed = resumed
            findings = []
            notes = []
        }
    }

    public struct PhaseSummary: Codable, Hashable, Sendable {
        public var id: String
        public var cycles: Int
        public var failures: Int
        // Awake seconds from each boot's request to its agent.
        public var agent: Percentiles?
        public var slept: Double
        // Reported, not judged; growth only in a restart phase, over the cycles on its first worker (ADR-0149).
        public var footprintPeak: UInt64?
        public var workerGrowth: Int64?

        public init(
            id: String, cycles: Int, failures: Int, agent: Percentiles?, slept: Double, footprintPeak: UInt64? = nil,
            workerGrowth: Int64? = nil
        ) {
            self.id = id
            self.cycles = cycles
            self.failures = failures
            self.agent = agent
            self.slept = slept
            self.footprintPeak = footprintPeak
            self.workerGrowth = workerGrowth
        }
    }

    // A cycle with a sleep counts with its awake time.
    public static func summaries(of cycles: [Cycle], in phases: [Phase]) -> [PhaseSummary] {
        phases.map { phase in
            let mine = cycles.filter { $0.phase == phase.id }
            // A recovery's new worker starts its own growth, which the phase leaves out.
            let read = mine.compactMap { cycle in
                cycle.worker.flatMap { worker in cycle.footprint.map { (worker: worker, footprint: $0) } }
            }
            let kept = read.prefix { $0.worker == read.first?.worker }.map(\.footprint)
            let growth = kept.first.flatMap { first in kept.last.map { Int64(clamping: $0) - Int64(clamping: first) } }
            return PhaseSummary(
                id: phase.id, cycles: mine.count, failures: mine.count { !$0.findings.isEmpty },
                agent: percentiles(of: mine.compactMap(\.agent)), slept: mine.reduce(0) { $0 + $1.slept },
                footprintPeak: mine.compactMap(\.footprintPeak).max(),
                workerGrowth: phase.kind == .restarts ? growth : nil)
        }
    }

    public struct Resume: Codable, Hashable, Sendable {
        public enum Cause: String, Codable, Hashable, Sendable {
            // The test process ended within one boot of the Mac: a time limit, a kill or a crash.
            case processEnded
            // The Mac restarted under the run, which only the week's soak goes on after (ADR-0211).
            case hostRestarted
        }

        public var phase: String
        public var cycle: Int
        public var cause: Cause
        public var at: Date

        public init(phase: String, cycle: Int, cause: Cause, at: Date) {
            self.phase = phase
            self.cycle = cycle
            self.cause = cause
            self.at = at
        }
    }

    public struct Host: Codable, Hashable, Sendable {
        public var chip: String
        public var model: String
        public var cores: Int
        public var memory: UInt64
        public var macOS: String
        // The person's, which the record leaves out.
        public var name: String
        public var user: String

        public init(chip: String, model: String, cores: Int, memory: UInt64, macOS: String, name: String, user: String)
        {
            self.chip = chip
            self.model = model
            self.cores = cores
            self.memory = memory
            self.macOS = macOS
            self.name = name
            self.user = user
        }
    }

    public struct DaemonRestarts: Codable, Hashable, Sendable {
        public var planned: Int
        public var unplanned: Int

        public init(planned: Int = 0, unplanned: Int = 0) {
            self.planned = planned
            self.unplanned = unplanned
        }
    }

    public struct Abandoned: Codable, Hashable, Sendable {
        public var run: String
        public var findings: [Finding]

        public init(run: String, findings: [Finding]) {
            self.run = run
            self.findings = findings
        }
    }

    // The activation file the official app's run imported, OSMATES_SOAK_OFFLINE_FILE (ADR-0212 point 19).
    public struct Activation: Codable, Hashable, Sendable {
        public var path: String
        public var sha256: String

        public init(path: String, sha256: String) {
            self.path = path
            self.sha256 = sha256
        }

        var shown: String {
            "\(URL(filePath: path).lastPathComponent) \(sha256.prefix(12))"
        }
    }

    public struct Report: Codable, Hashable, Sendable {
        public enum Result: String, Codable, Hashable, Sendable {
            case passed, failed
            // The host's room or a hold for it stopped the run, which is no failure of the engine.
            case interrupted
            // Another commit's run, or the Mac restarted under it.
            case abandoned
        }

        public var run: String
        public var version: String
        public var commit: String
        public var clean: Bool
        public var build: Build
        public var app: String
        public var folder: String
        public var host: Host
        public var machine: String
        public var base: String
        public var iso: WindowsBaseManifest.Media
        public var activation: Activation?
        public var guestMemory: UInt64
        // The worker's memory budget, from the first boot's reading (ADR-0149).
        public var memoryBudget: UInt64?
        public var selection: [Phase]
        public var hypervisorLimits: String?
        public var windowsBefore: String?
        public var windowsAfter: String?
        public var started: Date
        public var ended: Date?
        public var cycles: [Cycle]
        public var featureUpdate: UpdateResult?
        public var cumulativeUpdate: UpdateResult?
        // The displays phase's sizes, each beside its window's (ADR-0245).
        public var displaySizes: [DisplaySizeCheck.Pair]
        public var daemonRestarts: DaemonRestarts
        public var resumes: [Resume]
        public var abandoned: [Abandoned]
        // The run's own: the end checks, a cycle that ended it, an interruption, a run abandoned under it.
        public var findings: [Finding]
        public var notRun: Int
        public var interrupted: String?
        public var wasAbandoned: Bool
        public var phases: [PhaseSummary]
        public var result: Result?

        public init(
            run: String, version: String, commit: String, clean: Bool, build: Build, app: String, folder: String,
            host: Host, machine: String, base: String, iso: WindowsBaseManifest.Media, selection: [Phase],
            started: Date
        ) {
            self.run = run
            self.version = version
            self.commit = commit
            self.clean = clean
            self.build = build
            self.app = app
            self.folder = folder
            self.host = host
            self.machine = machine
            self.base = base
            self.iso = iso
            guestMemory = ReleaseSoakPlan.guestMemory
            self.selection = selection
            self.started = started
            cycles = []
            displaySizes = []
            daemonRestarts = DaemonRestarts()
            resumes = []
            abandoned = []
            findings = []
            notRun = 0
            wasAbandoned = false
            phases = []
        }

        public var partial: Bool { ReleaseSoakPlan.isPartial(selection) }

        public var allFindings: [Finding] {
            cycles.flatMap(\.findings) + findings
        }

        public var outcome: Result {
            if wasAbandoned { return .abandoned }
            if interrupted != nil { return .interrupted }
            return allFindings.isEmpty && notRun == 0 && ended != nil ? .passed : .failed
        }

        public mutating func conclude(at date: Date) {
            ended = date
            phases = ReleaseSoakPlan.summaries(of: cycles, in: selection)
            result = outcome
        }

        public var peakLoad: Double? {
            cycles.compactMap(\.load).max()
        }

        public func encoded() throws -> Data {
            try ReleaseSoakPlan.encoder.encode(self)
        }
    }

    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    public static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    // What `scripts/release/release-soak.sh record` commits to docs/soak/<version>/<chip>.json, and release.sh reads: no
    // account, Mac or user names, and a path in the home folder starts at ~.
    public struct Record: Codable, Hashable, Sendable {
        public var version: String
        public var commit: String
        public var build: Build
        public var result: Report.Result
        public var partial: Bool
        public var clean: Bool
        public var chip: String
        // The file name `record` gives it.
        public var chipSlug: String
        public var model: String
        public var cores: Int
        public var memory: UInt64
        public var guestMemory: UInt64
        public var memoryBudget: UInt64?
        public var macOS: String
        public var hypervisorLimits: String?
        public var base: String
        public var iso: WindowsBaseManifest.Media
        public var activation: Activation?
        public var windowsBefore: String?
        public var windowsAfter: String?
        public var started: Date
        public var ended: Date?
        public var awakeHours: Double
        public var sleptMinutes: Double
        public var phases: [PhaseSummary]
        public var featureUpdate: UpdateResult?
        public var cumulativeUpdate: UpdateResult?
        public var displaySizes: [DisplaySizeCheck.Pair]
        public var daemonRestarts: DaemonRestarts
        public var resumes: [Resume]
        public var peakLoad: Double?
        public var findings: [Finding]

        public init(report: Report) {
            let redactions = [
                ("/Users/\(report.host.user)", "~"), (report.host.user, "<user>"), (report.host.name, "<host>"),
            ].filter { !$0.0.isEmpty && $0.0 != "/Users/" }
            func redacted(_ text: String) -> String {
                redactions.reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1, options: .caseInsensitive) }
            }
            version = report.version
            commit = report.commit
            build = report.build
            result = report.result ?? report.outcome
            partial = report.partial
            clean = report.clean
            chip = report.host.chip
            chipSlug = ReleaseSoakPlan.chipSlug(report.host.chip)
            model = report.host.model
            cores = report.host.cores
            memory = report.host.memory
            guestMemory = report.guestMemory
            memoryBudget = report.memoryBudget
            macOS = report.host.macOS
            hypervisorLimits = report.hypervisorLimits
            base = report.base
            iso = report.iso
            // The account page names the file after this Mac's machine ID.
            activation = report.activation.map {
                Activation(
                    path: redacted($0.path).replacing(
                        /osmates-offline-[0-9A-Fa-f]{12}/, with: "osmates-offline-<machine>"),
                    sha256: $0.sha256)
            }
            windowsBefore = report.windowsBefore
            windowsAfter = report.windowsAfter
            started = report.started
            ended = report.ended
            awakeHours = report.cycles.reduce(0) { $0 + $1.awake } / 3600
            sleptMinutes = report.cycles.reduce(0) { $0 + $1.slept } / 60
            phases =
                report.phases.isEmpty
                ? ReleaseSoakPlan.summaries(of: report.cycles, in: report.selection) : report.phases
            featureUpdate = report.featureUpdate.map { update in
                var update = update
                update.detail = update.detail.map(redacted)
                return update
            }
            cumulativeUpdate = report.cumulativeUpdate.map { update in
                var update = update
                update.detail = update.detail.map(redacted)
                return update
            }
            displaySizes = report.displaySizes
            daemonRestarts = report.daemonRestarts
            resumes = report.resumes
            peakLoad = report.peakLoad
            findings = report.allFindings.prefix(20).map { Finding($0.check, redacted($0.detail)) }
        }

        // A record that `record` commits: a full pass of a clean tree, of the tree's version.
        public func isRecordable(version tree: String) -> Bool {
            result == .passed && !partial && clean && version == tree
        }

        public func encoded() throws -> Data {
            try ReleaseSoakPlan.encoder.encode(self)
        }
    }

    // Where the run stands: the selection's phase and its cycle, from 1, and whether that cycle ended.
    public struct Position: Codable, Hashable, Sendable {
        public var phase: Int
        public var cycle: Int
        public var done: Bool

        public init(phase: Int, cycle: Int, done: Bool) {
            self.phase = phase
            self.cycle = cycle
            self.done = done
        }
    }

    // Written at each cycle's start and end and after each step of an update, in .build/soak/<run>/checkpoint.json.
    public struct Checkpoint: Codable, Hashable, Sendable {
        public var report: Report
        // kern.bootsessionuuid: a run never resumes across a restart of the Mac.
        public var hostSession: String
        public var position: Position
        public var marker: String?
        public var pendingMarker: String?
        public var events: EventIDs?
        public var bootTime: Int64?
        public var devices: [String]?
        public var uuid: String?
        public var dumps: [String]
        public var memoryDump: Int64?
        public var auditProblems: [AuditProblem]?
        public var daemon: Int32?
        public var daemonRestarts: [String]
        public var crashReports: [String]
        public var restartsCounted: Int
        public var update: UpdateStep?
        // An update's start: the machine's last event, the time, InstallDate as a FILETIME, the disk's private size on
        // the Mac and C:'s free bytes.
        public var mark: UInt64?
        public var updateStarted: Date?
        public var installDate: Int64?
        public var diskBefore: Int64?
        public var guestFreeBefore: Int64?
        public var diagnostics: Int
        public var finished: Bool
        public var written: Date

        public init(report: Report, hostSession: String) {
            self.report = report
            self.hostSession = hostSession
            position = Position(phase: 0, cycle: 0, done: true)
            dumps = []
            daemonRestarts = []
            crashReports = []
            restartsCounted = 0
            diagnostics = 0
            finished = false
            written = report.started
        }

        public func encoded() throws -> Data {
            try ReleaseSoakPlan.encoder.encode(self)
        }
    }

    // What a `make soak` asks for, which a cut run must have asked for too to go on.
    public struct Request: Hashable, Sendable {
        public var commit: String
        public var clean: Bool
        public var selection: [Phase]
        public var build: Build
        public var app: String
        public var iso: WindowsBaseManifest.Media
        // Only for an app with the private package.
        public var activation: Activation?

        public init(
            commit: String, clean: Bool, selection: [Phase], build: Build, app: String, iso: WindowsBaseManifest.Media,
            activation: Activation? = nil
        ) {
            self.commit = commit
            self.clean = clean
            self.selection = selection
            self.build = build
            self.app = app
            self.iso = iso
            self.activation = activation
        }
    }

    // A resumed run has none: its activation file went in when it began.
    public enum Opening: Hashable, Sendable {
        // `osmates account import` with the app's own command line, then `osmates account show` says Pro from it.
        case importsTheActivation(Activation)
        case clonesTheBase
        // Its settings, then its first start, the first probe and the first checkpoint.
        case startsTheClone
    }

    public static func opening(_ asked: Request) -> [Opening] {
        (asked.activation.map { [Opening.importsTheActivation($0)] } ?? []) + [.clonesTheBase, .startsTheClone]
    }

    // Only an activation file gives Pro with an end date on a Mac signed out of its account (ADR-0212).
    public static func judgeActivation(_ account: AccountStatus, _ entitlement: Entitlement, at now: Date) -> String? {
        switch account.availability {
        case .notInThisBuild: return "the app has no account"
        case .signedIn: return "this Mac is signed in to its account"
        case .signedOut: break
        }
        guard entitlement.edition == .pro, entitlement.basis == .account, entitlement.lapse == nil,
            account.activatedUntil(entitlement, at: now) != nil
        else { return "osmatesd decides \(entitlement)" }
        return nil
    }

    // The cut run's clone in the library.
    public enum Clone: Hashable, Sendable {
        case kept
        case gone
        case baseGone(String)
    }

    public enum Abandon: Hashable, Sendable, CustomStringConvertible {
        case otherCommit(String)
        // The Mac restarted under the run, with the panic reports since its last checkpoint.
        case hostRestarted(panics: [String])
        // Another selection, build, app, ISO or activation file.
        case otherRequest(String)
        case cloneGone(String)

        public var description: String {
            switch self {
            case .otherCommit(let commit): "the run soaked \(commit), not this commit"
            case .hostRestarted(let panics) where panics.isEmpty: "the Mac restarted"
            case .hostRestarted(let panics): "the Mac restarted with \(panics.joined(separator: ", "))"
            case .otherRequest(let difference): difference
            case .cloneGone(let what): what
            }
        }
    }

    public enum Resumption: Hashable, Sendable {
        // `redo` the cut cycle, marked resumed; an update in flight is waited for again from `update`.
        case `continue`(phase: Int, cycle: Int, redo: Bool, update: UpdateStep?)
        case abandon(Abandon)
        case finished
    }

    // The same request in the same boot of the Mac goes on with its clone; anything else starts again, and a finished
    // run stays.
    public static func resumption(
        of checkpoint: Checkpoint, asked: Request, hostSession: String, clone: Clone, panics: [String] = []
    ) -> Resumption {
        if checkpoint.finished { return .finished }
        guard checkpoint.hostSession == hostSession else { return .abandon(.hostRestarted(panics: panics)) }
        let report = checkpoint.report
        guard report.commit == asked.commit else { return .abandon(.otherCommit(report.commit)) }
        if let difference = difference(of: report, from: asked) {
            return .abandon(.otherRequest(difference))
        }
        switch clone {
        case .kept: break
        case .gone: return .abandon(.cloneGone("\(report.machine) is gone from the library"))
        case .baseGone(let base): return .abandon(.cloneGone("\(report.machine)'s base \(base) is gone"))
        }
        let position = checkpoint.position
        let selection = report.selection
        guard position.done else {
            let phase = selection.indices.contains(position.phase) ? selection[position.phase] : nil
            let update = phase.map { isUpdate($0.kind) } == true ? checkpoint.update : nil
            return .continue(phase: position.phase, cycle: position.cycle, redo: true, update: update)
        }
        if selection.indices.contains(position.phase), position.cycle < selection[position.phase].count {
            return .continue(phase: position.phase, cycle: position.cycle + 1, redo: false, update: nil)
        }
        return .continue(phase: position.phase + 1, cycle: 1, redo: false, update: nil)
    }

    static func difference(of report: Report, from asked: Request) -> String? {
        func phases(_ selection: [Phase]) -> String {
            isPartial(selection) ? selection.map { "\($0.id):\($0.count)" }.joined(separator: ",") : "every phase"
        }
        if report.selection != asked.selection {
            return "the run soaked \(phases(report.selection)), and this make soak asks for \(phases(asked.selection))"
        }
        if report.build != asked.build || report.app != asked.app {
            return
                "the run soaked the \(report.build.rawValue) build at \(report.app), and this make soak asks for the "
                + "\(asked.build.rawValue) build at \(asked.app)"
        }
        if report.iso != asked.iso {
            return "the run's ISO was \(report.iso.name) \(report.iso.sha256.prefix(12)), and this make soak gives "
                + "\(asked.iso.name) \(asked.iso.sha256.prefix(12))"
        }
        if report.activation != asked.activation {
            return "the run imported \(report.activation?.shown ?? "no activation file"), and this make soak gives "
                + "\(asked.activation?.shown ?? "none")"
        }
        return nil
    }

    // A tree with changes in its code now, or at any start before, makes no record.
    public static func resumed(_ checkpoint: Checkpoint, asked: Request) -> Checkpoint {
        var checkpoint = checkpoint
        checkpoint.report.clean = checkpoint.report.clean && asked.clean
        return checkpoint
    }
}
