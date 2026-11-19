import Dispatch
import Foundation
import OSMatesApplication
import OSMatesDomain
import os

// A machine's sound between its USB audio device and the Mac (ADR-0099). @unchecked Sendable: `lock` guards the state,
// and the device's calls under the controller's lock never wait, as the Mac's streams start on a queue of their own.
final class MachineSound: @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")
    static let framesPerPacket = 48
    // What the guest plays while the Mac's output starts, up to the ring's 10 ms target, which the output then plays
    // first.
    static let prerollSamples = 2 * Int(RingLevelLoop.target)
    // The microphone's frames staged at most, 20 ms: past it the oldest go, as when the guest paused its capture while
    // the Mac's input ran on.
    static let stagedLimit = 2 * Int(RingLevelLoop.target)

    private let host: HypervisorEngine.SoundHost?
    private let report: @Sendable (MachineEvent) -> Void
    // The host's uptime, which runs on while the guest is held.
    private let now: @Sendable () -> Duration
    private let perform: @Sendable (@escaping @Sendable () -> Void) -> Void
    private let queue: DispatchQueue?
    // Guards everything below.
    private let lock = NSLock()
    private var settings: SoundSettings
    private var policy: MicrophonePolicy
    private var output: HypervisorEngine.SoundHost.Output?
    private var input: HypervisorEngine.SoundHost.Input?
    private var wantsInput = false
    private var gate = OutputGate()
    private var feedback = FeedbackRate()
    private var sizer = InputPacketSizer()
    private var preroll: [Int16] = []
    private var outputFrames: UInt64 = 0
    private var inputFrames: UInt64 = 0
    private var peaks = PeakMeter()
    private var missed = 0
    // What the microphone's stream sent while the person had the microphone off, which is all zeros: the guest's
    // recording then holds only what the guest made of them.
    private var sentWhileOff: (frames: UInt64, notZero: UInt64) = (0, 0)
    // The microphone's frames read from the Mac and not yet sent.
    private var staged: [Int16] = []
    private var stagedStart = 0
    private var reported: SoundReport?
    private var timer: DispatchSourceTimer?
    private var isStopped = false

    // Without `perform`, the Mac's streams start and stop on a queue of the sound's own, which also ticks the gates.
    init(
        settings: SoundSettings, host: HypervisorEngine.SoundHost?, report: @escaping @Sendable (MachineEvent) -> Void,
        now: @escaping @Sendable () -> Duration = MachineSound.uptime,
        perform: (@Sendable (@escaping @Sendable () -> Void) -> Void)? = nil
    ) {
        self.settings = settings
        self.host = host
        self.report = report
        self.now = now
        if let perform {
            self.perform = perform
            queue = nil
        } else {
            let queue = DispatchQueue(label: "com.osmates.hypervisor.sound", qos: .userInitiated)
            self.perform = { work in queue.async(execute: work) }
            self.queue = queue
        }
        policy = MicrophonePolicy(setting: settings.microphone, access: host?.microphoneAccess() ?? .undetermined)
        if host == nil {
            policy.setHasInput(false)
        }
    }

    static func uptime() -> Duration {
        .nanoseconds(Int64(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)))
    }

    // What the window shows from the start.
    func announce() {
        publish()
    }

    // The person's settings; turning the microphone on asks macOS at once.
    func set(_ settings: SoundSettings) {
        change { time in
            let asks = settings.microphone != self.settings.microphone && policy.set(settings.microphone)
            let mutes = settings.muted && !self.settings.muted
            self.settings = settings
            if mutes { gate.close() }
            return (asks, mutes)
        }
    }

    // Whether an agent's lease drives the machine: macOS is never asked while one does.
    func setAgentDrives(_ drives: Bool) {
        change { time in
            (drives != policy.agentDrives && policy.setAgentDrives(drives, at: time), false)
        }
    }

    // `body` runs under the lock with macOS's answer read, and tells whether to ask macOS and stop the output.
    private func change(_ body: (Duration) -> (asks: Bool, stopsOutput: Bool)) {
        let access = host?.microphoneAccess()
        let (asks, stopsOutput) = lock.withLock {
            let time = now()
            if let access, policy.state(at: time) != .asking {
                policy.answered(access)
            }
            return body(time)
        }
        if asks { ask() }
        if stopsOutput { perform { [self] in stopOutput() } }
        followMicrophone()
        publish()
    }

    // MARK: - The device's calls

    // On the scheduler's thread, without the controller's lock: the microphone's frames the Mac converted, the newest
    // `stagedLimit` of them.
    func prepare() {
        guard let input = lock.withLock({ input }) else { return }
        var room: Int
        if input.isPaced {
            let available = input.available()
            let (kept, excess) = lock.withLock { () -> (Int, Int) in
                let level = staged.count - stagedStart
                let excess = max(0, level + available - Self.stagedLimit)
                let dropped = min(excess, level)
                stagedStart += dropped
                compactStaged()
                return (level - dropped, excess - dropped)
            }
            Self.discard(excess, from: input)
            room = Self.stagedLimit - kept
        } else {
            room = min(Self.framesPerPacket * 2, lock.withLock { Self.stagedLimit - (staged.count - stagedStart) })
        }
        guard room > 0 else { return }
        var frames = [Int16](repeating: 0, count: room)
        let read = frames.withUnsafeMutableBufferPointer { input.read($0) }
        guard read > 0 else { return }
        lock.withLock { staged.append(contentsOf: frames.prefix(read)) }
    }

    private static func discard(_ count: Int, from input: HypervisorEngine.SoundHost.Input) {
        var left = count
        var scratch = [Int16](repeating: 0, count: min(left, 4096))
        while left > 0 {
            let read = scratch.withUnsafeMutableBufferPointer { buffer in
                input.read(UnsafeMutableBufferPointer(rebasing: buffer[..<min(left, buffer.count)]))
            }
            guard read > 0 else { return }
            left -= read
        }
    }

    // With the lock held.
    private func compactStaged() {
        guard stagedStart > 4096 else { return }
        staged.removeFirst(stagedStart)
        stagedStart = 0
    }

    // One OUT packet of interleaved stereo frames.
    func play(_ data: Data) {
        var frames = [Int16](repeating: 0, count: data.count / 2)
        _ = frames.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        let start = frames.withUnsafeBufferPointer { samples -> Bool in
            let loudest = samples.reduce(0) { max($0, abs(Int(Int16(littleEndian: $1)))) }
            return lock.withLock {
                let time = now()
                outputFrames += UInt64(samples.count / 2)
                peaks.add(loudest, at: time)
                let starts = gate.packet(
                    isSilent: loudest == 0, canOpen: !settings.muted && host != nil, at: time)
                // Zeros past the ring's target only add delay.
                if let output, !settings.muted,
                    loudest != 0 || Double(output.buffered()) < RingLevelLoop.target
                {
                    output.write(samples)
                } else if output == nil, gate.isOpen, preroll.count + samples.count <= Self.prerollSamples {
                    preroll += samples
                }
                return starts
            }
        }
        if start { perform { [self] in startOutput() } }
    }

    // The speaker's feedback, frames a packet in Q16.16.
    func feedbackValue() -> UInt32 {
        lock.withLock {
            guard let output, output.isPaced, !settings.muted else { return FeedbackRate.nominal }
            return feedback.value(level: output.buffered())
        }
    }

    // One IN packet of mono frames, at most `maximum` bytes: the Mac's microphone while the policy captures, zeros
    // otherwise.
    func record(maximum: Int) -> Data {
        let (data, asks, starts) = lock.withLock { () -> (Data, Bool, Bool) in
            let time = now()
            let asks = policy.guestCaptures(at: time)
            let captures = policy.captures(at: time)
            let starts = (captures || host != nil && policy.retriesInput(at: time)) && !wantsInput
            if starts { wantsInput = true }
            var count = Self.framesPerPacket
            if captures, let input {
                count = sizer.frames(level: input.isPaced ? staged.count - stagedStart : nil)
            }
            count = min(count, maximum / 2)
            var samples = [Int16](repeating: 0, count: count)
            if captures, input != nil {
                let taken = min(count, staged.count - stagedStart)
                for index in 0..<taken {
                    samples[index] = staged[stagedStart + index].littleEndian
                }
                stagedStart += taken
                compactStaged()
                inputFrames += UInt64(count)
            }
            if !settings.microphone {
                sentWhileOff.frames += UInt64(count)
                sentWhileOff.notZero += UInt64(samples.count(where: { $0 != 0 }))
            }
            return (samples.withUnsafeBytes { Data($0) }, asks, starts)
        }
        // Off the scheduler's thread, which holds the controller's lock.
        if asks { perform { [self] in ask() } }
        if starts { perform { [self] in startInput() } }
        return data
    }

    func missedService(count: Int) {
        lock.withLock { missed += count }
    }

    // The guest stopped its microphone stream: what it sent while the microphone was off goes to the log.
    @discardableResult
    func microphoneStreamEnded() -> (frames: UInt64, notZero: UInt64) {
        let sent = lock.withLock {
            defer { sentWhileOff = (0, 0) }
            return sentWhileOff
        }
        if sent.frames > 0 {
            Self.logger.notice("The microphone's stream sent \(sent.frames) frames while off, \(sent.notZero) not zero")
        }
        return sent
    }

    // MARK: - Status

    // The Mac's devices are read without the lock, which the scheduler's thread takes under the controller's.
    func status() -> SoundStatus {
        let access = host?.microphoneAccess()
        let (output, input) = lock.withLock { (self.output, self.input) }
        let played = SoundOutput(
            frames: 0, device: output?.device(), underruns: output?.underruns() ?? 0, latency: output?.latency())
        let recorded = SoundInput(frames: 0, device: input?.device(), latency: input?.latency())
        return lock.withLock {
            let time = now()
            if let access, policy.state(at: time) != .asking {
                policy.answered(access)
            }
            var status = SoundStatus(
                settings: settings, output: played, input: recorded, microphone: policy.state(at: time),
                access: host == nil ? nil : policy.access, missedServices: missed)
            status.output?.frames = outputFrames
            status.output?.peak = peaks.peak(at: time)
            status.input?.frames = inputFrames
            return status
        }
    }

    // The machine ended: the Mac's streams stop.
    func stop() {
        let (output, input, timer) = lock.withLock {
            isStopped = true
            defer {
                self.output = nil
                self.input = nil
                self.timer = nil
            }
            return (self.output, self.input, self.timer)
        }
        timer?.cancel()
        output?.stop()
        input?.stop()
    }

    // MARK: - The Mac's streams

    private func startOutput() {
        guard let host, lock.withLock({ gate.isOpen && output == nil && !isStopped }) else { return }
        do {
            let started = try host.startOutput { [weak self] problem in self?.lost(problem, output: true) }
            let keeps = lock.withLock {
                defer { preroll = [] }
                guard gate.isOpen, !isStopped else { return false }
                output = started
                feedback = FeedbackRate()
                preroll.withUnsafeBufferPointer { started.write($0) }
                return true
            }
            if !keeps { started.stop() }
            Self.logger.notice("The machine's sound plays on \(started.device() ?? "a file", privacy: .public)")
        } catch {
            lock.withLock {
                gate.close()
                preroll = []
            }
            report(.soundUnavailable(String(describing: error)))
        }
        keepTicking()
        publish()
    }

    private func stopOutput() {
        let stopped = lock.withLock {
            defer {
                output = nil
                preroll = []
            }
            return output
        }
        stopped?.stop()
        publish()
    }

    private func startInput() {
        guard let host, lock.withLock({ wantsInput && input == nil && !isStopped }) else { return }
        do {
            let started = try host.startInput { [weak self] problem in self?.lost(problem, output: false) }
            let keeps = lock.withLock {
                guard wantsInput, !isStopped else { return false }
                input = started
                sizer = InputPacketSizer()
                policy.inputStarted()
                return true
            }
            if !keeps { started.stop() }
            Self.logger.notice("The machine records from \(started.device() ?? "a file", privacy: .public)")
        } catch {
            // Tried again while the guest captures; the problem is reported once.
            let first = lock.withLock {
                wantsInput = false
                defer { policy.inputFailed(at: now()) }
                return policy.hasInput
            }
            if first { report(.soundUnavailable(String(describing: error))) }
        }
        keepTicking()
        publish()
    }

    private func stopInput() {
        let stopped = lock.withLock {
            defer {
                input = nil
                staged = []
                stagedStart = 0
            }
            return input
        }
        stopped?.stop()
        publish()
    }

    private func lost(_ problem: String, output isOutput: Bool) {
        report(.soundUnavailable(problem))
        if isOutput {
            lock.withLock { gate.close() }
            perform { [self] in stopOutput() }
        } else {
            lock.withLock { wantsInput = false }
            perform { [self] in stopInput() }
        }
    }

    // Whether the Mac's input runs now, as the policy has it.
    private func followMicrophone() {
        let stops = lock.withLock {
            let time = now()
            guard wantsInput, !policy.captures(at: time), !policy.retriesInput(at: time) else { return false }
            wantsInput = false
            return true
        }
        if stops { perform { [self] in stopInput() } }
    }

    // macOS may have answered since the policy last read it, as for another machine's worker.
    private func ask() {
        guard let host else { return }
        let access = host.microphoneAccess()
        guard access == .undetermined else { return answered(access) }
        Self.logger.notice("macOS asks for the microphone, which the machine's microphone setting needs")
        publish()
        host.requestMicrophoneAccess { [weak self] granted in
            self?.answered(granted ? .granted : .denied)
        }
    }

    private func answered(_ access: MicrophoneAccess) {
        let starts = lock.withLock {
            policy.answered(access)
            let starts = policy.captures(at: now()) && !wantsInput
            if starts { wantsInput = true }
            return starts
        }
        if starts { perform { [self] in startInput() } }
        publish()
    }

    // The gates look at the time while a stream is open or the guest captures.
    func check() {
        let (stopsOutput, active) = lock.withLock { () -> (Bool, Bool) in
            let time = now()
            let stops = gate.check(at: time)
            return (stops, gate.isOpen || wantsInput || policy.isCapturing(at: time))
        }
        if stopsOutput { perform { [self] in stopOutput() } }
        followMicrophone()
        publish()
        if !active {
            lock.withLock {
                timer?.cancel()
                timer = nil
            }
        }
    }

    private func keepTicking() {
        guard let queue else { return }
        lock.withLock {
            guard timer == nil, !isStopped else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
            timer.setEventHandler { [weak self] in self?.check() }
            timer.resume()
            self.timer = timer
        }
    }

    // A change of the settings, the microphone or a Mac device; nothing else reaches the window.
    private func publish() {
        let (output, input) = lock.withLock { (self.output, self.input) }
        let (outputDevice, inputDevice) = (output?.device(), input?.device())
        let changed = lock.withLock { () -> SoundReport? in
            let current = SoundReport(
                settings: settings, microphone: policy.state(at: now()), access: host == nil ? nil : policy.access,
                output: outputDevice, input: inputDevice)
            guard current != reported else { return nil }
            reported = current
            return current
        }
        if let changed { report(.sound(changed)) }
    }
}
