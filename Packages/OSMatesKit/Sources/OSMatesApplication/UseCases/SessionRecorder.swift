import Foundation
import OSMatesDomain

// Nothing here reaches the caller: a recording that cannot be written says so in its index (ADR-0101 point 12).
public actor SessionRecorder: SessionRecording {
    private struct Key: Hashable, Sendable {
        var session: AgentSessionID
        var machine: VirtualMachineID
    }

    // A video the worker writes for the recording (ADR-0101 point 13).
    private struct Video {
        var file: String
        // Until the worker said whether it records.
        var start: Task<Void, Never>?
        var isRecording = false
        // Until its end is in the index, which a close and another stop wait for.
        var stopping: Task<Void, Never>?
    }

    // The recording's copy of its machine's egress log (ADR-0101 point 17).
    private struct EgressCopy {
        var position: EgressLogPosition
        var copy: EgressLogCopy
        // The copies under way, one after another; a close waits for the last.
        var chain: Task<Void, Never>?
        // Past its budget or a failed write.
        var stopped = false
        // A read that failed, said once until one goes through.
        var failing = false
    }

    private struct Recording {
        var id: RecordingID
        var machine: RecordedMachine
        var opened: Date
        var toolCalls: Set<String> = []
        var files = 0
        var bytes: UInt64 = 0
        var spent: [RecordingBudget: UInt64] = [:]
        var capped: Set<RecordingBudget> = []
        // Kinds whose last write met a volume without room, said once until one goes through.
        var short: Set<RecordingBudget> = []
        var lastFrame: FrameID?
        var videos = 0
        var video: Video?
        // A worker that refused one, as on a Mac without the hardware encoder, is not asked again.
        var videoRefused = false
        // Its video ends before its close line; a second close waits for the first.
        var closeUnderWay: Task<Void, Never>?
        var egress: EgressCopy?
    }

    private struct Cast {
        var key: Key
        var recording: RecordingID
        var seq: UInt64
        var writer: AsciicastWriter
        // Output past the recording's budget or a failed write, only counted.
        var stopped = false
        var unwritten: UInt64 = 0
        // Its header is in the file, so the index names it.
        var listed = false
    }

    private struct Screen: Equatable {
        var key: Key
        var cause: RecordingIndexLine.Cause
        var seq: UInt64?
        var toolCall: String?
        var token = UUID()
    }

    private enum Pending {
        // Waits for a still display.
        case waiting(Screen, Task<Void, Never>)
        case taking(Screen, Task<Void, Never>)

        var screen: Screen {
            switch self {
            case .waiting(let screen, _), .taking(let screen, _): screen
            }
        }
    }

    private let store: any RecordingStore
    private let source: any RecordingSource
    private let audit: any AuditRecorder
    // The machines' egress logs and their folder.
    private let egress: (log: any EgressLog, folder: URL)?
    private let limits: RecordingLimits
    private let now: @Sendable () -> Date
    // The clock the capture and video limits count on, which tests move.
    private let limitClock: any Clock<Duration>
    private let events: AsyncStream<VirtualMachineEvent>
    private let eventInput: AsyncStream<VirtualMachineEvent>.Continuation

    private var readingEvents = false
    private var started = false
    private var machines: [VirtualMachineID: RecordedMachine] = [:]
    private var actors: [AgentSessionID: AuditActor] = [:]
    // A session that ended opens nothing more: its jobs and late replies outlive it.
    private var ended: Set<AgentSessionID> = []
    private var recordings: [Key: Recording] = [:]
    private var inFlight: [UInt64: (key: Key, call: RecordedCall)] = [:]
    // Calls that started a job, whose output comes with their ticket until the job ends.
    private var jobCalls: [UInt64: RecordedCall] = [:]
    private var casts: [JobID: Cast] = [:]
    private var pending: [VirtualMachineID: Pending] = [:]
    // By the seq of the request that took the pending screen's place: an agent's screenshot, or its own call's next.
    private var standIns: [UInt64: Screen] = [:]
    private var deferred: [UInt64: Screen] = [:]
    // Where the machine's egress log ended as a call began that no recording held yet, by its seq: the recording its
    // keep opens copies from there.
    private var egressMarks: [UInt64: EgressLogPosition] = [:]
    private var hourly: Task<Void, Never>?
    private var prunePass: Task<Void, Never>?
    private var pruneAgain = false
    // Past `closeAll`, the trail is about to close.
    private var closing = false

    static let keptJobCalls = 1024

    public init(
        store: any RecordingStore, source: any RecordingSource, audit: any AuditRecorder,
        egress: (log: any EgressLog, folder: URL)? = nil, limits: RecordingLimits = RecordingLimits(),
        now: @escaping @Sendable () -> Date = { .now }, limitClock: any Clock<Duration> = SuspendingClock()
    ) {
        self.store = store
        self.source = source
        self.audit = audit
        self.egress = egress
        self.limits = limits
        self.now = now
        self.limitClock = limitClock
        (events, eventInput) = AsyncStream.makeStream(of: VirtualMachineEvent.self)
    }

    public func start() async {
        guard !started else { return }
        started = true
        startReadingEvents()
        try? store.prepare()
        await closeLeftOpen()
        await prune()
        let interval = limits.pruneInterval
        hourly = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard let self else { return }
                await self.prune()
            }
        }
    }

    // MARK: - Requests

    public func willServe(_ call: RecordedCall) async {
        startReadingEvents()
        guard !ended.contains(call.session) else { return }
        actors[call.session] = call.actor
        guard let machine = await recorded(call.machine) else { return }
        guard machine.setting != .off else {
            await close(machine: machine.id, .settingOff)
            return
        }
        let key = Key(session: call.session, machine: machine.id)
        inFlight[call.seq] = (key, call)
        if recordings[key] == nil, let egress {
            egressMarks[call.seq] = egress.log.end(of: EgressLogs.file(of: machine.id, in: egress.folder))
        }
        if call.startsJob {
            jobCalls[call.seq] = call
            if jobCalls.count > Self.keptJobCalls, let oldest = jobCalls.keys.min() {
                jobCalls[oldest] = nil
            }
        }
        guard let current = pending[machine.id] else { return }
        let screen = current.screen
        if screen.key.session == call.session, case .waiting(_, let task) = current, call.op == "screenshot" {
            task.cancel()
            pending[machine.id] = nil
            standIns[call.seq] = screen
            return
        }
        // A request of the same tool call never waits, as a held key's key up.
        if screen.key.session == call.session, call.changesScreen, screen.toolCall == call.toolCall {
            if case .waiting(_, let task) = current {
                task.cancel()
                pending[machine.id] = nil
                deferred[call.seq] = screen
            }
            return
        }
        if call.changesScreen {
            await flush(machine.id)
        }
    }

    public func served(_ seq: UInt64, _ reply: RecordedReply) async {
        guard let (key, call) = inFlight.removeValue(forKey: seq) else { return }
        let standIn = standIns.removeValue(forKey: seq)
        let moved = deferred.removeValue(forKey: seq)
        let mark = egressMarks.removeValue(forKey: seq)
        if reply == .refused {
            jobCalls[seq] = nil
            restore(standIn ?? moved)
            return
        }
        if reply != .ok {
            jobCalls[seq] = nil
        }
        guard let machine = await recorded(call.machine), machine.setting != .off,
            await openRecording(key, machine: machine, seq: seq, egressFrom: mark) != nil
        else { return }
        defer { copyEgress(key, seq: seq) }
        recordings[key]?.toolCalls.insert(call.toolCall)
        switch reply {
        // The after screen is the first display's, which another display's screenshot does not stand for (ADR-0188).
        case .screenshot(let screenshot) where screenshot.display != nil:
            keep(screenshot, key, seq: seq, cause: .agent)
            restore(standIn)
        case .screenshot(let screenshot):
            keep(screenshot, key, seq: seq, cause: .agent, after: standIn?.seq)
        case .tree(let tree):
            keep(tree, key, seq: seq)
            restore(standIn)
        case .ok, .failed, .refused:
            restore(standIn)
        }
        if reply == .ok, !call.pointer.isEmpty {
            write(.input(at: now(), seq: seq, pointer: call.pointer, more: call.morePointer), key)
        }
        if reply == .ok, call.changesScreen {
            arm(Screen(key: key, cause: .after, seq: seq, toolCall: call.toolCall))
        } else {
            restore(moved)
        }
    }

    // The screen of the lease's start, before the request that took it acts, at most the capture limit.
    public func leaseStarted(_ lease: MachineLease, screen takesScreen: Bool) async {
        startReadingEvents()
        guard let machine = await recorded(AuditMachine(id: lease.machine)), machine.setting != .off else { return }
        let key = Key(session: lease.holder.session, machine: machine.id)
        let seq = inFlight.filter { $0.value.key == key }.keys.max()
        guard await openRecording(key, machine: machine, seq: seq) != nil, takesScreen else { return }
        let screen = Screen(key: key, cause: .lease, seq: seq, toolCall: nil)
        do {
            try await withDeadline(limits.captureLimit, on: self.limitClock) { await self.capture(screen) }
        } catch {
            write(
                .missed(
                    at: now(), seq: seq, what: "screen", reason: "the capture took longer than \(limits.captureLimit)"),
                key)
        }
    }

    public func output(_ ticket: AuditTicket, job: JobID, _ stream: GuestOutputStream, _ data: Data) async {
        startReadingEvents()
        if casts[job] == nil {
            await openCast(of: job, ticket: ticket)
        }
        guard var cast = casts[job], !data.isEmpty else { return }
        defer { casts[job] = cast }
        guard !cast.stopped else {
            cast.unwritten += UInt64(data.count)
            return
        }
        var writer = cast.writer
        guard let event = writer.output(data, from: stream, at: now().timeIntervalSince(writer.start)) else {
            cast.writer = writer
            return
        }
        if writeMedia(event, to: RecordingFiles.cast(job), budget: .output, cast.key, seq: cast.seq, appending: true) {
            cast.writer = writer
        } else {
            cast.stopped = true
            cast.unwritten += UInt64(data.count)
        }
    }

    // What the job's network logged while it ran goes to its call.
    public func jobEnded(_ ticket: AuditTicket, _ status: JobStatus) async {
        var key = casts[status.id]?.key
        if let seq = ticket.seq, let call = jobCalls.removeValue(forKey: seq), key == nil,
            let machine = await recorded(call.machine)
        {
            key = Key(session: call.session, machine: machine.id)
        }
        endCast(status.id, Self.end(of: status))
        if let key {
            copyEgress(key, seq: ticket.seq)
        }
    }

    public nonisolated func note(_ event: VirtualMachineEvent) {
        guard event.kind.concernsRecordings else { return }
        eventInput.yield(event)
    }

    public func sessionEnded(_ session: AgentSessionID) async {
        ended.insert(session)
        for (seq, flight) in inFlight where flight.key.session == session {
            egressMarks[seq] = nil
        }
        inFlight = inFlight.filter { $0.value.key.session != session }
        jobCalls = jobCalls.filter { $0.value.session != session }
        standIns = standIns.filter { $0.value.key.session != session }
        deferred = deferred.filter { $0.value.key.session != session }
        for (machine, waiting) in pending where waiting.screen.key.session == session {
            drop(machine)
        }
        for key in recordings.keys where key.session == session {
            await close(key, .sessionEnded)
        }
        actors[session] = nil
    }

    public func closeAll(_ reason: RecordingCloseReason) async {
        closing = true
        hourly?.cancel()
        await prunePass?.value
        // Each worker ends its video at once, within osmatesd's bound to exit.
        let videos = recordings.filter { $0.value.video != nil }.keys
        await withTaskGroup(of: Void.self) { group in
            for key in videos {
                group.addTask { await self.stopVideo(key, .closed) }
            }
        }
        for key in recordings.keys {
            await close(key, reason)
        }
    }

    // MARK: - Machines

    // Each machine's setting is read once, until an event says it changed.
    private func recorded(_ machine: AuditMachine) async -> RecordedMachine? {
        if let id = machine.id, let known = machines[id] {
            return known
        }
        if let name = machine.name,
            let known = machines.values.first(where: {
                $0.name == name || $0.id.description.caseInsensitiveCompare(name) == .orderedSame
            })
        {
            return known
        }
        guard let found = await source.recorded(machine) else { return nil }
        machines[found.id] = found
        return found
    }

    private func startReadingEvents() {
        guard !readingEvents else { return }
        readingEvents = true
        let events = events
        Task { [weak self] in
            for await event in events {
                await self?.handle(event)
            }
        }
    }

    private func handle(_ event: VirtualMachineEvent) async {
        let id = event.machine
        if event.kind.restartsFrames {
            for key in recordings.keys where key.machine == id {
                recordings[key]?.lastFrame = nil
            }
            drop(id)
        }
        switch event.kind {
        case .state(let state, _) where state == .running:
            for key in recordings.keys where key.machine == id {
                startVideo(key)
            }
        case .state(let state, _) where state.isFinal:
            for key in recordings.keys where key.machine == id {
                await stopVideo(key, .machineStopped)
            }
        case .created:
            machines[id] = nil
        case .settingsChanged:
            machines[id] = nil
            guard let machine = await recorded(AuditMachine(id: id)) else { return }
            if machine.setting == .off {
                await close(machine: id, .settingOff)
                return
            }
            for key in recordings.keys where key.machine == id {
                recordings[key]?.machine.setting = machine.setting
                if machine.setting.recordsVideo {
                    startVideo(key)
                } else {
                    await stopVideo(key, .closed)
                }
            }
        case .deleted:
            machines[id] = nil
            drop(id)
            await close(machine: id, .machineDeleted)
        case .controlResumed:
            guard let lease = await source.lease(of: id) else { return }
            let key = Key(session: lease.holder.session, machine: id)
            if recordings[key] != nil {
                arm(Screen(key: key, cause: .resumed, seq: nil, toolCall: nil))
            }
        default:
            break
        }
    }

    // MARK: - Recordings

    // A recording copies its machine's egress log from where it ended as the call that opens it began.
    private func openRecording(
        _ key: Key, machine: RecordedMachine, seq: UInt64?, egressFrom mark: EgressLogPosition? = nil
    ) async -> RecordingID? {
        if let current = recordings[key] {
            guard limits.rolls(opened: current.opened, calls: current.toolCalls.count, now: now()) else {
                return current.id
            }
            await close(key, .rolled)
            // Another keep may have opened the next one while the close awaited the trail.
            if let next = recordings[key] {
                return next.id
            }
        }
        guard !ended.contains(key.session) else { return nil }
        let id = RecordingID()
        let opened = now()
        let actor = actors[key.session] ?? AuditActor(kind: .agent, session: key.session.description)
        let copy = egress.map { egress in
            EgressCopy(
                position: mark ?? seq.flatMap { egressMarks[$0] }
                    ?? egress.log.end(of: EgressLogs.file(of: machine.id, in: egress.folder)),
                copy: EgressLogCopy(machine: machine.id, limit: limits.egress))
        }
        do {
            try store.create(id, machine: machine.id)
            let line = try RecordingIndexLine.open(at: opened, seq: seq, by: actor, machine: machine).line
            try store.append(line, to: RecordingFiles.index, of: id, machine: machine.id)
            recordings[key] = Recording(
                id: id, machine: machine, opened: opened, bytes: UInt64(line.count), egress: copy)
        } catch {
            try? store.remove(id, machine: machine.id)
            return nil
        }
        await audit.recording(
            .opened(
                id, machine: machine.audited, session: actor.session ?? key.session.description,
                setting: machine.setting))
        startVideo(key)
        return id
    }

    private func close(machine: VirtualMachineID, _ reason: RecordingCloseReason) async {
        for key in recordings.keys where key.machine == machine {
            await close(key, reason)
        }
    }

    private func close(_ key: Key, _ reason: RecordingCloseReason) async {
        guard let recording = recordings[key] else { return }
        if let underWay = recording.closeUnderWay {
            await underWay.value
            return
        }
        let id = recording.id
        let closing = Task { await self.closeRecording(key, id: id, reason) }
        recordings[key]?.closeUnderWay = closing
        await closing.value
    }

    // Open casts end with the recording; the trail records the index's SHA-256 through its close line.
    private func closeRecording(_ key: Key, id: RecordingID, _ reason: RecordingCloseReason) async {
        await stopVideo(key, .closed)
        await finishEgress(key, id: id)
        guard let recording = recordings[key], recording.id == id else { return }
        if case .waiting(let screen, let task)? = pending[key.machine], screen.key == key {
            task.cancel()
            pending[key.machine] = nil
        }
        for (job, cast) in casts where cast.recording == recording.id {
            endCast(job, "recording closed")
        }
        let closed = recordings.removeValue(forKey: key) ?? recording
        let machine = recording.machine
        let line = RecordingIndexLine.close(
            at: now(), reason: reason, calls: closed.toolCalls.count, files: closed.files, bytes: closed.bytes)
        var digest = ""
        do {
            try store.append(try line.line, to: RecordingFiles.index, of: closed.id, machine: machine.id)
            digest = try store.sha256(of: RecordingFiles.index, of: closed.id, machine: machine.id)
        } catch {
            digest = ""
        }
        await audit.recording(
            .closed(
                closed.id, machine: machine.audited, reason: reason, calls: closed.toolCalls.count, files: closed.files,
                bytes: closed.bytes, sha256: digest))
        if reason != .osmatesdExit {
            Task { await self.prune() }
        }
    }

    // An osmatesd that ended without closing its recordings left them to the next.
    private func closeLeftOpen() async {
        guard let stored = try? store.list() else { return }
        let open = Set(recordings.values.map(\.id))
        for recording in stored where !recording.isClosed && !open.contains(recording.id) {
            var lines: [RecordingIndexLine] = []
            var after = 0
            while let page = try? store.index(
                of: recording.id, after: after, limit: RecordingIndexQuery.maximumLimit,
                maxBytes: RecordingIndexQuery.maximumBytes)
            {
                lines += page.lines.compactMap { try? RecordingIndexLine.parse($0) }
                guard let next = page.next else { break }
                after = next
            }
            let ended = Set(lines.filter { $0.type == .castEnd }.compactMap(\.job))
            // The index is a file another process of the person's may have written: only the names osmatesd gives.
            for cast in lines where cast.type == .cast {
                guard let job = cast.job, !ended.contains(job), let file = cast.file, file == RecordingFiles.cast(job)
                else { continue }
                let seconds = now().timeIntervalSince(cast.date ?? now())
                try? store.append(
                    AsciicastWriter.marker("recording closed", at: seconds), to: file, of: recording.id,
                    machine: recording.machine)
                let digest = (try? store.sha256(of: file, of: recording.id, machine: recording.machine)) ?? ""
                var end = RecordingIndexLine(type: .castEnd, at: now(), seq: cast.seq)
                end.job = job
                end.sha256 = digest
                end.end = "recording closed"
                if let line = try? end.line {
                    try? store.append(line, to: RecordingFiles.index, of: recording.id, machine: recording.machine)
                }
            }
            let videoEnds = Set(lines.filter { $0.type == .videoEnd }.compactMap(\.file))
            for video in lines where video.type == .video {
                guard let file = video.file, !videoEnds.contains(file), RecordingFiles.isOwn(file) else { continue }
                let bytes = try? store.size(of: file, of: recording.id, machine: recording.machine)
                let sha256 = bytes.flatMap { _ in
                    try? store.sha256(of: file, of: recording.id, machine: recording.machine)
                }
                let end = RecordingIndexLine.videoEnd(
                    at: now(), file: file, end: .osmatesdLost, summary: nil, bytes: bytes, sha256: sha256)
                if let line = try? end.line {
                    try? store.append(line, to: RecordingFiles.index, of: recording.id, machine: recording.machine)
                }
            }
            // A copy the crash cut between the file and its index line: the index names the file as it is.
            var named = Set(lines.compactMap(\.file))
            let copied = lines.last { $0.type == .egress && $0.file == RecordingFiles.egress }?.bytes
            if let bytes = try? store.size(of: RecordingFiles.egress, of: recording.id, machine: recording.machine),
                bytes > 0, bytes != copied,
                let sha256 = try? store.sha256(of: RecordingFiles.egress, of: recording.id, machine: recording.machine),
                let line = try? RecordingIndexLine.egress(at: now(), seq: nil, bytes: bytes, sha256: sha256).line,
                (try? store.append(line, to: RecordingFiles.index, of: recording.id, machine: recording.machine))
                    != nil
            {
                named.insert(RecordingFiles.egress)
            }
            let files = named.count
            var close = RecordingIndexLine(type: .close, at: now())
            close.reason = RecordingCloseReason.leftOpen.rawValue
            close.files = files
            close.bytes = recording.bytes
            guard let line = try? close.line,
                (try? store.append(line, to: RecordingFiles.index, of: recording.id, machine: recording.machine))
                    != nil
            else { continue }
            let digest =
                (try? store.sha256(of: RecordingFiles.index, of: recording.id, machine: recording.machine)) ?? ""
            let machine = recording.open?.machine?.audited ?? AuditMachine(id: recording.machine)
            await audit.recording(
                .closed(
                    recording.id, machine: machine, reason: .leftOpen, calls: nil, files: files,
                    bytes: recording.bytes, sha256: digest))
        }
    }

    // 14 days after a recording opened, or past the total oldest first. One pass at a time walks the store off the
    // actor, so no request waits for it; a call during a pass asks for one more after it.
    private func prune() async {
        guard prunePass == nil else {
            pruneAgain = true
            return
        }
        repeat {
            pruneAgain = false
            guard !closing else { return }
            let (store, audit, limits, date) = (store, audit, limits, now())
            let pass = Task.detached(priority: .utility) {
                await Self.prune(store: store, audit: audit, limits: limits, now: date)
            }
            prunePass = pass
            await pass.value
            prunePass = nil
        } while pruneAgain
    }

    private static func prune(store: any RecordingStore, audit: any AuditRecorder, limits: RecordingLimits, now: Date)
        async
    {
        guard let stored = try? store.list() else { return }
        for (id, reason) in limits.expired(stored, now: now) {
            guard let recording = stored.first(where: { $0.id == id }),
                (try? store.remove(id, machine: recording.machine)) != nil
            else { continue }
            let machine = recording.open?.machine?.audited ?? AuditMachine(id: recording.machine)
            await audit.recording(.removed(id, machine: machine, reason: reason))
        }
    }

    // MARK: - Writing

    @discardableResult
    private func write(_ line: RecordingIndexLine, _ key: Key) -> Bool {
        guard let recording = recordings[key], let data = try? line.line,
            (try? store.append(data, to: RecordingFiles.index, of: recording.id, machine: key.machine)) != nil
        else { return false }
        recordings[key]?.bytes += UInt64(data.count)
        return true
    }

    // A spent budget writes one `capped`; low room one `missed` until a write goes through again.
    private func writeMedia(
        _ data: Data, to file: String, budget: RecordingBudget, _ key: Key, seq: UInt64?, appending: Bool = false
    ) -> Bool {
        guard let recording = recordings[key], !recording.capped.contains(budget) else { return false }
        let spent = recording.spent[budget] ?? 0
        switch limits.mayWrite(budget, spent: spent, adding: UInt64(data.count), free: store.availableRoom()) {
        case .capped(let kind)?:
            recordings[key]?.capped.insert(kind)
            write(.capped(at: now(), seq: seq, budget: kind), key)
            return false
        case .lowRoom(let free)?:
            noteLowRoom(budget, free: free, key, seq: seq)
            return false
        case nil:
            break
        }
        do {
            if appending {
                try store.append(data, to: file, of: recording.id, machine: key.machine)
            } else if try !store.writeOnce(data, named: file, of: recording.id, machine: key.machine) {
                return true
            }
        } catch {
            write(.missed(at: now(), seq: seq, what: file, reason: String(describing: error)), key)
            return false
        }
        recordings[key]?.short.remove(budget)
        recordings[key]?.spent[budget, default: 0] += UInt64(data.count)
        recordings[key]?.bytes += UInt64(data.count)
        if !appending {
            recordings[key]?.files += 1
        }
        return true
    }

    private func noteLowRoom(_ budget: RecordingBudget, free: UInt64?, _ key: Key, seq: UInt64?) {
        guard recordings[key]?.short.insert(budget).inserted == true else { return }
        let reason =
            free.map { "the volume has \($0) bytes free, under the \(limits.freeRoom) machines need" }
            ?? "the volume had less than the \(limits.freeRoom) bytes free that machines need"
        write(.missed(at: now(), seq: seq, what: budget.rawValue, reason: reason), key)
    }

    // Stored by its SHA-256, so an unchanged screen is one file.
    private func keep(
        _ screenshot: Screenshot, _ key: Key, seq: UInt64?, cause: RecordingIndexLine.Cause, after: UInt64? = nil
    ) {
        let sha256 = AuditDigest.sha256Hex(screenshot.png)
        let file = RecordingFiles.screen(sha256)
        guard writeMedia(screenshot.png, to: file, budget: .screens, key, seq: seq) else { return }
        write(
            .screen(
                at: now(), seq: seq, cause: cause, after: after, screenshot: screenshot, file: file, sha256: sha256),
            key)
        recordings[key]?.lastFrame = screenshot.frame
    }

    private func keep(_ tree: AccessibilityTree, _ key: Key, seq: UInt64) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(tree) else { return }
        let file = RecordingFiles.tree(seq)
        guard writeMedia(data, to: file, budget: .screens, key, seq: seq) else { return }
        write(.tree(at: now(), seq: seq, file: file, bytes: data.count, sha256: AuditDigest.sha256Hex(data)), key)
    }

    // MARK: - Casts

    // A job's first output opens its cast, which may come before the reply to the call that started it.
    private func openCast(of job: JobID, ticket: AuditTicket) async {
        guard let seq = ticket.seq, let call = jobCalls[seq] ?? inFlight[seq]?.call,
            let machine = await recorded(call.machine), machine.setting != .off
        else { return }
        let key = Key(session: call.session, machine: machine.id)
        guard let id = await openRecording(key, machine: machine, seq: seq), casts[job] == nil else { return }
        var writer = AsciicastWriter(start: now(), title: call.program ?? "", limit: limits.cast)
        let file = RecordingFiles.cast(job)
        var cast = Cast(key: key, recording: id, seq: seq, writer: writer)
        let header = writer.header()
        // A spent budget or low room said so in its own line; the job's output is then not in the recording.
        if writeMedia(header, to: file, budget: .output, key, seq: seq, appending: true) {
            cast.writer = writer
            cast.listed = true
            recordings[key]?.files += 1
            write(.cast(at: writer.start, seq: seq, job: job, file: file), key)
        } else {
            cast.stopped = true
        }
        casts[job] = cast
    }

    private func endCast(_ job: JobID, _ text: String) {
        guard var cast = casts.removeValue(forKey: job), cast.listed else { return }
        if !cast.stopped, let recording = recordings[cast.key] {
            var writer = cast.writer
            let end = writer.end(text, at: now().timeIntervalSince(writer.start))
            if (try? store.append(end, to: RecordingFiles.cast(job), of: recording.id, machine: cast.key.machine))
                != nil
            {
                cast.writer = writer
                recordings[cast.key]?.bytes += UInt64(end.count)
                recordings[cast.key]?.spent[.output, default: 0] += UInt64(end.count)
            }
        }
        let writer = cast.writer
        write(
            .castEnd(
                at: now(), seq: cast.seq, job: job, seen: writer.seen + cast.unwritten, kept: writer.kept,
                removed: writer.removed, sha256: writer.sha256, end: text), cast.key)
    }

    private static func end(of status: JobStatus) -> String {
        if status.state == .cancelled {
            return "cancelled"
        }
        let exit: GuestProcessState? =
            switch status.result {
            case .process(let state): state
            case .run(let run): run.exit
            default: nil
            }
        if let exit {
            if exit.timedOut { return "timed out" }
            if let signal = exit.signal { return "signal \(signal)" }
            if let code = exit.exitCode { return "exit \(code)" }
        }
        return status.state == .failed ? "failed" : status.state.rawValue
    }

    // MARK: - Egress log

    // Off the request's way: one copy after another of what the machine's egress log got since the last, for the
    // request at whose end it is made.
    private func copyEgress(_ key: Key, seq: UInt64?) {
        guard let recording = recordings[key], let copying = recording.egress, !copying.stopped,
            recording.closeUnderWay == nil
        else { return }
        let previous = copying.chain
        let id = recording.id
        recordings[key]?.egress?.chain = Task {
            await previous?.value
            await self.copyEgressNow(key, id: id, seq: seq)
        }
    }

    // The close's own copy comes after those under way, before the close line.
    private func finishEgress(_ key: Key, id: RecordingID) async {
        await recordings[key]?.egress?.chain?.value
        await copyEgressNow(key, id: id, seq: nil)
    }

    // The machine's lines go in whole, within the budget; low room leaves them in the log for the next copy.
    private func copyEgressNow(_ key: Key, id: RecordingID, seq: UInt64?) async {
        guard let egress, let state = recordings[key]?.egress, recordings[key]?.id == id, !state.stopped else {
            return
        }
        let (log, file, position) = (egress.log, EgressLogs.file(of: key.machine, in: egress.folder), state.position)
        // A spent budget still reads a byte, so a line waiting past it is capped.
        let room = max(Int(clamping: state.copy.room), 1)
        let read = await Task.detached(priority: .utility) {
            Result { try log.read(file, after: position, maxBytes: room) }
        }.value
        // Nothing awaits from here on, so the chain the copy reads now is the one it writes back.
        guard recordings[key]?.id == id, var current = recordings[key]?.egress, !current.stopped else { return }
        defer { recordings[key]?.egress = current }
        let taken: EgressLogRead
        switch read {
        case .success(let value):
            taken = value
            current.failing = false
        case .failure(let error):
            if !current.failing {
                write(
                    .missed(
                        at: now(), seq: seq, what: RecordingFiles.egress,
                        reason: "the machine's egress log could not be read: \(error)"), key)
            }
            current.failing = true
            return
        }
        if taken.lost {
            write(
                .missed(
                    at: now(), seq: seq, what: RecordingFiles.egress,
                    reason: "the machine's egress log rotated away lines before they were copied"), key)
        }
        let batch = current.copy.batch(of: taken.lines)
        if batch.lines > 0 {
            if case .lowRoom(let free)? = limits.mayWrite(
                .egress, spent: current.copy.bytes, adding: UInt64(batch.data.count), free: store.availableRoom())
            {
                noteLowRoom(.egress, free: free, key, seq: seq)
                return
            }
            do {
                try store.append(batch.data, to: RecordingFiles.egress, of: id, machine: key.machine)
            } catch {
                current.stopped = true
                write(.missed(at: now(), seq: seq, what: RecordingFiles.egress, reason: String(describing: error)), key)
                return
            }
            let first = current.copy.lines + 1
            current.copy.wrote(batch)
            recordings[key]?.short.remove(.egress)
            recordings[key]?.spent[.egress] = current.copy.bytes
            recordings[key]?.bytes += UInt64(batch.data.count)
            if first == 1 {
                recordings[key]?.files += 1
            }
            write(
                .egress(
                    at: now(), seq: seq, first: first, lines: batch.lines, skipped: batch.skipped,
                    bytes: current.copy.bytes, sha256: current.copy.sha256), key)
        } else if batch.skipped > 0 {
            let reason =
                batch.skipped == 1
                ? "a line of the machine's egress log is no egress record of it"
                : "\(batch.skipped) lines of the machine's egress log are no egress records of it"
            write(.missed(at: now(), seq: seq, what: RecordingFiles.egress, reason: reason), key)
        }
        current.position = taken.next
        if batch.isCut || taken.more {
            current.stopped = true
            recordings[key]?.capped.insert(.egress)
            write(.capped(at: now(), seq: seq, budget: .egress), key)
        }
    }

    // MARK: - Video

    // Off the request's way: the worker records the display into the recording's next video file while the machine
    // runs, within what is left of its budget (ADR-0101 point 13).
    private func startVideo(_ key: Key) {
        guard !closing, var recording = recordings[key], recording.machine.setting.recordsVideo, recording.video == nil,
            recording.closeUnderWay == nil, !recording.videoRefused, !recording.capped.contains(.video)
        else { return }
        let spent = recording.spent[.video] ?? 0
        switch limits.mayWrite(.video, spent: spent, adding: 1, free: store.availableRoom()) {
        case .capped?:
            recordings[key]?.capped.insert(.video)
            write(.capped(at: now(), seq: nil, budget: .video), key)
            return
        case .lowRoom(let free)?:
            noteLowRoom(.video, free: free, key, seq: nil)
            return
        case nil:
            break
        }
        recording.videos += 1
        let file = RecordingFiles.video(recording.videos)
        let url = store.folder(of: recording.id, machine: key.machine).appending(path: file)
        let videoLimits = VideoLimits(
            maxBytes: limits.video - spent, freeRoom: limits.freeRoom,
            keepsInputs: recording.machine.setting.keepsInputs)
        let id = recording.id
        recording.video = Video(file: file)
        recordings[key] = recording
        recordings[key]?.video?.start = Task {
            await self.videoStarted(key, id: id, file: file, url: url, limits: videoLimits)
        }
    }

    private func videoStarted(_ key: Key, id: RecordingID, file: String, url: URL, limits videoLimits: VideoLimits)
        async
    {
        let started: Result<Bool, any Error>
        do {
            started = .success(
                try await source.startVideo(of: key.machine, into: url, session: key.session, limits: videoLimits))
        } catch {
            started = .failure(error)
        }
        // A close waits for the start, so the recording is still this one.
        guard recordings[key]?.id == id, recordings[key]?.video?.file == file else { return }
        switch started {
        case .success(true):
            recordings[key]?.video?.isRecording = true
            recordings[key]?.short.remove(.video)
            write(.video(at: now(), file: file), key)
        case .success(false):
            recordings[key]?.video = nil
            recordings[key]?.videos -= 1
        case .failure(ServiceError.videoRefused(let reason)):
            recordings[key]?.video = nil
            recordings[key]?.videos -= 1
            recordings[key]?.videoRefused = true
            write(.missed(at: now(), seq: nil, what: "video", reason: reason), key)
        case .failure(let error):
            // The worker may have started it after the call's deadline: it ends now, and the index names what it
            // wrote. The machine's next run, the next setting or the next recording asks again.
            write(.missed(at: now(), seq: nil, what: "video", reason: Self.reason(of: error)), key)
            if let summary = await workersEnd(key) {
                write(.video(at: now(), file: file), key)
                await recordEnd(key, id: id, file: file, summary: summary, end: .closed)
            } else {
                recordings[key]?.video = nil
                recordings[key]?.videos -= 1
            }
        }
        recordings[key]?.video?.start = nil
    }

    // The worker's summary, or without it, as when the machine's worker ended with it, what the file holds. A stop
    // under way is waited for, so the video's end is in the index once this returns.
    private func stopVideo(_ key: Key, _ end: VideoEnd) async {
        if let start = recordings[key]?.video?.start {
            await start.value
        }
        guard let video = recordings[key]?.video, video.isRecording, let id = recordings[key]?.id else { return }
        if let stopping = video.stopping {
            await stopping.value
            return
        }
        let file = video.file
        let stopping = Task {
            let summary = await self.workersEnd(key)
            await self.recordEnd(key, id: id, file: file, summary: summary, end: end)
        }
        recordings[key]?.video?.stopping = stopping
        await stopping.value
    }

    // Nil once the machine's worker is gone, or past the stop's limit.
    private func workersEnd(_ key: Key) async -> VideoSummary? {
        let (source, machine, session) = (source, key.machine, key.session)
        let summary = try? await withDeadline(limits.videoStopLimit, on: self.limitClock) {
            await source.stopVideo(of: machine, session: session)
        }
        return summary ?? nil
    }

    // A video may be a GiB, so its digest is taken off the actor, which every recorded request waits for.
    private func recordEnd(_ key: Key, id: RecordingID, file: String, summary: VideoSummary?, end: VideoEnd) async {
        let (store, machine) = (store, key.machine)
        let measured = await Task.detached(priority: .utility) { () -> (bytes: UInt64?, sha256: String?) in
            // A video that got no frame left no file.
            guard summary?.frames != 0, let bytes = try? store.size(of: file, of: id, machine: machine) else {
                return (nil, nil)
            }
            return (bytes, try? store.sha256(of: file, of: id, machine: machine))
        }.value
        guard recordings[key]?.id == id else { return }
        recordings[key]?.video = nil
        videoEnded(file, summary: summary, end: end, bytes: measured.bytes, sha256: measured.sha256, key)
    }

    private func videoEnded(
        _ file: String, summary: VideoSummary?, end: VideoEnd, bytes: UInt64?, sha256: String?, _ key: Key
    ) {
        let ended = summary?.end ?? end
        write(.videoEnd(at: now(), file: file, end: ended, summary: summary, bytes: bytes, sha256: sha256), key)
        if let summary, bytes != nil {
            keepInputs(of: file, summary, key)
        }
        if let bytes, sha256 != nil {
            recordings[key]?.spent[.video, default: 0] += bytes
            recordings[key]?.bytes += bytes
            recordings[key]?.files += 1
        }
        switch ended {
        case .capped:
            if recordings[key]?.capped.insert(.video).inserted == true {
                write(.capped(at: now(), seq: nil, budget: .video), key)
            }
        case .lowRoom:
            noteLowRoom(.video, free: nil, key, seq: nil)
        case .failed:
            write(.missed(at: now(), seq: nil, what: file, reason: summary?.problem ?? "the video failed"), key)
        case .closed, .machineStopped, .osmatesdLost:
            break
        }
    }

    // A trajectory recording's inputs on the video's timeline, a line each, beside it (ADR-0203).
    private func keepInputs(of video: String, _ summary: VideoSummary, _ key: Key) {
        let inputs = summary.inputs ?? []
        guard !inputs.isEmpty || (summary.inputsDropped ?? 0) > 0, let number = RecordingFiles.videoNumber(of: video)
        else { return }
        var data = Data()
        for input in inputs {
            guard let line = try? input.line else { continue }
            data.append(line)
        }
        let file = RecordingFiles.inputs(number)
        guard writeMedia(data, to: file, budget: .screens, key, seq: nil) else { return }
        write(
            .inputs(
                at: now(), file: file, video: video, lines: inputs.count, dropped: summary.inputsDropped ?? 0,
                bytes: UInt64(data.count), sha256: AuditDigest.sha256Hex(data)), key)
    }

    // A worker's own words, without the transport's.
    private static func reason(of error: any Error) -> String {
        if let error = error as? ServiceError, case .controlFailed(let reason) = error {
            return reason
        }
        return String(describing: error)
    }

    // MARK: - OSMates' own screens

    // One pending screen a machine, which a screen-changing request of another tool call takes at once.
    private func arm(_ screen: Screen) {
        let machine = screen.key.machine
        if case .waiting(_, let task)? = pending[machine] {
            task.cancel()
        }
        let token = screen.token
        pending[machine] = .waiting(
            screen, Task { [weak self] in await self?.settle(machine, token) })
    }

    private func restore(_ screen: Screen?) {
        guard let screen, pending[screen.key.machine] == nil, recordings[screen.key] != nil else { return }
        arm(Screen(key: screen.key, cause: screen.cause, seq: screen.seq, toolCall: screen.toolCall))
    }

    private func drop(_ machine: VirtualMachineID) {
        if case .waiting(_, let task)? = pending[machine] {
            task.cancel()
        }
        pending[machine] = nil
    }

    private func waiting(_ machine: VirtualMachineID, _ token: UUID) -> Screen? {
        guard case .waiting(let screen, _)? = pending[machine], screen.token == token else { return nil }
        return screen
    }

    private func settle(_ machine: VirtualMachineID, _ token: UUID) async {
        guard let screen = waiting(machine, token) else { return }
        guard await holdsTheMachine(screen.key), let state = try? await source.displayState(of: machine) else {
            if waiting(machine, token) != nil { pending[machine] = nil }
            return
        }
        // An undrawn window satisfies no wait for a still display (ADR-0071).
        if state.undrawn == nil, state.frame != recordings[screen.key]?.lastFrame {
            _ = try? await source.waitForDisplay(
                of: machine, until: .stable(quiet: limits.still), timeout: limits.settleLimit)
        }
        guard !Task.isCancelled, let screen = waiting(machine, token) else { return }
        let taking = Task { await self.capture(screen) }
        pending[machine] = .taking(screen, taking)
        await taking.value
        if case .taking(_, let current)? = pending[machine], current == taking {
            pending[machine] = nil
        }
    }

    // What waits for the machine's pending screen, at most the capture limit.
    private func flush(_ machine: VirtualMachineID) async {
        switch pending[machine] {
        case .waiting(let screen, let task)?:
            task.cancel()
            let taking = Task { await self.capture(screen) }
            pending[machine] = .taking(screen, taking)
            _ = try? await withDeadline(limits.captureLimit, on: self.limitClock) { await taking.value }
            if case .taking(_, let current)? = pending[machine], current == taking {
                pending[machine] = nil
            }
        case .taking(_, let taking)?:
            _ = try? await withDeadline(limits.captureLimit, on: self.limitClock) { await taking.value }
        case nil:
            return
        }
    }

    private func holdsTheMachine(_ key: Key) async -> Bool {
        guard let lease = await source.lease(of: key.machine) else { return false }
        return lease.holder.session == key.session && !lease.isPaused
    }

    private func capture(_ screen: Screen) async {
        let key = screen.key
        guard recordings[key] != nil, await holdsTheMachine(key) else { return }
        do {
            let state = try await source.displayState(of: key.machine)
            if let undrawn = state.undrawn {
                write(.missed(at: now(), seq: screen.seq, what: "screen", reason: undrawn), key)
                return
            }
            guard state.frame != recordings[key]?.lastFrame else { return }
            let screenshot = try await source.screenshot(of: key.machine)
            // The person may have taken the machine while the screen was taken.
            guard !Task.isCancelled, recordings[key] != nil, screenshot.frame != recordings[key]?.lastFrame,
                await holdsTheMachine(key)
            else { return }
            keep(screenshot, key, seq: screen.seq, cause: screen.cause)
        } catch {
            // A capture past its limit is cancelled, and the one waiting for it wrote why.
            guard !Task.isCancelled else { return }
            write(.missed(at: now(), seq: screen.seq, what: "screen", reason: String(describing: error)), key)
            return
        }
        await readTree(after: screen)
    }

    // Kept at the step's seq, as the agent's own reads are; a step whose screen did not change gets none.
    private func readTree(after screen: Screen) async {
        let key = screen.key
        guard screen.cause == .after, let seq = screen.seq, recordings[key]?.machine.setting.keepsInputs == true
        else { return }
        do {
            let tree = try await source.accessibilityTree(of: key.machine)
            guard recordings[key] != nil else { return }
            keep(tree, key, seq: seq)
        } catch {
            guard !Task.isCancelled else { return }
            write(.missed(at: now(), seq: seq, what: "tree", reason: String(describing: error)), key)
        }
    }
}
