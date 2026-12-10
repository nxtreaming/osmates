import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import os

// Protocol 2 (ADR-0032) over a channel to an agent of the app's build (ADR-0040).
public final class GuestAgentClient: GuestAgent {
    public static let protocolVersion = 2

    private let channel: GuestAgentChannel
    // The system the agent named in its hello, whose paths it gives.
    private let system: GuestOperatingSystem
    // The agent keeps one stage a connection, so one stage and its set go at a time.
    private let clipboardTurns = Turns()
    private let stages = Mutex<UInt64>(0)

    private init(channel: GuestAgentChannel, system: GuestOperatingSystem) {
        self.channel = channel
        self.system = system
    }

    // Any agent that answers hello connects; only one that serves this protocol gets a client.
    public static func connect(
        over connection: FileHandle, replyTimeout: Duration = .seconds(30),
        frozenTime: @escaping @Sendable () -> Duration = { .zero }, clock: any Clock<Duration> = SuspendingClock()
    ) async throws -> GuestAgentConnection {
        let channel = try GuestAgentChannel.open(
            over: connection, replyTimeout: replyTimeout, frozenTime: frozenTime, clock: clock)
        do {
            let (identity, servesVersion) = try await channel.hello(version: protocolVersion)
            let agent = servesVersion ? GuestAgentClient(channel: channel, system: identity.system) : nil
            return GuestAgentConnection(identity: identity, agent: agent, updater: channel)
        } catch {
            channel.close(because: .guestAgentUnavailable("The agent did not greet the host."))
            throw error
        }
    }

    public var isConnected: Bool {
        channel.isConnected
    }

    public var lastHeard: SuspendingClock.Instant? {
        channel.lastHeard
    }

    // The answer must name the id sent and a PID the guest can have (ADR-0071).
    public func startProcess(_ request: GuestProcessRequest, id: String, again: Bool) async throws
        -> GuestProcessStart
    {
        let params = StartParams(
            id: id, again: again, argv: request.arguments, env: request.environment, cwd: request.workingDirectory,
            user: request.user, stdin: request.takesInput, timeoutMs: request.timeout.map(Self.milliseconds),
            desktop: request.runsOnDesktop, architecture: request.architecture?.rawValue)
        let started: Started = try await channel.call("process/start", params, timeout: GuestRequest.startDeadline)
        guard started.process == id else {
            throw channel.violation("The agent answered for process \(GuestText.quoted(started.process)), not \(id).")
        }
        guard let pid = UInt32(exactly: started.pid) else {
            throw channel.violation("The agent named a process id \(started.pid).")
        }
        return GuestProcessStart(process: id, pid: pid)
    }

    // What the input took in all lies between the request's first byte and its end; anything else breaks the protocol.
    public func writeInput(
        _ data: Data, at offset: UInt64, closing: Bool, to process: String, waiting wait: Duration
    ) async throws -> UInt64 {
        let params = InputParams(process: process, offset: offset, close: closing, waitMs: Self.milliseconds(wait))
        let input: InputTaken = try await channel.call(
            "process/input", params, data: data, timeout: wait + GuestRequest.waitMargin)
        let (end, overflow) = offset.addingReportingOverflow(UInt64(data.count))
        guard !overflow, (offset...end).contains(input.taken) else {
            throw channel.violation("The agent took \(input.taken) bytes of input sent from \(offset) to \(end).")
        }
        return input.taken
    }

    public func readOutput(
        _ stream: GuestOutputStream, of process: String, at offset: UInt64, length: Int, waiting wait: Duration
    ) async throws -> GuestOutputChunk {
        let params = OutputParams(
            process: process, stream: stream.rawValue, offset: offset, max: length, waitMs: Self.milliseconds(wait))
        let (output, data): (Output, Data) = try await channel.exchange(
            "process/output", params, timeout: wait + GuestRequest.waitMargin)
        guard output.offset == offset, data.count <= length else {
            throw channel.violation("The agent sent output that does not fit its request.")
        }
        return GuestOutputChunk(data: data, offset: offset, isEnd: output.end)
    }

    public func waitForProcess(_ process: String, upTo wait: Duration) async throws -> GuestProcessState {
        let state: ProcessState = try await channel.call(
            "process/wait", WaitParams(process: process, waitMs: Self.milliseconds(wait)),
            timeout: wait + GuestRequest.waitMargin)
        if let signal = state.signal, !GuestProcessLimits.signals.contains(signal) {
            throw channel.violation("The agent named signal \(signal).")
        }
        return GuestProcessState(
            isRunning: state.running, exitCode: state.exitCode, signal: state.signal, timedOut: state.timedOut)
    }

    public func signalProcess(_ process: String, with signal: GuestSignal) async throws {
        let _: Empty = try await channel.call("process/signal", SignalParams(process: process, signal: signal.rawValue))
    }

    public func releaseProcess(_ process: String) async throws {
        let _: Empty = try await channel.call("process/release", ProcessParams(process: process))
    }

    public func read(_ path: String, offset: UInt64, length: Int) async throws -> GuestFileChunk {
        let (chunk, data): (Chunk, Data) = try await channel.exchange(
            "file/read", ReadParams(path: path, offset: offset, length: length))
        // Chunks are put together by their offsets, so only the file's last one may be short.
        guard data.count == length || (chunk.eof && data.count < length) else {
            throw channel.violation("The agent sent a chunk of a file that does not fit its request.")
        }
        return GuestFileChunk(data: data, isEnd: chunk.eof)
    }

    public func write(_ chunk: GuestFileWrite) async throws {
        let params = WriteParams(
            path: chunk.path, offset: chunk.offset, truncate: chunk.truncates, mode: chunk.mode, owner: chunk.owner)
        let _: Empty = try await channel.call("file/write", params, data: chunk.data)
    }

    public func status(ofFile path: String) async throws -> GuestFileStatus {
        try await channel.call("file/stat", PathParams(path: path))
    }

    public func digest(ofFile path: String) async throws -> GuestFileDigest {
        let digest: GuestFileDigest = try await channel.call(
            "file/digest", PathParams(path: path), timeout: GuestRequest.digestDeadline)
        guard digest.sha256.isASCIIHex(count: 64, allowingUppercase: true) else {
            throw channel.violation("The agent sent a digest that is not SHA-256.")
        }
        return digest
    }

    public func flushDisks() async throws {
        let _: Empty = try await channel.call("disk/flush", Empty(), timeout: .seconds(60))
    }

    public func setClock(to date: Date) async throws {
        let interval = date.timeIntervalSince1970
        let seconds = interval.rounded(.down)
        let params = ClockParams(
            seconds: Int64(seconds), nanoseconds: min(UInt32((interval - seconds) * 1e9), 999_999_999))
        let _: Empty = try await channel.call("clock/set", params)
    }

    public func powerOff() async throws {
        let _: Empty = try await channel.call("power/off", Empty())
    }

    public func info() async throws -> GuestInfo {
        let message: InfoMessage = try await channel.call("guest/info", Empty())
        if let root = message.sharesRoot, !SharePaths.isRoot(root) {
            throw channel.violation("The agent named \(GuestText.quoted(root)) as the shares' root.")
        }
        // Checked before any conversion, which a time far off would trap in (ADR-0078).
        var time: Date?
        if let reported = message.time {
            let now = Date.now.timeIntervalSince1970
            guard reported.nanoseconds < 1_000_000_000, abs(Double(reported.seconds) - now) <= Self.longestClockOffset
            else {
                throw channel.violation(
                    "The agent sent a time of \(reported.seconds) s and \(reported.nanoseconds) ns.")
            }
            time = Date(timeIntervalSince1970: Double(reported.seconds) + Double(reported.nanoseconds) / 1e9)
        }
        // The guest's names are cut, not refused: a long host name would otherwise close the connection (ADR-0102).
        let field = { (text: String) in GuestText.cut(text, maximumBytes: GuestInfo.maximumField).text }
        let addresses = message.addresses.compactMap { address in
            Self.canonicalAddress(address.address).map {
                GuestAddress(
                    interface: GuestText.cut(address.interface, maximumBytes: GuestInfo.maximumInterface).text,
                    address: $0)
            }
        }.prefix(GuestInfo.maximumAddresses)
        return GuestInfo(
            hostname: field(message.hostname), operatingSystem: field(message.operatingSystem),
            kernel: field(message.kernel), addresses: Array(addresses), sharesRoot: message.sharesRoot, time: time)
    }

    static let longestClockOffset: Double = 100 * 365.25 * 86_400

    // The host's spelling of an IP literal, so nothing else the agent put in the string is kept.
    private static func canonicalAddress(_ text: String) -> String? {
        IPv4Address(text)?.description ?? IPv6Address(text)?.description
    }

    static let checkTargets = 4
    static let checkLookups = 3
    static let checkTimeouts = Duration.milliseconds(100)...Duration.seconds(10)

    // The agent answers each target in the order asked, and up to three of its own name servers (ADR-0078).
    public func checkNetwork(_ targets: [String], lookup: Bool, timeout: Duration) async throws -> NetworkCheck {
        guard targets.count <= Self.checkTargets, Self.checkTimeouts.contains(timeout) else {
            throw ServiceError.invalidGuestRequest("A network check takes up to 4 targets and 0.1 to 10 seconds.")
        }
        let params = NetworkCheckParams(targets: targets, timeoutMs: Self.milliseconds(timeout), lookup: lookup)
        let reply: NetworkCheckReply = try await channel.call(
            "network/check", params, timeout: timeout * 2 + .seconds(5))
        guard reply.results.map(\.target) == targets else {
            throw channel.violation("The agent answered for other targets than it was asked to connect to.")
        }
        guard reply.lookups.count <= (lookup ? Self.checkLookups : 0) else {
            throw channel.violation("The agent asked \(reply.lookups.count) name servers.")
        }
        var probes: [NetworkProbe] = []
        for result in reply.results {
            guard let outcome = NetworkProbe.Outcome(rawValue: result.outcome) else {
                throw channel.violation("The agent named an outcome \(GuestText.quoted(result.outcome)).")
            }
            probes.append(
                NetworkProbe(
                    target: result.target, outcome: outcome, error: result.error.map(GuestText.escaped)))
        }
        var lookups: [NameLookup] = []
        for lookup in reply.lookups {
            guard let server = Self.canonicalAddress(lookup.server) else {
                throw channel.violation("The agent named a name server \(GuestText.quoted(lookup.server)).")
            }
            guard let outcome = NameLookup.Outcome(rawValue: lookup.outcome) else {
                throw channel.violation("The agent named an outcome \(GuestText.quoted(lookup.outcome)).")
            }
            if let rcode = lookup.rcode, !(0...15).contains(rcode) {
                throw channel.violation("The agent sent a response code \(rcode).")
            }
            lookups.append(NameLookup(server: server, outcome: outcome, rcode: lookup.rcode))
        }
        return NetworkCheck(probes: probes, lookups: lookups)
    }

    // MARK: - Shares (ADR-0082)

    // A mount waits for the guest to let go of the one it replaces.
    public func mountShares(generation: String, names: [String], force: Bool) async throws -> ShareMount {
        let mount: Mount = try await channel.call(
            "share/mount", MountParams(generation: generation, names: names, force: force), timeout: .seconds(30))
        if let root = mount.root, !SharePaths.isRoot(root) {
            throw channel.violation("The agent mounted the shares at \(GuestText.quoted(root)).")
        }
        guard mount.root != nil || !mount.mounted else {
            throw channel.violation("The agent mounted the shares nowhere.")
        }
        return ShareMount(root: mount.root, mounted: mount.mounted, remounted: mount.remounted)
    }

    public func replayShareChanges(_ items: [ShareReplay]) async throws -> ShareReplayResult {
        let params = ReplayParams(
            items: items.map {
                ReplayItem(path: $0.path, seconds: $0.seconds, nanoseconds: $0.nanoseconds, readOnly: $0.readOnly)
            })
        let result: Replayed = try await channel.call("share/replay", params, timeout: .seconds(60))
        // Each count is bounded before they are added, as a guest's could overflow.
        guard (0...items.count).contains(result.replayed), (0...items.count).contains(result.unchanged),
            result.failed.count <= items.count, result.replayed + result.unchanged + result.failed.count <= items.count
        else { throw channel.violation("The agent replayed more changes than it was given.") }
        return ShareReplayResult(
            replayed: result.replayed, unchanged: result.unchanged,
            failed: result.failed.map {
                ShareReplayResult.Failure(path: GuestText.printable($0.path), error: GuestText.printable($0.error))
            },
            fresh: result.fresh)
    }

    // MARK: - Disk growth (ADR-0088)

    // The guest's tools may take minutes, on the guest's clock (ADR-0046).
    public func growDisk(to size: UInt64) async throws -> GuestDiskGrowth {
        let reply: GrowReply = try await channel.call(
            "disk/grow", GrowParams(diskSize: size), timeout: Self.growDeadline)
        guard let result = GuestDiskGrowth.Result(rawValue: reply.result) else {
            throw channel.violation("The agent answered a disk growth with \(GuestText.quoted(reply.result)).")
        }
        return GuestDiskGrowth(
            result: result,
            reason: reply.reason.map { String(GuestText.printable($0).prefix(GuestDiskGrowth.maximumReason)) },
            diskSize: reply.diskSize,
            volume: String(GuestText.printable(reply.volume).prefix(GuestDiskGrowth.maximumVolume)),
            partitionSize: reply.partitionSize, volumeSize: reply.volumeSize, volumeFree: reply.volumeFree,
            spaceAfter: reply.spaceAfter,
            recovery: reply.recovery.map { GuestDiskGrowth.Recovery(size: $0.size, enabled: $0.enabled) })
    }

    static let growDeadline = Duration.seconds(10 * 60)

    // MARK: - Saved memory (ADR-0079)

    static let mostUSBControllers = 32
    static let longestDriverName = 64

    // Addresses as sysfs names PCI devices, drivers as the kernel names them; the host prints both.
    public func usbControllers() async throws -> [GuestUSBController] {
        let reply: USBControllersReply = try await channel.call("usb/controllers", Empty())
        guard reply.controllers.count <= Self.mostUSBControllers else {
            throw channel.violation("The agent named \(reply.controllers.count) USB controllers.")
        }
        for controller in reply.controllers {
            guard controller.address.wholeMatch(of: /[0-9a-f]{4,8}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]/) != nil else {
                throw channel.violation("The agent named a PCI address \(GuestText.quoted(controller.address)).")
            }
            if let driver = controller.driver,
                !(1...Self.longestDriverName).contains(driver.count)
                    || driver.wholeMatch(of: /[A-Za-z0-9_.-]+/) == nil
            {
                throw channel.violation("The agent named a driver \(GuestText.quoted(driver)).")
            }
        }
        return reply.controllers
    }

    // At most 256 entries; an entry with a scan code outside the map, a VK outside 0x01-0xFE, other than one character
    // or a control character is dropped, and a layout not of 8 hex digits, or without a plain Space, is refused
    // (ADR-0115).
    public func keyboardLayout() async throws -> GuestKeyboardLayout {
        let reply: KeyboardLayoutReply
        do {
            reply = try await channel.call("keyboard/layout", Empty())
        } catch {
            // Why no layout came, which a refusal to type leaves out: the agent's answer goes to the log (ADR-0102).
            Self.logger.notice(
                "keyboard/layout failed: \(GuestText.escaped(String(describing: error)), privacy: .public)")
            throw error
        }
        guard reply.keys.count <= GuestKeyboardLayout.maximumEntries else {
            throw channel.violation("The agent named \(reply.keys.count) keys of a keyboard layout.")
        }
        guard
            let layout = GuestKeyboardLayout(
                layout: reply.layout,
                keys: reply.keys.map {
                    GuestKeyboardLayout.Entry(
                        scan: $0.scan, vk: $0.vk, shift: $0.shift, altgr: $0.altgr, text: $0.text, dead: $0.dead)
                })
        else {
            throw channel.violation("The agent named a keyboard layout OSMates does not take.")
        }
        // Which screen's layout it read, for the install-choices step and a person's report (ADR-0115).
        let source = reply.source.flatMap { ["foreground", "default", "system"].contains($0) ? $0 : nil } ?? "-"
        Self.logger.notice(
            "keyboard/layout: \(layout.layout, privacy: .public) from \(source, privacy: .public), \(layout.keys.count) keys"
        )
        return layout
    }

    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "guest-agent")

    // MARK: - Rosetta (ADR-0134)

    // Past the worker's wait before it hands the agent out, so that a slow guest's answer still counts.
    static let rosettaDeadline = Duration.seconds(30)

    public func registerRosetta(again: Bool) async throws -> Bool {
        let reply: RosettaReply = try await channel.call(
            "rosetta/register", RosettaParams(again: again ? true : nil), timeout: Self.rosettaDeadline)
        return reply.byGuest
    }

    // MARK: - Programs' requests (ADR-0131)

    // A call out of shape is a broken or hostile agent: the connection closes.
    public func nextHostCall(waiting wait: Duration) async throws -> GuestHostCall? {
        let wait = min(max(wait, .zero), .seconds(10))
        let reply: HostNextReply = try await channel.call(
            "host/next", HostNextParams(waitMs: Self.milliseconds(wait)), timeout: wait + GuestRequest.waitMargin * 2)
        guard let call = reply.call else { return nil }
        do {
            return try GuestHostCall(
                wireID: call.id, action: call.action, name: call.params?.name, memory: call.params?.memory,
                snapshot: call.params?.snapshot, account: call.caller.account, accountID: call.caller.accountId,
                processID: call.caller.process.pid, image: call.caller.process.image,
                isAdministrator: call.caller.administrator)
        } catch {
            throw channel.violation(error.description)
        }
    }

    public func answerHostCall(_ id: GuestHostCallID, _ answer: GuestHostAnswer) async throws -> Bool {
        let reply: HostAnswered = try await channel.call(
            "host/answer", HostAnswerParams(id: id.rawValue, answer: WireAnswer(answer)))
        return reply.delivered
    }

    public func sendNotice(_ notice: GuestNotice) async throws {
        let _: Empty = try await channel.call("host/notice", HostNoticeParams(notice: WireNotice(notice)))
    }

    // MARK: - Locale (ADR-0125)

    // Only a wrong type, more than 16 languages, a string past its bound, a keyboard type outside 0 to 255, a user that
    // is no account name or more than 8 layouts not set closes the connection; other strings stay the guest's, which
    // surfaces escape and mark (ADR-0102). An agent without the method answers -32601 or -32007.
    public func locale() async throws -> GuestLocaleState {
        let reply: LocaleReply = try await channel.call("locale/get", Empty())
        return try state(of: reply)
    }

    public func setLocale(_ locale: MacOSLocale) async throws -> GuestLocaleSetting {
        let reply: LocaleReply = try await channel.call(
            "locale/set",
            SetLocaleParams(
                timeZone: locale.timeZone, systemLanguage: locale.systemLanguage, languages: locale.languages,
                locale: locale.locale, keyboardLayouts: locale.keyboardLayouts),
            timeout: Self.setLocaleDeadline)
        let state = try state(of: reply)
        let notSet = reply.notSet ?? LocaleReply.NotSet(timeZone: nil, systemLanguage: nil, keyboardLayouts: [])
        try bound(notSet.timeZone, GuestLocaleState.maximumTimeZoneBytes, "a time zone it did not set")
        try bound(notSet.systemLanguage, GuestLocaleState.maximumLanguageBytes, "a system language it did not set")
        guard notSet.keyboardLayouts.count <= MacOSLocale.maximumKeyboards else {
            throw channel.violation("The agent named \(notSet.keyboardLayouts.count) layouts it did not set.")
        }
        for layout in notSet.keyboardLayouts {
            try bound(layout, GuestLocaleState.maximumIDBytes, "a layout it did not set")
        }
        return GuestLocaleSetting(
            state: state,
            notSet: MacOSLocale.NotSet(
                timeZone: notSet.timeZone, systemLanguage: notSet.systemLanguage,
                keyboardLayouts: notSet.keyboardLayouts))
    }

    // MARK: - Credential authority (ADR-0160 point 7)

    // The agent waits up to 60 seconds for an administrator in a macOS guest, and a Linux trust tool takes some.
    static let trustDeadline = Duration.seconds(90)

    public func setTrust(_ request: GuestTrustRequest) async throws -> GuestTrustState {
        let reply: TrustReply
        switch request {
        case .install(let authority, let approve):
            reply = try await channel.call(
                "trust/set", TrustParams(approve: approve ? true : nil), data: authority, timeout: Self.trustDeadline)
        case .remove:
            reply = try await channel.call("trust/set", TrustParams(approve: nil), timeout: Self.trustDeadline)
        }
        switch (request, reply.state) {
        case (.install, "trusted"): return .trusted
        case (.install, "awaitingApproval"): return .awaitingApproval
        case (.remove, "removed"): return .removed
        default:
            throw channel.violation("The agent answered trust/set with \(GuestText.quoted(reply.state)).")
        }
    }

    // MARK: - BitLocker (ADR-0172)

    // WMI answers in seconds; a volume still encrypting can hold a call longer.
    static let bitLockerDeadline = Duration.seconds(60)

    // Codes and counts only, each in Microsoft's range; anything else closes the connection.
    public func bitLocker(_ request: BitLockerRequest) async throws -> BitLockerAnswer {
        switch request {
        case .status:
            let reply: BitLockerStatusReply = try await channel.call(
                "bitlocker/status", Empty(), timeout: Self.bitLockerDeadline)
            return .status(try status(of: reply))
        case .resume:
            let reply: BitLockerStatusReply = try await channel.call(
                "bitlocker/resume", Empty(), timeout: Self.bitLockerDeadline)
            return .status(try status(of: reply))
        case .suspend(let reboots):
            let reply: BitLockerSuspendReply = try await channel.call(
                "bitlocker/suspend", BitLockerSuspendParams(reboots: reboots), timeout: Self.bitLockerDeadline)
            switch (reply.result, reply.reboots, reply.reason) {
            case ("suspended", let count?, nil) where count == reboots:
                return .suspended(reboots: count)
            case ("alreadySuspended", let count?, nil) where BitLockerStatus.suspendCounts.contains(count):
                return .alreadySuspended(reboots: count)
            case ("notNeeded", nil, let reason?):
                guard let reason = BitLockerNotNeeded(rawValue: reason) else {
                    throw channel.violation("The agent named no BitLocker reason it has: \(GuestText.quoted(reason)).")
                }
                return .notNeeded(reason)
            default:
                throw channel.violation("The agent answered bitlocker/suspend with \(GuestText.quoted(reply.result)).")
            }
        }
    }

    // MARK: - Device drivers (ADR-0193)

    // SetupAPI installs a display driver and restarts the device in seconds; an install that waits on Windows' own
    // driver installation can take minutes.
    static let installDriverDeadline = Duration.seconds(5 * 60)

    // Instances of PCI's form, file names and versions only, at most 64; anything else closes the connection.
    public func deviceDrivers(matching id: String) async throws -> [GuestDeviceDriver] {
        let reply: DeviceDriversReply = try await channel.call("device/drivers", DeviceDriversParams(id: id))
        guard reply.devices.count <= GuestDeviceDriver.mostDevices else {
            throw channel.violation("The agent named \(reply.devices.count) devices.")
        }
        for device in reply.devices {
            if let violation = device.violation {
                throw channel.violation("The agent answered device/drivers with \(violation).")
            }
        }
        return reply.devices
    }

    public func installDriver(_ inf: String, on id: String) async throws -> Bool {
        let reply: DeviceInstallReply = try await channel.call(
            "device/install", DeviceInstallParams(inf: inf, id: id), timeout: Self.installDriverDeadline)
        return reply.restart
    }

    // A display driver lets its device go as Direct3D's programs lose it and Windows' desktop draws again, which takes
    // seconds under load.
    static let deviceChangeDeadline = Duration.seconds(60)

    public func stopDevices(matching id: String) async throws -> [String] {
        try await changeDevices("device/stop", id)
    }

    public func startDevices(matching id: String) async throws -> [String] {
        try await changeDevices("device/start", id)
    }

    // Instances of PCI's form, at most 64; anything else closes the connection.
    private func changeDevices(_ method: String, _ id: String) async throws -> [String] {
        let reply: DeviceChangeReply = try await channel.call(
            method, DeviceDriversParams(id: id), timeout: Self.deviceChangeDeadline)
        guard reply.instances.count <= GuestDeviceDriver.mostDevices else {
            throw channel.violation("The agent named \(reply.instances.count) devices.")
        }
        for instance in reply.instances {
            if let violation = GuestDeviceDriver(instance: instance, present: true).violation {
                throw channel.violation("The agent answered \(method) with \(violation).")
            }
        }
        return reply.instances
    }

    private func status(of reply: BitLockerStatusReply) throws -> BitLockerStatus {
        let status = BitLockerStatus(
            present: reply.present, conversion: reply.conversion, protection: reply.protection,
            tpmProtector: reply.tpmProtector, suspendCount: reply.suspendCount)
        if let violation = status.violation {
            throw channel.violation("The agent answered bitlocker/status with \(violation).")
        }
        return reply.present ? status : .absent
    }

    // The agent's own limits, 214 seconds, with room: systemsetup lists and sets the zone, a minute each, the zone may
    // take 10 seconds to read back, languagesetup sets the language within a minute, then the session helper has 12
    // seconds to be there and 12 to answer.
    static let setLocaleDeadline = Duration.seconds(4 * 60)

    private func state(of reply: LocaleReply) throws -> GuestLocaleState {
        try bound(reply.timeZone, GuestLocaleState.maximumTimeZoneBytes, "a time zone")
        if let user = reply.user, !GuestAgentChannel.isAccountName(user) {
            throw channel.violation("The agent named a user that is not 1 to 256 printable characters.")
        }
        if let languages = reply.languages {
            guard languages.count <= GuestLocaleState.maximumLanguages else {
                throw channel.violation("The agent named \(languages.count) languages.")
            }
            for language in languages {
                try bound(language, GuestLocaleState.maximumLanguageBytes, "a language")
            }
        }
        try bound(reply.locale, GuestLocaleState.maximumLocaleBytes, "a locale")
        try bound(reply.inputSource, GuestLocaleState.maximumIDBytes, "an input source")
        try bound(reply.layout, GuestLocaleState.maximumIDBytes, "a keyboard layout")
        if let type = reply.keyboardType, !(0...255).contains(type) {
            throw channel.violation("The agent named keyboard type \(type).")
        }
        return GuestLocaleState(
            timeZone: reply.timeZone, user: reply.user, languages: reply.languages, locale: reply.locale,
            inputSource: reply.inputSource,
            inputSourceKind: reply.inputSourceKind.flatMap(GuestLocaleState.InputSourceKind.init(rawValue:)),
            layout: reply.layout, keyboardType: reply.keyboardType,
            keyboardKind: reply.keyboardKind.flatMap(MacKeyboardKind.init(rawValue:)))
    }

    private func bound(_ text: String?, _ maximum: Int, _ what: String) throws {
        guard let text, text.utf8.count > maximum else { return }
        throw channel.violation("The agent named \(what) of \(text.utf8.count) bytes.")
    }

    public func sessionState() async throws -> GuestSessionState {
        try await sessionState(timeout: nil)
    }

    public func sessionState(within timeout: Duration) async throws -> GuestSessionState {
        try await sessionState(timeout: timeout)
    }

    private func sessionState(timeout: Duration?) async throws -> GuestSessionState {
        let session: Session = try await channel.call("session/state", Empty(), timeout: timeout)
        let isAccessibilityAllowed: Bool?
        switch session.accessibility {
        case nil: isAccessibilityAllowed = nil
        case "allowed": isAccessibilityAllowed = true
        case "notAllowed": isAccessibilityAllowed = false
        case let other?:
            throw channel.violation("The agent reported accessibility \(GuestText.quoted(other)).")
        }
        if session.usableMemory == 0 {
            throw channel.violation("The agent reported no usable memory.")
        }
        return GuestSessionState(
            isGraphical: session.graphical, user: session.user, showsLoginScreen: session.loginScreen,
            isLocked: session.locked, dialogs: session.dialogs.compactMap(GuestDialog.init(rawValue:)),
            utcOffset: session.utcOffset, isAccessibilityAllowed: isAccessibilityAllowed,
            usableMemory: session.usableMemory)
    }

    // The agent's helper gets 10 s to start and the wait plus 5 s to answer (ADR-0145).
    public func loginFocus(waiting wait: Duration) async throws -> LoginFocus {
        let reply: LoginFocusReply = try await channel.call(
            "login/focus", LoginFocusParams(waitMs: Self.milliseconds(wait)),
            timeout: wait + GuestRequest.waitMargin * 2)
        guard let focus = LoginFocus(rawValue: reply.focus) else {
            throw channel.violation("The agent reported login focus \(GuestText.quoted(reply.focus)).")
        }
        return focus
    }

    // MARK: - Clipboard (ADR-0045)

    // The agent holds a watch up to `wait`, and its session helper ten seconds more.
    public func watchClipboard(after sequence: UInt64?, waiting wait: Duration) async throws -> GuestClipboardState {
        let message: ClipboardStateMessage = try await channel.call(
            "clipboard/watch", WatchClipboardParams(after: sequence, waitMs: Self.milliseconds(wait)),
            timeout: wait + GuestRequest.waitMargin * 2)
        guard let origin = ClipboardOrigin(rawValue: message.origin) else {
            throw channel.violation("The agent named an origin \(GuestText.quoted(message.origin)).")
        }
        let state = GuestClipboardState(
            sequence: message.sequence, origin: origin, isConcealed: message.concealed, user: message.user,
            folder: message.folder, text: message.text.map { .init(bytes: $0.bytes, digest: $0.sha256) },
            image: message.image.map { .init(width: $0.width, height: $0.height, digest: $0.sha256) },
            files: message.files.map { .init(count: $0.count, bytes: $0.bytes, digest: $0.digest) })
        do {
            try state.validate()
        } catch {
            throw channel.violation(String(describing: error))
        }
        return state
    }

    public func readClipboard(_ part: ClipboardPart, of state: GuestClipboardState) async throws -> ClipboardContent {
        guard state.fitting().parts.contains(part), let digest = state.digest(of: part) else {
            throw ServiceError.clipboardLeftOut("The guest's clipboard holds no \(part.rawValue) within the limits.")
        }
        let expected: UInt64? =
            switch part {
            case .text: state.text?.bytes
            case .image: state.image.map { UInt64($0.width * $0.height * 4) }
            case .files: nil
            }
        let (data, sha256) = try await readPart(
            part, of: state.sequence, total: expected, limit: UInt64(ClipboardLimits.maximumFileList))
        guard part == .files || sha256 == digest else {
            throw channel.violation("The agent sent a part whose SHA-256 is not the one it named.")
        }
        do {
            switch part {
            case .text:
                guard let text = String(data: data, encoding: .utf8) else {
                    throw ClipboardError.malformed("the text is not UTF-8")
                }
                return ClipboardContent(text: text)
            case .image:
                let width = state.image?.width ?? 0
                let height = state.image?.height ?? 0
                let png = try ClipboardPixels.png(fromBGRA: data, width: width, height: height)
                return ClipboardContent(image: try ClipboardImage(png: png))
            case .files:
                let paths = String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
                guard (1...ClipboardLimits.maximumFiles).contains(paths.count),
                    paths.allSatisfy({ GuestFile.isWindowsPath($0) && !$0.contains("\0") && !$0.contains("\r") })
                else { throw ClipboardError.malformed("the agent listed files that are not absolute Windows paths") }
                return ClipboardContent(files: paths)
            }
        } catch let error as ClipboardError {
            throw channel.violation(error.description)
        }
    }

    // Four chunks at a time, all of one part by its total and SHA-256, which the bytes must have.
    private func readPart(_ part: ClipboardPart, of sequence: UInt64, total expected: UInt64?, limit: UInt64)
        async throws -> (Data, String)
    {
        let chunk = ClipboardLimits.maximumChunk
        let read: @Sendable (Int) async throws -> (ClipboardChunkMessage, Data) = { offset in
            try await self.channel.exchange(
                "clipboard/read",
                ReadClipboardParams(sequence: sequence, part: part.rawValue, offset: UInt64(offset), length: chunk))
        }
        let (first, firstData) = try await read(0)
        guard expected.map({ first.total == $0 }) ?? (first.total <= limit), GuestClipboardState.isDigest(first.sha256),
            firstData.count == min(chunk, Int(first.total))
        else { throw channel.violation("The agent sent a chunk of the clipboard that does not fit its request.") }
        let total = Int(first.total)
        var data = firstData
        data += try await ChunkPipeline.read(from: chunk, to: total, by: chunk) { offset, length in
            let (piece, bytes) = try await read(offset)
            guard piece.total == first.total, piece.sha256 == first.sha256, bytes.count == length else {
                throw self.channel.violation("The agent sent chunks of more than one part.")
            }
            return bytes
        }
        guard Self.sha256(data) == first.sha256 else {
            throw channel.violation("The clipboard's bytes do not have the SHA-256 the agent named.")
        }
        return (data, first.sha256)
    }

    // The image goes as its pixels and, within its limit, a PNG encoded from them; the source's PNG is not copied.
    public func setClipboard(_ content: ClipboardContent, origin: ClipboardOrigin, concealed: Bool) async throws
        -> UInt64
    {
        var staged = Data()
        var params = SetClipboardParams(origin: origin.rawValue, concealed: concealed, files: content.files)
        let append = { (bytes: Data) -> ClipboardRangeParams in
            defer { staged.append(bytes) }
            return ClipboardRangeParams(offset: UInt64(staged.count), length: UInt64(bytes.count))
        }
        do {
            if let text = content.text {
                let bytes = Data(text.utf8)
                guard bytes.count <= ClipboardLimits.maximumText else {
                    throw ClipboardError.textTooLarge(bytes: bytes.count)
                }
                params.text = append(bytes)
            }
            if let image = content.image {
                let (pixels, width, height) = try ClipboardPixels.bgra(fromPNG: image.png)
                let range = append(pixels)
                params.image = ClipboardImageParams(
                    offset: range.offset, length: range.length, width: width, height: height)
                let png = try ClipboardPixels.png(fromBGRA: pixels, width: width, height: height)
                if png.count <= ClipboardLimits.maximumPNG {
                    params.png = append(png)
                }
            }
        } catch let error as ClipboardError {
            switch error {
            case .textTooLarge, .imageTooLarge, .pngTooLarge, .tooManyFiles, .filesTooLarge, .filesNotListed,
                .textOnly, .notAWindowsName:
                throw ServiceError.clipboardLeftOut(error.description)
            case .notOnThisGuest, .notAPNG, .malformed:
                throw ServiceError.invalidGuestRequest(error.description)
            }
        }
        await clipboardTurns.take()
        do {
            if !staged.isEmpty {
                let stage = stages.withLock { stage in
                    stage += 1
                    return stage
                }
                try await stageClipboard(staged, as: stage)
                params.stage = stage
            }
            let set: ClipboardSequence = try await channel.call("clipboard/set", params, timeout: .seconds(60))
            await clipboardTurns.pass()
            return set.sequence
        } catch {
            await clipboardTurns.pass()
            throw error
        }
    }

    private func stageClipboard(_ staged: Data, as stage: UInt64) async throws {
        let total = UInt64(staged.count)
        try await ChunkPipeline.write(staged, by: ClipboardLimits.maximumChunk) { offset, piece in
            let params = WriteClipboardParams(stage: stage, offset: UInt64(offset), total: total)
            let _: Empty = try await self.channel.call("clipboard/write", params, data: piece)
        }
    }

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - The desktop's layout (ADR-0226)

    public func displayLayout() async throws -> DesktopLayout {
        try checked(try await channel.call("display/layout", Empty(), timeout: .seconds(20)))
    }

    // The agent holds a watch up to `wait`, then reads the layout once more.
    public func watchDisplayLayout(after generation: UInt64?, waiting wait: Duration) async throws -> DesktopLayout {
        let params = WatchDisplayLayoutParams(after: generation, waitMs: Self.milliseconds(wait))
        return try checked(
            try await channel.call("display/watch", params, timeout: wait + GuestRequest.waitMargin * 2))
    }

    public func arrangeDisplays(_ places: [DesktopPlace], primary: Int?, units: DesktopLayout.Units) async throws
        -> DesktopLayout
    {
        let params = ArrangeDisplaysParams(units: units, displays: places, primary: primary)
        return try checked(try await channel.call("display/arrange", params, timeout: .seconds(20)))
    }

    // The guest is untrusted: the runner checks each report against the ports before using it; here only its shape.
    private func checked(_ layout: DesktopLayout) throws -> DesktopLayout {
        guard layout.displays.count <= DisplaySpec.counts.upperBound,
            layout.displays.allSatisfy({ DisplaySpec.indices.contains($0.display) })
        else { throw channel.violation("The agent reported a layout of displays the machine can't have.") }
        return layout
    }

    public func setDisplay(_ display: DisplaySpec, on index: Int, mayShowAnotherSize: Bool) async throws
        -> GuestDisplayState
    {
        let params = DisplayParams(
            width: display.width, height: display.height, scale: display.scale, display: index == 0 ? nil : index)
        let shown: DisplayReply = try await channel.call("display/set", params, timeout: .seconds(20))
        let state = GuestDisplayState(width: shown.width, height: shown.height, dpi: shown.dpi, scale: shown.scale)
        guard mayShowAnotherSize ? state.isLinuxMode : state.answers(display) else {
            throw channel.violation(
                "The agent answered display/set with \(shown.width) x \(shown.height) at scale \(shown.scale) and "
                    + "\(shown.dpi) DPI.")
        }
        return state
    }

    // Within this time the agent gives up on Windows' helper after 10 seconds and on macOS' after 16.
    public func dropFiles(_ paths: [String], at point: DisplayPoint) async throws -> DropEffect {
        let dropped: Dropped = try await channel.call(
            "drop/files", DropParams(paths: paths, x: point.x, y: point.y), timeout: .seconds(20))
        return dropped.effect
    }

    // The guest is untrusted: absolute paths of files and folders, not drives or the root, of distinct names ignoring
    // case, as many as a drop takes, in the agent's own system's form. The helper waits a second or two for the drag
    // and a few for it to end, within its 10 in Windows and its 16 in macOS.
    public func takeDraggedFiles(at point: DisplayPoint) async throws -> [GuestDraggedFile] {
        let taken: Taken = try await channel.call(
            "drag/files", TakeParams(x: point.x, y: point.y), timeout: .seconds(20))
        guard taken.files.count <= ClipboardLimits.maximumFiles else {
            throw channel.violation("The agent took \(taken.files.count) dragged files.")
        }
        var names = Set<String>()
        for file in taken.files {
            let name = GuestFile.lastComponent(of: file.path)
            let isPath =
                system == .macOS
                ? file.path.hasPrefix("/")
                : GuestFile.isWindowsPath(file.path) && !name.contains(":")
            guard isPath, !file.path.contains("\0"), !["", ".", ".."].contains(name),
                names.insert(name.lowercased()).inserted, file.count >= 1
            else { throw channel.violation("The agent took a dragged file \(GuestText.quoted(file.path)).") }
        }
        return taken.files.map {
            GuestDraggedFile(path: $0.path, isFolder: $0.folder, count: $0.count, bytes: $0.bytes)
        }
    }

    // The helper shows its window within 2 seconds of the call it serves.
    public func dragWindowReady() async throws {
        let _: Empty = try await channel.call("drag/ready", Empty(), timeout: .seconds(10))
    }

    // MARK: - Accessibility (ADR-0058, ADR-0081, ADR-0146)

    // The agent answers by the request's timeout, and its helper gives up on a stuck provider 2 seconds after it.
    static let accessibilityMargin = Duration.seconds(15)

    public func accessibilityTree(
        _ request: AccessibilityTreeRequest, epoch: UInt64, display: (width: Int, height: Int)?
    ) async throws -> AccessibilityTree {
        let params = TreeParams(
            scope: request.scope.rawValue, ref: request.ref, maxDepth: request.maximumDepth,
            maxElements: request.maximumElements, offscreen: request.includesOffscreen,
            timeoutMs: Self.milliseconds(request.timeout), epoch: Self.hex(epoch))
        let message: TreeMessage = try await channel.call(
            "accessibility/tree", params, timeout: request.timeout + Self.accessibilityMargin)
        do {
            guard let scope = AccessibilityScope(rawValue: message.scope) else {
                throw AccessibilityError.invalidTree("scope \(GuestText.quoted(message.scope))")
            }
            let truncation = try message.truncated.map { name in
                guard let truncation = AccessibilityTruncation(rawValue: name) else {
                    throw AccessibilityError.invalidTree("a cut by \(GuestText.quoted(name))")
                }
                return truncation
            }
            // A desktop that gives no positions, as a Wayland one that does not say where its windows are: no box, and
            // the size shown, which a machine without a display does not have.
            if message.display == nil, message.elements.contains(where: { $0.box != nil }) {
                throw AccessibilityError.invalidTree("a box without a display")
            }
            guard let shown = message.display.map({ ($0.width, $0.height) }) ?? display else {
                throw ServiceError.elementsWithoutAScreen
            }
            let tree = AccessibilityTree(
                displayWidth: shown.0, displayHeight: shown.1, scope: scope,
                elements: try message.elements.map { try $0.element() }, walked: message.walked,
                listed: message.listed, truncation: truncation, elapsed: .milliseconds(message.elapsedMs))
            try tree.validate(against: request)
            return tree
        } catch let error as AccessibilityError {
            throw channel.violation(error.description)
        }
    }

    public func act(_ action: ElementAction, epoch: UInt64) async throws -> ElementActionResult {
        let params = ActParams(
            ref: action.ref, action: action.kind.rawValue, value: action.value,
            timeoutMs: Self.milliseconds(action.timeout), epoch: Self.hex(epoch))
        let message: ActMessage = try await channel.call(
            "accessibility/act", params, timeout: action.timeout + Self.accessibilityMargin)
        do {
            guard let pattern = ElementPattern(rawValue: message.pattern) else {
                throw AccessibilityError.invalidTree("pattern \(GuestText.quoted(message.pattern))")
            }
            guard let effect = ElementActionEffect(rawValue: message.effect) else {
                throw AccessibilityError.invalidTree("an effect \(GuestText.quoted(message.effect))")
            }
            let result = ElementActionResult(
                pattern: pattern, isAnswered: message.answered, effect: effect,
                element: try message.element.map { try $0.element() })
            try result.validate(against: action)
            return result
        } catch let error as AccessibilityError {
            throw channel.violation(error.description)
        }
    }

    private static func hex(_ epoch: UInt64) -> String {
        let digits = String(epoch, radix: 16)
        return String(repeating: "0", count: 16 - digits.count) + digits
    }

    // MARK: - The desktop's windows and apps (ADR-0249)

    // The helper may hold a parked call 2 seconds past `wait`.
    static let longestDesktopWait = Duration.seconds(10)

    public func watchWindows(after generation: UInt64?, waiting wait: Duration) async throws -> GuestWindowList {
        guard (.zero...Self.longestDesktopWait).contains(wait) else {
            throw ServiceError.invalidGuestRequest("A watch of windows waits 10 seconds at most.")
        }
        let list: GuestWindowList = try await channel.call(
            "windows/watch", DesktopWatchParams(after: generation, waitMs: Self.milliseconds(wait)),
            timeout: wait + GuestRequest.waitMargin * 2)
        do {
            try list.validate()
        } catch {
            throw channel.violation(error.description)
        }
        return list
    }

    public func arrangeWindows(_ order: [UInt64]) async throws -> UInt64 {
        guard (1...GuestWindowList.maximumWindows).contains(order.count), !order.contains(0),
            Set(order).count == order.count
        else {
            throw ServiceError.invalidGuestRequest("An arrangement takes 1 to 128 different windows.")
        }
        let arranged: Arranged = try await channel.call("windows/arrange", ArrangeParams(order: order))
        return arranged.generation
    }

    public func act(on window: UInt64, _ action: GuestWindowAction) async throws -> GuestWindowActResult {
        let params: WindowActParams
        switch action {
        case .focus: params = WindowActParams(handle: window, action: "focus", outer: nil)
        case .place(let outer): params = WindowActParams(handle: window, action: "place", outer: outer)
        case .minimize: params = WindowActParams(handle: window, action: "minimize", outer: nil)
        case .restore: params = WindowActParams(handle: window, action: "restore", outer: nil)
        case .maximize: params = WindowActParams(handle: window, action: "maximize", outer: nil)
        case .close: params = WindowActParams(handle: window, action: "close", outer: nil)
        }
        let coordinates = GuestWindowList.coordinates
        guard window != 0,
            params.outer.map({
                [$0.left, $0.top, $0.right, $0.bottom].allSatisfy(coordinates.contains) && $0.width > 0
                    && $0.height > 0
            }) ?? true
        else {
            throw ServiceError.invalidGuestRequest("A window's action takes a window and a frame on the screen.")
        }
        return try await channel.call("windows/act", params)
    }

    public func listApps(after digest: String?, waiting wait: Duration) async throws -> GuestAppList {
        guard (.zero...Self.longestDesktopWait).contains(wait), digest.map(GuestAppList.isHash) ?? true else {
            throw ServiceError.invalidGuestRequest("A list of apps waits 10 seconds at most, after a digest.")
        }
        let list: GuestAppList = try await channel.call(
            "apps/list", AppsListParams(after: digest, waitMs: Self.milliseconds(wait)),
            timeout: wait + GuestRequest.waitMargin * 2)
        do {
            try list.validate()
        } catch {
            throw channel.violation(error.description)
        }
        return list
    }

    // The pixels come beside the answer, as a file's bytes do.
    public func icon(ofApp id: String) async throws -> GuestAppIcon {
        guard GuestApp.isID(id) else {
            throw ServiceError.invalidGuestRequest("An app's id is 1 to 512 UTF-16 units.")
        }
        let (answer, pixels): (IconAnswer, Data) = try await channel.exchange(
            "apps/icon", AppIconParams(id: id, size: GuestAppIcon.side))
        let icon = GuestAppIcon(width: answer.width, height: answer.height, hash: answer.icon, pixels: pixels)
        do {
            try icon.validate()
        } catch {
            throw channel.violation(error.description)
        }
        return icon
    }

    public func openApp(_ id: String) async throws {
        guard GuestApp.isID(id) else {
            throw ServiceError.invalidGuestRequest("An app's id is 1 to 512 UTF-16 units.")
        }
        let _: Empty = try await channel.call("apps/open", AppIDParams(id: id))
    }

    // MARK: - Tunnels (ADR-0084)

    // How long a send, which the agent answers at once, and a close may take to answer.
    static let tunnelCallDeadline = Duration.seconds(10)

    // The answer names the id sent and an address the request allows: the target, or a loopback address for localhost.
    public func openTunnel(_ request: GuestTunnelRequest) async throws -> IPAddress {
        guard GuestTunnelRequest.isID(request.id), request.port > 0,
            GuestTunnelLimits.connectTimeouts.contains(request.timeout)
        else {
            throw ServiceError.invalidGuestRequest(
                "A tunnel takes an id of 16 hexadecimal digits, a port and 0.1 to 10 seconds to connect.")
        }
        let params = TunnelOpenParams(
            id: request.id, again: request.again, transport: request.transport.rawValue,
            address: request.target.description, port: request.port, timeoutMs: Self.milliseconds(request.timeout))
        let opened: TunnelOpened = try await channel.call(
            "tunnel/open", params, timeout: request.timeout * 2 + GuestRequest.waitMargin)
        guard opened.tunnel == request.id else {
            throw channel.violation(
                "The agent answered for tunnel \(GuestText.quoted(opened.tunnel)), not \(request.id).")
        }
        guard let address = IPAddress(opened.address), Self.allows(address, for: request) else {
            throw channel.violation(
                "The agent connected tunnel \(request.id) to \(GuestText.quoted(opened.address)), not to "
                    + "\(request.target).")
        }
        return address
    }

    private static func allows(_ address: IPAddress, for request: GuestTunnelRequest) -> Bool {
        switch request.target {
        case .localhost where request.transport == .udp: address == .ipv4(IPv4Address(0x7F00_0001))
        case .localhost: address == .ipv4(IPv4Address(0x7F00_0001)) || address == .ipv6(.loopback)
        case .address(let target): address == target
        }
    }

    // What the agent took in all lies between the request's first byte and its end.
    public func sendTunnel(_ data: Data, at offset: UInt64, closing: Bool, to tunnel: String) async throws
        -> GuestTunnelTaken
    {
        guard data.count <= GuestTunnelLimits.maximumChunk else {
            throw ServiceError.invalidGuestRequest(
                "A tunnel takes at most \(GuestTunnelLimits.maximumChunk) bytes a send.")
        }
        let sent: TunnelTaken = try await channel.call(
            "tunnel/send", TunnelSendParams(tunnel: tunnel, offset: offset, close: closing), data: data,
            timeout: Self.tunnelCallDeadline)
        let (end, overflow) = offset.addingReportingOverflow(UInt64(data.count))
        guard !overflow, (offset...end).contains(sent.taken) else {
            throw channel.violation("The agent took \(sent.taken) bytes of a tunnel sent from \(offset) to \(end).")
        }
        guard (0...GuestTunnelLimits.maximumQueued).contains(sent.room) else {
            throw channel.violation("The agent reported room for \(sent.room) bytes in a tunnel's queue.")
        }
        return GuestTunnelTaken(taken: sent.taken, room: sent.room)
    }

    public func readTunnel(
        _ tunnel: String, _ transport: ForwardTransport, at offset: UInt64, length: Int, waiting wait: Duration,
        room: Bool
    ) async throws -> GuestTunnelChunk {
        guard (1...GuestTunnelLimits.maximumChunk).contains(length), wait <= GuestTunnelLimits.maximumWait else {
            throw ServiceError.invalidGuestRequest("A tunnel's read takes up to 512 KiB and waits up to 10 seconds.")
        }
        let params = TunnelReadParams(
            tunnel: tunnel, offset: offset, max: length, waitMs: Self.milliseconds(wait), room: room)
        let (read, data): (TunnelRead, Data) = try await channel.exchange(
            "tunnel/read", params, timeout: wait + GuestRequest.waitMargin)
        guard read.offset == offset, data.count <= length else {
            throw channel.violation("The agent sent bytes of a tunnel that do not fit its request.")
        }
        guard (0...GuestTunnelLimits.maximumQueued).contains(read.room) else {
            throw channel.violation("The agent reported room for \(read.room) bytes in a tunnel's queue.")
        }
        guard transport == .tcp || GuestTunnelFrames.split(data) != nil else {
            throw channel.violation("The agent sent a datagram cut short or longer than 65,507 bytes.")
        }
        // The count a worker adds up; only a UDP tunnel drops datagrams.
        let dropped = read.dropped ?? 0
        guard dropped == 0 || transport == .udp, dropped <= UInt64(Int.max) else {
            throw channel.violation(
                "The agent reported \(dropped) datagrams dropped from a \(transport.rawValue) tunnel.")
        }
        var end: GuestTunnelEnd?
        switch read.end {
        case nil: end = nil
        case "eof": end = .eof
        case "reset": end = .reset
        case "refused": end = .refused
        case "failed": end = .failed(GuestText.capped(GuestText.escaped(read.error ?? "it failed")))
        case let other?: throw channel.violation("The agent ended a tunnel with \(GuestText.quoted(other)).")
        }
        return GuestTunnelChunk(
            data: data, offset: offset, taken: read.taken, room: read.room, end: end, dropped: dropped)
    }

    public func closeTunnel(_ tunnel: String, reset: Bool) async throws {
        let _: Empty = try await channel.call(
            "tunnel/close", TunnelCloseParams(tunnel: tunnel, reset: reset), timeout: Self.tunnelCallDeadline)
    }

    private static func milliseconds(_ duration: Duration) -> Int64 {
        let (seconds, attoseconds) = duration.components
        return max(0, seconds * 1000 + attoseconds / 1_000_000_000_000_000)
    }
}

// MARK: - Messages

private struct DesktopWatchParams: Encodable {
    let after: UInt64?
    let waitMs: Int64
}

private struct ArrangeParams: Encodable {
    let order: [UInt64]
}

private struct Arranged: Decodable {
    let generation: UInt64
}

private struct WindowActParams: Encodable {
    let handle: UInt64
    let action: String
    let outer: GuestWindowList.Frame?
}

private struct AppsListParams: Encodable {
    let after: String?
    let waitMs: Int64
}

private struct AppIconParams: Encodable {
    let id: String
    let size: Int
}

private struct IconAnswer: Decodable {
    let width: Int
    let height: Int
    let icon: String
}

private struct AppIDParams: Encodable {
    let id: String
}

private struct TunnelOpenParams: Encodable {
    let id: String
    let again: Bool
    let transport: String
    let address: String
    let port: UInt16
    let timeoutMs: Int64
}

private struct TunnelOpened: Decodable {
    let tunnel: String
    let address: String
}

private struct TunnelSendParams: Encodable {
    let tunnel: String
    let offset: UInt64
    let close: Bool
}

private struct TunnelTaken: Decodable {
    let taken: UInt64
    let room: Int
}

private struct TunnelReadParams: Encodable {
    let tunnel: String
    let offset: UInt64
    let max: Int
    let waitMs: Int64
    let room: Bool
}

private struct TunnelRead: Decodable {
    let offset: UInt64
    let taken: UInt64
    let room: Int
    let end: String?
    let error: String?
    let dropped: UInt64?
}

private struct TunnelCloseParams: Encodable {
    let tunnel: String
    let reset: Bool
}

private struct MountParams: Encodable {
    let generation: String
    let names: [String]
    let force: Bool
}

private struct Mount: Decodable {
    let root: String?
    let mounted: Bool
    let remounted: Bool
}

private struct KeyboardLayoutReply: Decodable {
    struct Key: Decodable {
        var scan: UInt16
        var vk: UInt8
        var shift: Bool
        var altgr: Bool
        var text: String
        var dead: Bool
    }

    var layout: String
    var source: String?
    var keys: [Key]
}

private struct RosettaParams: Encodable {
    let again: Bool?
}

private struct TrustParams: Encodable {
    let approve: Bool?
}

private struct TrustReply: Decodable {
    let state: String
}

private struct BitLockerStatusReply: Decodable {
    let present: Bool
    let conversion: Int?
    let protection: Int?
    let tpmProtector: Bool?
    let suspendCount: Int?
}

private struct DeviceDriversParams: Encodable {
    let id: String
}

private struct DeviceDriversReply: Decodable {
    let devices: [GuestDeviceDriver]
}

private struct DeviceInstallParams: Encodable {
    let inf: String
    let id: String
}

private struct DeviceInstallReply: Decodable {
    let restart: Bool
}

private struct DeviceChangeReply: Decodable {
    let instances: [String]
}

private struct BitLockerSuspendParams: Encodable {
    let reboots: Int
}

private struct BitLockerSuspendReply: Decodable {
    let result: String
    let reboots: Int?
    let reason: String?
}

private struct RosettaReply: Decodable {
    let byGuest: Bool
}

private struct LocaleReply: Decodable {
    struct NotSet: Decodable {
        var timeZone: String?
        var systemLanguage: String?
        var keyboardLayouts: [String]
    }

    var timeZone: String
    var user: String?
    var languages: [String]?
    var locale: String?
    var inputSource: String?
    var inputSourceKind: String?
    var layout: String?
    var keyboardType: Int?
    var keyboardKind: String?
    var notSet: NotSet?
}

private struct SetLocaleParams: Encodable {
    let timeZone: String
    let systemLanguage: String
    let languages: [String]
    let locale: String
    let keyboardLayouts: [String]
}

private struct USBControllersReply: Decodable {
    var controllers: [GuestUSBController]
}

private struct GrowParams: Encodable {
    let diskSize: UInt64
}

private struct GrowReply: Decodable {
    struct Recovery: Decodable {
        let size: UInt64
        let enabled: Bool
    }

    let result: String
    let reason: String?
    let diskSize: UInt64
    let volume: String
    let partitionSize: UInt64
    let volumeSize: UInt64
    let volumeFree: UInt64
    let spaceAfter: UInt64
    let recovery: Recovery?
}

private struct ReplayParams: Encodable {
    let items: [ReplayItem]
}

private struct ReplayItem: Encodable {
    let path: String
    let seconds: Int64
    let nanoseconds: UInt32
    let readOnly: Bool
}

private struct Replayed: Decodable {
    struct Failure: Decodable {
        let path: String
        let error: String
    }

    let replayed: Int
    let unchanged: Int
    let failed: [Failure]
    let fresh: Bool
}

private struct StartParams: Encodable {
    let id: String
    let again: Bool
    let argv: [String]
    let env: [String: String]
    let cwd: String?
    let user: String?
    let stdin: Bool
    let timeoutMs: Int64?
    let desktop: Bool
    let architecture: String?
}

private struct Started: Decodable {
    let process: String
    let pid: UInt64
}

private struct InfoMessage: Decodable {
    struct Time: Decodable {
        let seconds: Int64
        let nanoseconds: UInt64
    }

    let hostname: String
    let operatingSystem: String
    let kernel: String
    let addresses: [GuestAddress]
    let sharesRoot: String?
    let time: Time?
}

private struct NetworkCheckParams: Encodable {
    let targets: [String]
    let timeoutMs: Int64
    let lookup: Bool
}

private struct NetworkCheckReply: Decodable {
    struct Result: Decodable {
        let target: String
        let outcome: String
        let error: String?
    }

    struct Lookup: Decodable {
        let server: String
        let outcome: String
        let rcode: Int?
    }

    let results: [Result]
    let lookups: [Lookup]
}

private struct ProcessParams: Encodable {
    let process: String
}

private struct InputParams: Encodable {
    let process: String
    let offset: UInt64
    let close: Bool
    let waitMs: Int64
}

private struct InputTaken: Decodable {
    let taken: UInt64
}

private struct OutputParams: Encodable {
    let process: String
    let stream: String
    let offset: UInt64
    let max: Int
    let waitMs: Int64
}

private struct Output: Decodable {
    let offset: UInt64
    let end: Bool
}

private struct WaitParams: Encodable {
    let process: String
    let waitMs: Int64
}

private struct ProcessState: Decodable {
    let running: Bool
    let exitCode: Int32?
    let signal: Int32?
    let timedOut: Bool
}

private struct SignalParams: Encodable {
    let process: String
    let signal: String
}

private struct PathParams: Encodable {
    let path: String
}

private struct Session: Decodable {
    let graphical: Bool
    let user: String?
    let loginScreen: Bool
    let locked: Bool?
    let dialogs: [String]
    let utcOffset: Int?
    let accessibility: String?
    let usableMemory: UInt64?
}

private struct LoginFocusParams: Encodable {
    let waitMs: Int64
}

private struct LoginFocusReply: Decodable {
    let focus: String
}

private struct WatchClipboardParams: Encodable {
    let after: UInt64?
    let waitMs: Int64
}

private struct ClipboardStateMessage: Decodable {
    struct Text: Decodable {
        let bytes: UInt64
        let sha256: String?
    }

    struct Image: Decodable {
        let width: Int
        let height: Int
        let sha256: String?
    }

    struct Files: Decodable {
        let count: Int
        let bytes: UInt64
        let digest: String?
    }

    let sequence: UInt64
    let origin: String
    let concealed: Bool
    let user: String
    let folder: String
    let text: Text?
    let image: Image?
    let files: Files?
}

private struct ReadClipboardParams: Encodable {
    let sequence: UInt64
    let part: String
    let offset: UInt64
    let length: Int
}

private struct ClipboardChunkMessage: Decodable {
    let total: UInt64
    let sha256: String
}

private struct WriteClipboardParams: Encodable {
    let stage: UInt64
    let offset: UInt64
    let total: UInt64
}

private struct ClipboardRangeParams: Encodable {
    let offset: UInt64
    let length: UInt64
}

private struct ClipboardImageParams: Encodable {
    let offset: UInt64
    let length: UInt64
    let width: Int
    let height: Int
}

private struct SetClipboardParams: Encodable {
    var stage: UInt64?
    var text: ClipboardRangeParams?
    var png: ClipboardRangeParams?
    var image: ClipboardImageParams?
    let origin: String
    let concealed: Bool
    let files: [String]?

    init(origin: String, concealed: Bool, files: [String]?) {
        self.origin = origin
        self.concealed = concealed
        self.files = files
    }
}

private struct ClipboardSequence: Decodable {
    let sequence: UInt64
}

// Callers in the order they came, one at a time.
private actor Turns {
    private var isTaken = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func take() async {
        guard isTaken else {
            isTaken = true
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func pass() {
        if waiting.isEmpty {
            isTaken = false
        } else {
            waiting.removeFirst().resume()
        }
    }
}

private struct WatchDisplayLayoutParams: Encodable {
    let after: UInt64?
    let waitMs: Int64
}

private struct ArrangeDisplaysParams: Encodable {
    let units: DesktopLayout.Units
    let displays: [DesktopPlace]
    let primary: Int?
}

// Display 0 goes without its index, as Windows' and macOS' agents have no other.
private struct DisplayParams: Encodable {
    let width: Int
    let height: Int
    let scale: Int
    let display: Int?
}

private struct DropParams: Encodable {
    let paths: [String]
    let x: Int
    let y: Int
}

private struct Dropped: Decodable {
    let effect: DropEffect
}

private struct TakeParams: Encodable {
    let x: Int
    let y: Int
}

private struct Taken: Decodable {
    struct File: Decodable {
        let path: String
        let folder: Bool
        let count: Int
        let bytes: UInt64
    }

    let files: [File]
}

private struct DisplayReply: Decodable {
    let width: Int
    let height: Int
    let dpi: Int
    let scale: Int
}

private struct ReadParams: Encodable {
    let path: String
    let offset: UInt64
    let length: Int
}

private struct Chunk: Decodable {
    let eof: Bool
}

private struct WriteParams: Encodable {
    let path: String
    let offset: UInt64
    let truncate: Bool
    let mode: UInt16?
    let owner: String?
}

private struct TreeParams: Encodable {
    let scope: String
    let ref: String?
    let maxDepth: Int
    let maxElements: Int
    let offscreen: Bool
    let timeoutMs: Int64
    let epoch: String
}

private struct ElementMessage: Decodable {
    let ref: String
    let depth: Int
    let role: String
    let native: String
    let name: String
    let id: String?
    let value: String?
    let valueCut: Bool?
    let box: [Int]?
    let states: [String]?
    let actions: [String]?
    let app: String?
    let cut: Bool?

    // The vocabulary of ADR-0058: a role, a state or an action the host does not know breaks the protocol.
    func element() throws -> AccessibilityElement {
        guard let role = AccessibilityRole(rawValue: role) else {
            throw AccessibilityError.invalidTree("a role \(GuestText.quoted(role))")
        }
        let states = try (states ?? []).map { name in
            guard let state = AccessibilityState(rawValue: name) else {
                throw AccessibilityError.invalidTree("a state \(GuestText.quoted(name))")
            }
            return state
        }
        let actions = try (actions ?? []).map { name in
            guard let action = ElementActionKind(rawValue: name) else {
                throw AccessibilityError.invalidTree("an action \(GuestText.quoted(name))")
            }
            return action
        }
        var bounds: ElementBox?
        if let box {
            guard box.count == 4 else { throw AccessibilityError.invalidTree("a box of \(box.count) numbers") }
            bounds = ElementBox(x: box[0], y: box[1], width: box[2], height: box[3])
        }
        return AccessibilityElement(
            ref: ref, depth: depth, role: role, native: native, name: name, identifier: id, value: value,
            isValueCut: valueCut ?? false, box: bounds, states: states, actions: actions, app: app,
            isCut: cut ?? false)
    }
}

private struct TreeMessage: Decodable {
    struct Display: Decodable {
        let width: Int
        let height: Int
    }

    let display: Display?
    let scope: String
    let elements: [ElementMessage]
    let walked: Int
    let listed: Int
    let truncated: String?
    let elapsedMs: Int64
}

private struct ActParams: Encodable {
    let ref: String
    let action: String
    let value: String?
    let timeoutMs: Int64
    let epoch: String
}

private struct ActMessage: Decodable {
    let pattern: String
    let answered: Bool
    let effect: String
    let element: ElementMessage?
}

private struct ClockParams: Encodable {
    let seconds: Int64
    let nanoseconds: UInt32
}

private struct HostNextParams: Encodable {
    let waitMs: Int64
}

private struct HostNextReply: Decodable {
    struct Call: Decodable {
        struct Params: Decodable {
            let name: String?
            let memory: Bool?
            let snapshot: String?
        }

        struct Caller: Decodable {
            struct Process: Decodable {
                let pid: UInt32
                let image: String
            }

            let account: String
            let accountId: String
            let process: Process
            let administrator: Bool
        }

        let id: String
        let action: String
        let params: Params?
        let caller: Caller
    }

    let call: Call?
}

private struct HostAnswerParams: Encodable {
    let id: String
    let answer: WireAnswer
}

private struct HostAnswered: Decodable {
    let delivered: Bool
}

private struct HostNoticeParams: Encodable {
    let notice: WireNotice
}

// What programs in the guest read with --json: dates as ISO 8601, ids in lower case.
private struct WireAnswer: Encodable {
    struct Result: Encodable {
        let allowed: Bool?
        let notice: WireNotice?
        let snapshots: [WireSnapshot]?
        let snapshot: WireSnapshot?
        let deleted: [WireSnapshot]?
    }

    let status: String
    let message: String
    let result: Result?

    init(_ answer: GuestHostAnswer) {
        status = answer.status.rawValue
        message = answer.message
        result = answer.result.map {
            Result(
                allowed: $0.allowed, notice: $0.notice.map { WireNotice($0) },
                snapshots: $0.snapshots?.map(WireSnapshot.init), snapshot: $0.snapshot.map(WireSnapshot.init),
                deleted: $0.deleted?.map(WireSnapshot.init))
        }
    }
}

private struct WireSnapshot: Encodable {
    let id: String
    let name: String
    let takenAt: String
    let contents: String
    let account: String?

    init(_ entry: GuestSnapshotEntry) {
        id = entry.id.uuidString.lowercased()
        name = entry.name
        takenAt = entry.takenAt.formatted(.iso8601)
        contents = entry.contents
        account = entry.account
    }
}

private struct WireNotice: Encodable {
    struct Revert: Encodable {
        let snapshot: String?
        let name: String?
        let takenAt: String?
        let includesMemory: Bool
        let at: String
        let by: String?
        let booted: Bool
        let reason: String?
    }

    struct Restart: Encodable {
        let at: String
    }

    let sequence: UInt64
    let revert: Revert?
    let restart: Restart?
    let message: String

    init(_ notice: GuestNotice) {
        sequence = notice.sequence
        revert = notice.revert.map {
            Revert(
                snapshot: $0.snapshot?.uuidString.lowercased(), name: $0.name, takenAt: $0.takenAt?.formatted(.iso8601),
                includesMemory: $0.includesMemory, at: $0.at.formatted(.iso8601), by: $0.by?.rawValue,
                booted: $0.booted, reason: $0.reason)
        }
        restart = notice.restart.map { Restart(at: $0.at.formatted(.iso8601)) }
        message = notice.message
    }
}
