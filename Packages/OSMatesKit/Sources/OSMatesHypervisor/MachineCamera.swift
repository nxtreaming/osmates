import Dispatch
import Foundation
import OSMatesApplication
import OSMatesDomain
import os

// A machine's camera between its USB camera and the Mac's (ADR-0198). @unchecked Sendable: `lock` guards the state,
// and the device's calls under the controller's lock never wait, as the Mac's camera starts on a queue of its own.
final class MachineCamera: USBVideoSource, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")
    // How often the state is looked at while the guest streams: the linger and the retry are counted by it.
    static let tick = Duration.milliseconds(250)

    private let host: HypervisorEngine.CameraHost?
    private let report: @Sendable (MachineEvent) -> Void
    // The host's uptime, which runs on while the guest is held, so a held guest's stream ends.
    private let now: @Sendable () -> Duration
    private let perform: @Sendable (@escaping @Sendable () -> Void) -> Void
    private let queue: DispatchQueue?
    // Guards everything below.
    private let lock = NSLock()
    private var settings: CameraSettings
    private var policy: CameraPolicy
    // What the guest committed, until the device leaves it or resets.
    private var stream: CameraStream?
    // The Mac's camera, for the stream and the device it started with.
    private var capture: HypervisorEngine.CameraHost.Capture?
    private var captureFor: (stream: CameraStream, device: String?)?
    private var isStarting = false
    // The black frame of the stream, which the guest gets while the Mac's camera does not reach it.
    private var blank: (stream: CameraStream, frame: Data)?
    private var frames: UInt64 = 0
    private var reported: CameraReport?
    private var timer: DispatchSourceTimer?
    private var isStopped = false

    // Without `perform`, the Mac's camera starts and stops on a queue of the camera's own, which also ticks.
    init(
        settings: CameraSettings, host: HypervisorEngine.CameraHost?,
        report: @escaping @Sendable (MachineEvent) -> Void,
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
            let queue = DispatchQueue(label: "com.osmates.hypervisor.camera", qos: .userInitiated)
            self.perform = { work in queue.async(execute: work) }
            self.queue = queue
        }
        policy = CameraPolicy(setting: settings.on, access: host?.access() ?? .undetermined)
        if host == nil {
            policy.setHasCamera(false)
        }
    }

    var isOn: Bool {
        lock.withLock { settings.on }
    }

    // What the window shows from the start.
    func announce() {
        publish()
    }

    // The person's settings; turning the camera on asks macOS at once, and another camera of the Mac's starts afresh.
    func set(_ settings: CameraSettings) {
        change { time in
            let asks = settings.on != self.settings.on && policy.set(settings.on)
            if settings.device != self.settings.device {
                policy.deviceChanged()
            }
            self.settings = settings
            return asks
        }
    }

    // Whether an agent's lease drives the machine: the guest gets black frames while one does.
    func setAgentDrives(_ drives: Bool) {
        change { time in
            drives != policy.agentDrives && policy.setAgentDrives(drives, at: time)
        }
    }

    // `body` runs under the lock with macOS's answer read, and tells whether to ask macOS.
    private func change(_ body: (Duration) -> Bool) {
        let access = host?.access()
        let asks = lock.withLock {
            let time = now()
            if let access, policy.state(at: time) != .asking {
                policy.answered(access)
            }
            return body(time)
        }
        if asks { perform { [self] in ask() } }
        follow()
        publish()
    }

    // MARK: - The device's calls

    func streamStarted(_ stream: CameraStream, reading: Bool) {
        let asks = lock.withLock { () -> Bool in
            self.stream = stream
            return reading && policy.guestReads(at: now())
        }
        if asks { perform { [self] in ask() } }
        perform { [self] in makeBlank(for: stream) }
        follow()
        keepTicking()
    }

    func streamStopped() {
        let had = lock.withLock { () -> Bool in
            defer { stream = nil }
            policy.guestStopped()
            return stream != nil
        }
        guard had else { return }
        follow()
    }

    // The Mac's newest frame while the policy streams it, the stream's black frame otherwise.
    func frame() -> Data? {
        let (frame, asks, follows) = lock.withLock { () -> (Data?, Bool, Bool) in
            guard let stream else { return (nil, false, false) }
            let time = now()
            let asks = policy.guestReads(at: time)
            var frame: Data?
            if policy.captures(at: time), let capture, captureFor?.stream == stream {
                frame = capture.newest()
            }
            if frame == nil, let blank, blank.stream == stream {
                frame = blank.frame
            }
            if frame != nil { frames += 1 }
            let wanted = policy.captures(at: time) || policy.retries(at: time)
            return (frame, asks, wanted != (capture != nil || isStarting))
        }
        // Off the vCPU, which holds the controller's lock.
        if asks { perform { [self] in ask() } }
        if follows { follow() }
        return frame
    }

    // MARK: - Status

    func status() -> CameraStatus {
        let access = host?.access()
        let device = lock.withLock { capture?.device }
        return lock.withLock {
            let time = now()
            if let access, policy.state(at: time) != .asking {
                policy.answered(access)
            }
            let state = policy.state(at: time)
            return CameraStatus(
                settings: settings, state: state, access: host == nil ? nil : policy.access, stream: stream,
                frames: frames, device: state == .live ? device : nil)
        }
    }

    // The machine ended: the Mac's camera stops.
    func stop() {
        let (capture, timer) = lock.withLock {
            isStopped = true
            defer {
                self.capture = nil
                captureFor = nil
                self.timer = nil
            }
            return (self.capture, self.timer)
        }
        timer?.cancel()
        capture?.stop()
    }

    // MARK: - The Mac's camera

    // Starts or stops the Mac's camera, on the camera's queue, as the policy and the stream want it.
    private func follow() {
        perform { [self] in
            let (starts, stops) = lock.withLock { () -> (Bool, HypervisorEngine.CameraHost.Capture?) in
                let time = now()
                let wanted =
                    host != nil && !isStopped && stream != nil
                    && (policy.captures(at: time) || policy.retries(at: time))
                let matches = captureFor.map { $0.stream == stream && $0.device == settings.device } ?? false
                var stops: HypervisorEngine.CameraHost.Capture?
                if capture != nil, !wanted || !matches {
                    stops = capture
                    capture = nil
                    captureFor = nil
                }
                let starts = wanted && capture == nil && !isStarting
                if starts { isStarting = true }
                return (starts, stops)
            }
            if let stops {
                stops.stop()
                Self.logger.notice("The machine's camera stopped the Mac's camera")
            }
            if starts { start() }
            publish()
        }
    }

    // On the camera's queue: AVFoundation's start waits for the camera.
    private func start() {
        guard let host,
            let (stream, device) = lock.withLock({ () -> (CameraStream, String?)? in
                guard let stream else {
                    isStarting = false
                    return nil
                }
                return (stream, settings.device)
            })
        else { return }
        do {
            let started = try host.start(device, stream) { [weak self] problem in self?.lost(problem) }
            let keeps = lock.withLock {
                isStarting = false
                let time = now()
                guard !isStopped, self.stream == stream, settings.device == device,
                    policy.captures(at: time) || policy.retries(at: time)
                else { return false }
                capture = started
                captureFor = (stream, device)
                policy.cameraStarted()
                return true
            }
            if keeps {
                Self.logger.notice(
                    "The machine's camera streams \(started.device, privacy: .public) as \(stream.description, privacy: .public)"
                )
            } else {
                started.stop()
            }
        } catch {
            lock.withLock {
                isStarting = false
                policy.cameraFailed(at: now())
            }
            Self.logger.error("The Mac's camera did not start: \(String(describing: error), privacy: .public)")
        }
        keepTicking()
        publish()
    }

    // The Mac's camera ended by itself, as when it was unplugged; it is tried again while the guest streams.
    private func lost(_ problem: String) {
        let ended = lock.withLock { () -> HypervisorEngine.CameraHost.Capture? in
            defer {
                capture = nil
                captureFor = nil
            }
            policy.cameraFailed(at: now())
            return capture
        }
        ended?.stop()
        Self.logger.error("The Mac's camera stopped: \(problem, privacy: .public)")
        keepTicking()
        publish()
    }

    private func makeBlank(for stream: CameraStream) {
        let frame = host?.blank(stream) ?? Self.blank(stream)
        lock.withLock {
            guard let frame, self.stream == stream else { return }
            blank = (stream, frame)
        }
    }

    // Black in YUY2 is Y 16 and Cb, Cr 128 (BT.601's limited range). MJPEG's needs the host's encoder.
    static func blank(_ stream: CameraStream) -> Data? {
        guard stream.format == .yuy2 else { return nil }
        return Data([UInt8]([16, 128, 16, 128]).repeated(stream.width * stream.height / 2))
    }

    private func ask() {
        guard let host else { return }
        host.requestAccess { [weak self] granted in
            self?.answered(granted ? .granted : .denied)
        }
    }

    private func answered(_ access: CameraAccess) {
        lock.withLock { policy.answered(access) }
        follow()
    }

    // The linger and the retry are looked at while a stream is committed or the Mac's camera runs.
    func check() {
        let active = lock.withLock { stream != nil || capture != nil || isStarting }
        follow()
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
            let interval = Int(Self.tick / .milliseconds(1))
            timer.schedule(deadline: .now() + .milliseconds(interval), repeating: .milliseconds(interval))
            timer.setEventHandler { [weak self] in self?.check() }
            timer.resume()
            self.timer = timer
        }
    }

    // A change of the settings, the state or the Mac's camera; nothing else reaches the window.
    private func publish() {
        let device = lock.withLock { capture?.device }
        let changed = lock.withLock { () -> CameraReport? in
            let state = policy.state(at: now())
            let current = CameraReport(
                settings: settings, state: state, access: host == nil ? nil : policy.access,
                device: state == .live ? device : nil)
            guard current != reported else { return nil }
            reported = current
            return current
        }
        if let changed { report(.camera(changed)) }
    }
}

extension Array {
    fileprivate func repeated(_ count: Int) -> [Element] {
        Array([[Element]](repeating: self, count: count).joined())
    }
}
