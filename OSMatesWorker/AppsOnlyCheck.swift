#if DEBUG
    import AppKit
    import CryptoKit
    import IOSurface
    import OSMatesApplication
    import OSMatesDomain
    import OSMatesHypervisor
    import OSMatesPresentation
    import OSMatesSeamlessWire

    // The guest checks' channel into a Debug worker's apps-only view (ADR-0249 point 16), driven through the
    // `AppsOnlyCheck` default of com.osmates.OSMates.Worker, a dictionary by machine id whose value is `<sequence>
    // <command> <arguments>`. Each answer is a JSON line in the file `open` names. It types and clicks through a host's
    // own path, as that host's events come, and never posts an event; it measures the frames the hosts get.
    @MainActor
    final class AppsOnlyCheck {
        typealias Host = AppsOnlyState.Host

        private struct Waiting {
            var window: UInt64
            var since: ContinuousClock.Instant
            var before: Data
            var crop: DisplayRect
        }

        private struct Counts {
            var shown = 0
            var held = 0
            var black = 0
        }

        // A restore through a host, and when each step after it came: the agent's answers to the restore and the focus
        // after it, the first list with the window restored, the first frame the hosts got with it shown, the first
        // frame whose crop changed from the one before the request, and the host's report of its Mac window shown.
        private struct Restore {
            var window: UInt64
            var asked: ContinuousClock.Instant
            var crop: DisplayRect?
            var before: Data?
            var restored: Duration?
            var focused: Duration?
            var listed: Duration?
            var frame: Duration?
            var black = false
            var changed: Duration?
            var shown: Duration?
        }

        private let machine: VirtualMachineID
        private weak var controller: AppsOnlyController?
        private let log: (String) -> Void
        private var commands: AppsOnlyCheckCommands?
        private var lastLine: String?
        private var results: URL?

        private var latest: DisplaySurfaceFrame?
        private var expected: UInt64?
        private var waiting: Waiting?
        private var latencies: [Duration] = []
        private var missed = 0
        private var counts: [UInt64: Counts] = [:]
        private var restores: [Restore] = []
        private var events: [(at: Date, what: String)] = []
        // When each input went to the machine, in nanoseconds of mach_absolute_time, which a screen recording of the
        // windows shares; whether it held a key or button going down.
        private var handed: [(nanoseconds: UInt64, down: Bool)] = []
        // Far from the serials a host gives its own keys.
        private var serial: UInt64 = 1 << 62

        nonisolated static let key = "AppsOnlyCheck"
        static let inputLimit = Duration.seconds(1)
        static let keyHold = Duration.milliseconds(30)
        static let restoreLimit = Duration.seconds(3)
        static let mostEvents = 1000

        init(machine: VirtualMachineID, controller: AppsOnlyController, log: @escaping (String) -> Void) {
            self.machine = machine
            self.controller = controller
            self.log = log
            // A command left from an earlier run does nothing.
            lastLine = Self.line(for: machine)
            commands = AppsOnlyCheckCommands { [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.read() } }
            }
        }

        func stop() {
            commands = nil
        }

        private static func line(for machine: VirtualMachineID) -> String? {
            UserDefaults.standard.dictionary(forKey: key)?[machine.description] as? String
        }

        private func read() {
            guard let line = Self.line(for: machine), line != lastLine else { return }
            lastLine = line
            guard let parsed = AppsOnlyCheckCommand.parse(line) else { return }
            Task {
                var answer: [String: Any] = ["sequence": parsed.sequence, "command": line]
                do {
                    answer.merge(try await perform(parsed.command.get())) { $1 }
                    answer["ok"] = true
                } catch {
                    answer["ok"] = false
                    answer["error"] = String(describing: error)
                }
                write(answer)
            }
        }

        // MARK: - Commands

        private func perform(_ command: AppsOnlyCheckCommand) async throws -> [String: Any] {
            guard let controller else { throw AppsOnlyCheckRefusal(what: "the view is gone") }
            switch command {
            case .open(let path):
                results = URL(filePath: path)
                (latencies, missed, counts, restores) = ([], 0, [:], [])
                (expected, waiting) = (nil, nil)
                return ["opened": path]
            case .state:
                return state(of: controller)
            case .launch(let app):
                try await controller.openForCheck(app)
                return [:]
            case .type(let window, let text):
                return ["typed": try await typeText(text, into: window, of: controller)]
            case .click(let window, let x, let y):
                try await click(window, at: DisplayPoint(x: x, y: y), of: controller)
                return [:]
            case .minimise(let window):
                try act(.minimize, on: window, of: controller)
                return [:]
            case .restore(let window):
                var restore = Restore(window: window, asked: .now)
                if let crop = controller.state.shownWindows.first(where: { $0.spec.id == window })?.spec.crop,
                    let latest
                {
                    restore.crop = crop
                    restore.before =
                        read(latest) { bytes, bytesPerRow in
                            AppsOnlyCheckPixels.copy(bytes, bytesPerRow: bytesPerRow, of: crop)
                        } ?? nil
                }
                restores.append(restore)
                try act(.restore, on: window, of: controller)
                return [:]
            case .close(let window):
                try act(.close, on: window, of: controller)
                return [:]
            case .report:
                return report()
            case .watch:
                return try Self.object(await controller.runnerForCheck.watchDesktop(after: nil, waiting: .zero))
            case .apps:
                return try Self.object(await controller.runnerForCheck.guestApps(after: nil, waiting: .zero))
            case .icon(let app):
                let icon = try await controller.runnerForCheck.guestAppIcon(app)
                return [
                    "width": icon.width, "height": icon.height, "hash": icon.hash,
                    "pixelsHash": SHA256.hash(data: icon.pixels).map { String(format: "%02x", $0) }.joined(),
                ]
            case .act(let window, let action):
                return try Self.object(await controller.runnerForCheck.act(onGuestWindow: window, action))
            case .arrange(let order):
                return ["generation": try await controller.runnerForCheck.arrangeDesktop(order)]
            case .typeDesktop(let text):
                return ["typed": try await typeDesktop(text, of: controller)]
            case .marks:
                defer { handed = [] }
                return ["handed": handed.map { ["ns": $0.nanoseconds, "down": $0.down] }]
            case .events:
                let format = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
                return ["events": events.map { ["at": $0.at.formatted(format), "what": $0.what] }]
            }
        }

        // MARK: - What the view did

        func note(_ what: String) {
            events.append((Date(), what))
            if events.count > Self.mostEvents {
                events.removeFirst(events.count - Self.mostEvents)
            }
        }

        // The agent answered a window's action the view asked.
        func acted(on window: UInt64, _ action: GuestWindowAction, done: Bool?) {
            let now = ContinuousClock.now
            for index in restores.indices where restores[index].window == window {
                guard now - restores[index].asked < Self.restoreLimit else { continue }
                switch action {
                case .restore where restores[index].restored == nil:
                    restores[index].restored = restores[index].asked.duration(to: now)
                case .focus where restores[index].focused == nil:
                    restores[index].focused = restores[index].asked.duration(to: now)
                default:
                    break
                }
            }
            if done != true {
                note("windows/act \(action) on \(window): \(done.map { "done \($0)" } ?? "failed")")
            }
        }

        // A list from the agent's watch.
        func listed(_ list: GuestWindowList) {
            let now = ContinuousClock.now
            for index in restores.indices where restores[index].listed == nil {
                guard now - restores[index].asked < Self.restoreLimit,
                    let window = list.window(restores[index].window), window.state != .minimized
                else { continue }
                restores[index].listed = restores[index].asked.duration(to: now)
            }
        }

        // A host's report of its Mac windows.
        func hostReported(_ windows: [AppWindowReport]) {
            let now = ContinuousClock.now
            for index in restores.indices where restores[index].shown == nil {
                guard now - restores[index].asked < Self.restoreLimit,
                    let report = windows.first(where: { $0.id == restores[index].window }),
                    !report.isMiniaturized, report.isVisible
                else { continue }
                restores[index].shown = restores[index].asked.duration(to: now)
            }
        }

        private static func object(_ value: some Encodable) throws -> [String: Any] {
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any] ?? [:]
        }

        static func machNanoseconds() -> UInt64 {
            var base = mach_timebase_info_data_t()
            mach_timebase_info(&base)
            return mach_absolute_time() * UInt64(base.numer) / UInt64(base.denom)
        }

        // Each key down and up straight into the machine's keyboard, as the machine window's input hands them, one
        // every 150 ms so a screen recording tells each one's frame apart.
        private func typeDesktop(_ text: String, of controller: AppsOnlyController) async throws -> Int {
            var typed = 0
            for character in text {
                guard let key = Key(rawValue: character == " " ? "space" : String(character)) else {
                    throw AppsOnlyCheckRefusal(what: "no key types \(character)")
                }
                handed.append((Self.machNanoseconds(), true))
                controller.keysForCheck(.down(key))
                try await Task.sleep(for: Self.keyHold)
                handed.append((Self.machNanoseconds(), false))
                controller.keysForCheck(.up(key))
                typed += 1
                try await Task.sleep(for: .milliseconds(150))
            }
            return typed
        }

        private func state(of controller: AppsOnlyController) -> [String: Any] {
            let state = controller.state
            let mode =
                switch state.phase {
                case .off: "off"
                case .starting: "starting"
                case .on: state.cover.map { "covered \($0)" } ?? "on"
                }
            let windows = state.shownWindows.map { shown -> [String: Any] in
                let frame = shown.spec.frame
                return [
                    "handle": shown.spec.id, "app": shown.app, "host": Self.name(of: shown.host),
                    "title": shown.spec.title, "minimized": shown.spec.minimized,
                    "frame": [frame.x, frame.y, frame.width, frame.height],
                    "crop": [shown.spec.crop.x, shown.spec.crop.y, shown.spec.crop.width, shown.spec.crop.height],
                ]
            }
            var answer: [String: Any] = ["mode": mode, "windows": windows, "sessions": state.sessions.sorted()]
            answer["frames"] = state.framesOn
            answer["reports"] = state.reports.flatMap { host, reports in
                reports.values.map { report -> [String: Any] in
                    [
                        "host": Self.name(of: host), "handle": report.id, "visible": report.isVisible,
                        "miniaturized": report.isMiniaturized, "key": report.isKey,
                    ]
                }
            }
            answer["key"] = state.keyAppWindow
            answer["reason"] = state.reason
            return answer
        }

        static func name(of host: Host) -> String {
            switch host {
            case .worker: "worker"
            case .launcher(let app): "launcher \(app)"
            }
        }

        private func host(of window: UInt64, in controller: AppsOnlyController) throws -> Host {
            guard let shown = controller.state.shownWindows.first(where: { $0.spec.id == window }) else {
                throw AppsOnlyCheckRefusal(what: "no app window \(window)")
            }
            return shown.host
        }

        // Each key down and up as its host sends it, one after the other once the window showed the last.
        private func typeText(_ text: String, into window: UInt64, of controller: AppsOnlyController) async throws
            -> Int
        {
            let host = try host(of: window, in: controller)
            var typed = 0
            for character in text {
                guard let key = Key(rawValue: character == " " ? "space" : String(character)),
                    let code = MacKeyCodes.code(of: key)
                else { throw AppsOnlyCheckRefusal(what: "no key types \(character)") }
                expected = window
                for kind in [WireKey.Kind.down, .up] {
                    serial += 1
                    let wire = WireKey(
                        serial: serial, kind: kind, keyCode: code, modifiers: 0, characters: String(character),
                        isRepeat: false, window: window)
                    controller.received(.key(wire), from: host)
                    try await Task.sleep(for: Self.keyHold)
                }
                typed += 1
                try await settle()
            }
            return typed
        }

        // A press and its release at the display's pixel, as the host's pointer sends them.
        private func click(_ window: UInt64, at pixel: DisplayPoint, of controller: AppsOnlyController) async throws {
            let host = try host(of: window, in: controller)
            guard let layout = controller.state.layout else { throw AppsOnlyCheckRefusal(what: "no layout") }
            let point = layout.macPoint(of: pixel)
            controller.received(.pointer(WirePointer(kind: .move, x: point.x, y: point.y, window: window)), from: host)
            expected = window
            for kind in [WirePointer.Kind.down, .up] {
                let pointer = WirePointer(kind: kind, button: 0, x: point.x, y: point.y, window: window, clickCount: 1)
                controller.received(.pointer(pointer), from: host)
                try await Task.sleep(for: Self.keyHold)
            }
            try await settle()
        }

        private func act(_ action: WireWindowAction, on window: UInt64, of controller: AppsOnlyController) throws {
            controller.received(.act(window: window, action: action), from: try host(of: window, in: controller))
        }

        private func settle() async throws {
            let deadline = ContinuousClock.now + Self.inputLimit + .milliseconds(100)
            while waiting != nil || expected != nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            if waiting != nil || expected != nil {
                missed += 1
                (waiting, expected) = (nil, nil)
            }
        }

        // MARK: - Frames and inputs

        // The worker handed the machine an input: the next frame whose crop of the window changed shows it.
        func inputHanded(down: Bool = true) {
            if results != nil {
                handed.append((Self.machNanoseconds(), down))
            }
            guard results != nil, let window = expected, waiting == nil else { return }
            expected = nil
            guard let latest, let crop = shownCrop(of: window) else { return }
            let before = read(latest) { bytes, bytesPerRow in
                AppsOnlyCheckPixels.copy(bytes, bytesPerRow: bytesPerRow, of: crop)
            }
            guard let before = before ?? nil else { return }
            waiting = Waiting(window: window, since: .now, before: before, crop: crop)
        }

        func frame(_ frame: DisplaySurfaceFrame, heldBy held: Set<Host>) {
            latest = frame
            guard results != nil, let controller else { return }
            let now = ContinuousClock.now
            for shown in controller.state.shownWindows where !shown.spec.minimized && shown.spec.crop.width > 0 {
                let window = shown.spec.id
                guard !held.contains(shown.host) else {
                    counts[window, default: Counts()].held += 1
                    continue
                }
                let black =
                    read(frame) { bytes, bytesPerRow in
                        AppsOnlyCheckPixels.isBlack(bytes, bytesPerRow: bytesPerRow, in: shown.spec.crop)
                    } ?? false
                counts[window, default: Counts()].shown += 1
                if black {
                    counts[window, default: Counts()].black += 1
                }
                followRestores(of: window, in: frame, at: now, black: black)
                guard let waiting, waiting.window == window else { continue }
                guard now - waiting.since <= Self.inputLimit else {
                    missed += 1
                    self.waiting = nil
                    continue
                }
                let width =
                    read(frame) { bytes, bytesPerRow in
                        AppsOnlyCheckPixels.changedWidth(
                            from: waiting.before, to: bytes, bytesPerRow: bytesPerRow, in: waiting.crop)
                    } ?? 0
                if width >= AppsOnlyCheckPixels.changeWidth {
                    latencies.append(waiting.since.duration(to: now))
                    self.waiting = nil
                }
            }
        }

        private func followRestores(
            of window: UInt64, in frame: DisplaySurfaceFrame, at now: ContinuousClock.Instant, black: Bool
        ) {
            for index in restores.indices where restores[index].window == window {
                let restore = restores[index]
                guard now - restore.asked < Self.restoreLimit else { continue }
                if restore.frame == nil {
                    restores[index].frame = restore.asked.duration(to: now)
                    restores[index].black = black
                }
                guard restore.changed == nil, let before = restore.before, let crop = restore.crop else { continue }
                let width =
                    read(frame) { bytes, bytesPerRow in
                        AppsOnlyCheckPixels.changedWidth(from: before, to: bytes, bytesPerRow: bytesPerRow, in: crop)
                    } ?? 0
                if width >= AppsOnlyCheckPixels.changeWidth {
                    restores[index].changed = restore.asked.duration(to: now)
                }
            }
        }

        private func shownCrop(of window: UInt64) -> DisplayRect? {
            controller?.state.shownWindows.first { $0.spec.id == window && !$0.spec.minimized }?.spec.crop
        }

        private func read<Value>(
            _ frame: DisplaySurfaceFrame, _ body: (UnsafeRawBufferPointer, Int) -> Value
        ) -> Value? {
            let surface = frame.surface
            guard surface.lock(options: .readOnly, seed: nil) == kIOReturnSuccess else { return nil }
            defer { surface.unlock(options: .readOnly, seed: nil) }
            let bytes = UnsafeRawBufferPointer(start: surface.baseAddress, count: surface.allocationSize)
            return body(bytes, surface.bytesPerRow)
        }

        // MARK: - The report

        private func report() -> [String: Any] {
            let milliseconds = { (duration: Duration?) -> Double in
                guard let duration else { return -1 }
                let (seconds, attoseconds) = duration.components
                return Double(seconds) * 1000 + Double(attoseconds) / 1e15
            }
            let sorted = counts.sorted { $0.key < $1.key }
            let windows = sorted.map { window, count -> [String: Any] in
                ["handle": window, "shown": count.shown, "held": count.held, "black": count.black]
            }
            let (median, p95, most) = (
                milliseconds(AppsOnlyCheckPixels.percentile(50, of: latencies)),
                milliseconds(AppsOnlyCheckPixels.percentile(95, of: latencies)), milliseconds(latencies.max())
            )
            let latency: [String: Any] = [
                "count": latencies.count, "missed": missed, "median": median, "p95": p95, "max": most,
            ]
            let text = [
                "Apps-only check, Debug build",
                "input to frame, ms: median \(median), p95 \(p95), max \(most), of \(latencies.count), \(missed) missed",
                "frames shown/held/black by window: "
                    + sorted.map { "\($0.key) \($0.value.shown)/\($0.value.held)/\($0.value.black)" }
                    .joined(separator: ", "),
                "restores to the first frame, ms: "
                    + restores.filter { $0.frame != nil }.map {
                        "\(Int(milliseconds($0.frame)))\($0.black ? " black" : "")"
                    }
                    .joined(separator: ", "),
            ].joined(separator: "\n")
            log(text)
            return [
                "report": text, "windows": windows, "latency": latency,
                "restores": restores.map { restore in
                    [
                        "handle": restore.window, "ms": milliseconds(restore.frame), "black": restore.black,
                        "restored": milliseconds(restore.restored), "focused": milliseconds(restore.focused),
                        "listed": milliseconds(restore.listed), "changed": milliseconds(restore.changed),
                        "shown": milliseconds(restore.shown),
                    ] as [String: Any]
                },
            ]
        }

        // One JSON line an answer; guest titles are only here, escaped by JSON.
        private func write(_ object: [String: Any]) {
            guard let results, JSONSerialization.isValidJSONObject(object),
                var line = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            else { return }
            line.append(0x0A)
            if let handle = try? FileHandle(forWritingTo: results) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: line)
            } else {
                try? line.write(to: results)
            }
        }
    }

    // Each change of the default, on whatever thread the defaults system tells it.
    nonisolated private final class AppsOnlyCheckCommands: NSObject, Sendable {
        nonisolated(unsafe) private var observation: NSKeyValueObservation?

        init(changed: @escaping @Sendable () -> Void) {
            super.init()
            observation = UserDefaults.standard.observe(\.appsOnlyCheck) { _, _ in changed() }
        }
    }

    extension UserDefaults {
        @objc(AppsOnlyCheck) nonisolated dynamic fileprivate var appsOnlyCheck: [String: Any]? {
            dictionary(forKey: AppsOnlyCheck.key)
        }
    }
#endif
