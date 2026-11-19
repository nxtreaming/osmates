#if DEBUG
    import AppKit
    import OSMatesApplication
    import OSMatesDomain
    import OSMatesGuestAgent
    import OSMatesHypervisor
    import OSMatesPlatform
    import OSMatesPresentation
    import ScreenCaptureKit
    import Synchronization
    import os

    // The newest agent connection of the machine, which the engine's composition root hands over as it connects.
    nonisolated final class SpikeAgent: Sendable {
        private let newest = Mutex<GuestAgentClient?>(nil)

        func take(_ connection: GuestAgentConnection) {
            guard let client = connection.agent as? GuestAgentClient else { return }
            newest.withLock { $0 = client }
        }

        var client: GuestAgentClient? {
            newest.withLock { $0?.isConnected == true ? $0 : nil }
        }
    }

    // The app window spike of ADR-0202, driven through the `SpikeAppWindow` default.
    final class AppWindowSpike: NSObject {
        enum Measured: String {
            case machine, app, key
        }

        private let machine: VirtualMachineSpec
        private let view: any HypervisorDisplayView
        private let keys: @Sendable (KeyTransition) -> Void
        private let agent: SpikeAgent
        private let machineWindow: () -> NSWindow?
        private let logger = Logger(subsystem: "com.osmates.OSMates", category: "app-window")
        private var commands: SpikeCommands?
        private var lastCommand: String?

        private var results: URL?
        private var app: AppWindowApp?
        private var appWindow: NSWindow?
        private var appView: (any DisplayCompanionView)?
        private var keyWindow: NSWindow?
        private var keyView: (any DisplayCompanionView)?
        private var watching: Task<Void, Never>?
        private var list: AppWindowList?
        private var crop: DisplayRect?
        private var router: KeyRouter<NSEvent>
        private var monitor: LocalEventMonitor?
        private var mover:
            (
                link: CADisplayLink, origin: NSPoint, started: CFTimeInterval, until: CFTimeInterval,
                points: CGFloat
            )?
        private var moves = 0

        private var trial = "app"
        private var measured = Measured.app
        private var latency = InputLatency(clock: ContinuousClock())
        private var lastShown: [Measured: ShownFrame] = [:]
        private var baseline: (image: CGImage, region: DisplayRect)?
        private var voided: Set<String> = []
        private var blackFrames: [String: Int] = [:]
        private var framesShown: [String: Int] = [:]
        private var imageTimes: [Duration] = []
        private var keyingTimes: [Duration] = []
        private var woke: [AppWindowList.Woke: Int] = [:]
        private var cropAsked: (rect: DisplayRect, at: ContinuousClock.Instant)?
        private var cropLags: [Duration] = []
        private var restoredAt: ContinuousClock.Instant?
        private var restores: [(latency: Duration, isBlack: Bool)] = []

        init(
            machine: VirtualMachineSpec, view: any HypervisorDisplayView,
            keys: @escaping @Sendable (KeyTransition) -> Void, style: ShortcutProfile?, agent: SpikeAgent,
            machineWindow: @escaping () -> NSWindow?
        ) {
            self.machine = machine
            self.view = view
            self.keys = keys
            self.agent = agent
            self.machineWindow = machineWindow
            router = KeyRouter(style: style, system: .windows, watchesReleaseChord: false)
            super.init()
            // A command left from an earlier run does nothing.
            lastCommand = Self.command(for: machine.id)
            commands = SpikeCommands { [weak self] in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.read() } }
            }
        }

        private static func command(for machine: VirtualMachineID) -> String? {
            UserDefaults.standard.dictionary(forKey: "SpikeAppWindow")?[machine.description] as? String
        }

        private func read() {
            guard let command = Self.command(for: machine.id), command != lastCommand else { return }
            lastCommand = command
            let words = command.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard words.count >= 2, let sequence = Int(words[0]) else { return }
            Task { await run(sequence, words[1], Array(words.dropFirst(2)), line: command) }
        }

        // MARK: - Commands

        private func run(_ sequence: Int, _ command: String, _ arguments: [String], line: String) async {
            var result: [String: Any] = ["sequence": sequence, "command": command]
            do {
                result.merge(try await perform(command, arguments, line: line)) { $1 }
                result["ok"] = true
            } catch {
                result["ok"] = false
                result["error"] = String(describing: error)
            }
            write(result)
        }

        nonisolated enum Failure: Error, CustomStringConvertible {
            case wrong(String)

            var description: String {
                switch self {
                case .wrong(let what): what
                }
            }
        }

        private func perform(_ command: String, _ arguments: [String], line: String) async throws -> [String: Any] {
            switch (command, arguments.count) {
            case ("open", 3...):
                let mode = arguments[1]
                guard mode == "crop" || mode == "key" else { throw Failure.wrong("open takes crop or key") }
                // The results file is the rest of the line, which may hold spaces.
                let path = line.split(separator: " ", maxSplits: 4).dropFirst(4).first.map(String.init) ?? ""
                return try open(arguments[0], keyed: mode == "key", results: URL(filePath: path))
            case ("close", 0):
                close()
                return [:]
            case ("trial", 2):
                guard let view = Measured(rawValue: arguments[1]) else {
                    throw Failure.wrong("a trial measures machine, app or key")
                }
                _ = latency.expire(at: .now + latency.limit + .seconds(1))
                (trial, measured, baseline) = (arguments[0], view, nil)
                return ["trial": trial, "measures": view.rawValue]
            case ("machine-window", 1):
                guard let window = machineWindow() else { throw Failure.wrong("no machine window") }
                if arguments[0] == "hide" {
                    window.orderOut(nil)
                } else {
                    window.orderFrontRegardless()
                }
                return ["visible": window.isVisible]
            case ("front", 0):
                appWindow?.orderFrontRegardless()
                keyWindow?.orderFrontRegardless()
                return [:]
            case ("type", 1...):
                return try await type(arguments.joined(separator: " "))
            case ("click", 2):
                guard let x = Int(arguments[0]), let y = Int(arguments[1]) else { throw Failure.wrong("click x y") }
                return try await click(DisplayPoint(x: x, y: y))
            case ("move", 2):
                guard let seconds = Double(arguments[0]), let points = Double(arguments[1]) else {
                    throw Failure.wrong("move seconds points")
                }
                return try move(for: seconds, by: points)
            case ("minimise", 0):
                guard let appWindow else { throw Failure.wrong("no app window") }
                appWindow.miniaturize(nil)
                return [:]
            case ("restore", 0):
                guard let appWindow else { throw Failure.wrong("no app window") }
                appWindow.deminiaturize(nil)
                return [:]
            case ("hit", 2):
                guard let x = Int(arguments[0]), let y = Int(arguments[1]) else { throw Failure.wrong("hit x y") }
                return try await hit(DisplayPoint(x: x, y: y))
            case ("capture", 0):
                return try await capture()
            case ("report", 0):
                return report()
            default:
                throw Failure.wrong("unknown command \(command) with \(arguments.count) arguments")
            }
        }

        // MARK: - The windows

        private func open(_ image: String, keyed: Bool, results: URL) throws -> [String: Any] {
            let app = AppWindowApp.image(image)
            guard app.isValid else { throw Failure.wrong("an image name without a folder") }
            close()
            self.app = app
            self.results = results
            latency = InputLatency(clock: ContinuousClock())
            (voided, blackFrames, framesShown, imageTimes, keyingTimes, woke, cropLags, restores) =
                ([], [:], [:], [], [], [:], [], [])
            observe(view as? any DisplayCompanionView, as: .machine)
            if keyed {
                openKeyWindow()
            }
            watchMonitor()
            watching = Task { [weak self] in await self?.watch() }
            return ["machine": machine.name, "keyed": keyed]
        }

        private func close() {
            watching?.cancel()
            watching = nil
            stopMoving()
            monitor?.remove()
            monitor = nil
            (view as? any DisplayCompanionView)?.onShown = nil
            for window in [appWindow, keyWindow].compactMap(\.self) {
                window.contentView?.removeFromSuperview()
                window.orderOut(nil)
            }
            NotificationCenter.default.removeObserver(self)
            (appWindow, appView, keyWindow, keyView, list, crop, cropAsked, restoredAt) =
                (nil, nil, nil, nil, nil, nil, nil, nil)
            lastShown = [:]
        }

        private func observe(_ view: (any DisplayCompanionView)?, as kind: Measured) {
            view?.onShown = { [weak self] frame in self?.shown(frame, by: kind) }
        }

        // The Mac window stays where it is while its crop follows the guest window.
        private func openAppWindow(_ rect: DisplayRect, title: String) {
            let companion = view.companion(.crop(rect))
            let scale = machineWindow()?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
            let size = NSSize(width: CGFloat(rect.width) / scale, height: CGFloat(rect.height) / scale)
            let window = SpikeWindow(
                contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .miniaturizable],
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.tabbingMode = .disallowed
            window.collectionBehavior = [.canJoinAllSpaces]
            window.ignoresMouseEvents = true
            window.contentView = companion
            window.title = title
            window.subtitle = machine.name
            if let visible = NSScreen.main?.visibleFrame {
                window.setFrameTopLeftPoint(NSPoint(x: visible.maxX - window.frame.width - 24, y: visible.maxY - 24))
            }
            observe(companion, as: .app)
            NotificationCenter.default.addObserver(
                self, selector: #selector(deminiaturized), name: NSWindow.didDeminiaturizeNotification, object: window)
            window.orderFrontRegardless()
            (appWindow, appView, crop) = (window, companion, rect)
        }

        private func openKeyWindow() {
            let companion = view.companion(.keyed)
            let size = displaySize ?? (machine.display?.width ?? 2880, machine.display?.height ?? 1800)
            let scale = machineWindow()?.backingScaleFactor ?? 2
            let window = SpikeWindow(
                contentRect: NSRect(
                    x: NSScreen.main?.visibleFrame.minX ?? 0, y: NSScreen.main?.visibleFrame.minY ?? 0,
                    width: CGFloat(size.width) / scale, height: CGFloat(size.height) / scale),
                styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.ignoresMouseEvents = true
            window.collectionBehavior = [.canJoinAllSpaces]
            window.contentView = companion
            observe(companion, as: .key)
            window.orderFrontRegardless()
            (keyWindow, keyView) = (window, companion)
        }

        @objc private func deminiaturized(_ notification: Notification) {
            restoredAt = .now
        }

        // A real event that reaches a spike window, or a key while the worker is active, voids the running trial.
        private func watchMonitor() {
            let mask: NSEvent.EventTypeMask = [
                .keyDown, .keyUp, .leftMouseDown, .leftMouseUp, .rightMouseDown, .otherMouseDown, .scrollWheel,
                .leftMouseDragged,
            ]
            monitor = LocalEventMonitor(matching: mask, owner: self) { spike, event in
                let isSpikes = event.window.map { $0 === spike.appWindow || $0 === spike.keyWindow } ?? false
                if isSpikes || [.keyDown, .keyUp].contains(event.type) {
                    spike.voided.insert(spike.trial)
                    spike.logger.notice("voided \(spike.trial, privacy: .public)")
                    spike.write(["voided": spike.trial])
                }
                return event
            }
        }

        // MARK: - The agent's frames

        private func watch() async {
            var generation: UInt64?
            while !Task.isCancelled, let app {
                guard let client = agent.client else {
                    try? await Task.sleep(for: .seconds(1))
                    continue
                }
                do {
                    let list = try await client.watchWindows(of: app, after: generation, waiting: .seconds(5))
                    generation = list.generation
                    take(list)
                } catch is CancellationError {
                    return
                } catch {
                    logger.notice("windows/watch: \(String(describing: error), privacy: .public)")
                    try? await Task.sleep(for: .seconds(1))
                }
            }
        }

        private func take(_ list: AppWindowList) {
            let before = self.list
            self.list = list
            woke[list.woke, default: 0] += 1
            if before?.above.map(\.handle) != list.above.map(\.handle) {
                write(["above": list.above.map(\.app), "at": Date().timeIntervalSince1970])
            }
            guard let main = list.main, let size = displaySize else { return }
            let placement = list.placement(of: main.frame, displayWidth: size.width, displayHeight: size.height)
            guard let rect = placement.visible else { return }
            let title = GuestText.cut(GuestText.escaped(main.title), maximumBytes: 128).text
            if let appWindow {
                appWindow.title = title
                guard rect != crop else { return }
                appView?.cut = .crop(rect)
                let scale = appWindow.backingScaleFactor
                let top = NSPoint(x: appWindow.frame.minX, y: appWindow.frame.maxY)
                appWindow.setContentSize(
                    NSSize(width: CGFloat(rect.width) / scale, height: CGFloat(rect.height) / scale))
                appWindow.setFrameTopLeftPoint(top)
                crop = rect
            } else if keyWindow == nil {
                openAppWindow(rect, title: title)
            } else {
                crop = rect
            }
            if appWindow != nil {
                cropAsked = (rect, .now)
            }
            write([
                "crop": [rect.x, rect.y, rect.width, rect.height], "placement": "\(placement)",
                "generation": list.generation, "woke": list.woke.rawValue, "foreground": list.foreground == main.handle,
                "at": Date().timeIntervalSince1970,
            ])
        }

        // The size the host shows, never the one the guest names.
        private var displaySize: (width: Int, height: Int)? {
            (view as? any DisplayCompanionView)?.displaySize
        }

        // MARK: - Frames shown

        private func shown(_ frame: ShownFrame, by kind: Measured) {
            lastShown[kind] = frame
            if kind != .machine {
                imageTimes.append(frame.imageTime)
            }
            if let keying = frame.keyingTime {
                keyingTimes.append(keying)
            }
            if kind == .app, let crop {
                framesShown[trial, default: 0] += 1
                if Self.isBlack(frame.image, in: crop) {
                    blackFrames[trial, default: 0] += 1
                }
                if let asked = cropAsked, asked.rect == crop {
                    cropLags.append(asked.at.duration(to: frame.shownAt))
                    cropAsked = nil
                }
                if let restoredAt {
                    restores.append((restoredAt.duration(to: frame.shownAt), Self.isBlack(frame.image, in: crop)))
                    self.restoredAt = nil
                }
            }
            guard kind == measured, latency.isWaiting, let baseline else { return }
            let box = FrameDifference.box(between: baseline.image, and: frame.image, in: baseline.region)
            if let sample = latency.shown(changeWidth: box?.width, at: frame.shownAt), let latency = sample.latency {
                logger.debug("\(sample.input, privacy: .public) shown after \(latency, privacy: .public)")
            }
        }

        // 90 % or more of a grid of the region's pixels with every colour under 24, as no Notepad frame has.
        nonisolated static func isBlack(_ image: CGImage, in region: DisplayRect) -> Bool {
            guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data), image.bitsPerPixel == 32,
                region.maxX <= image.width, region.maxY <= image.height, region.width > 0, region.height > 0
            else { return false }
            // The alpha or skipped byte leads in memory for alpha last in little-endian or alpha first in big-endian.
            let alphaFirst = [.first, .premultipliedFirst, .noneSkipFirst].contains(image.alphaInfo)
            let colours = alphaFirst != (image.byteOrderInfo == .order32Little) ? 1 : 0
            var dark = 0
            for row in 0..<16 {
                for column in 0..<16 {
                    let x = region.x + (region.width - 1) * column / 15
                    let y = region.y + (region.height - 1) * row / 15
                    let pixel = bytes + y * image.bytesPerRow + x * 4 + colours
                    if pixel[0] < 24, pixel[1] < 24, pixel[2] < 24 {
                        dark += 1
                    }
                }
            }
            return dark * 10 >= 256 * 9
        }

        // MARK: - Input, as the person's

        private var measuredView: (any DisplayCompanionView)? {
            switch measured {
            case .machine: view as? any DisplayCompanionView
            case .app: appView
            case .key: keyView
            }
        }

        private var measuredWindow: NSWindow? {
            switch measured {
            case .machine: machineWindow()
            case .app: appWindow
            case .key: keyWindow
            }
        }

        // The region watched for an answer: the app's window.
        private func startTiming(_ input: String) {
            guard let frame = lastShown[measured], let crop else { return }
            baseline = (frame.image, crop)
            latency.input(input, in: trial)
        }

        private func type(_ text: String) async throws -> [String: Any] {
            guard let window = measuredWindow else { throw Failure.wrong("no window for \(measured.rawValue)") }
            var typed = 0
            for character in text {
                let name = character == " " ? "space" : String(character)
                guard let key = Key(rawValue: name), let code = MacKeyCodes.code(of: key) else {
                    throw Failure.wrong("type takes lowercase letters, digits and spaces")
                }
                startTiming(String(character))
                route(.keyDown, key: key, code: code, character: character, in: window)
                try await Task.sleep(for: .milliseconds(30))
                route(.keyUp, key: key, code: code, character: character, in: window)
                typed += 1
                try await settle()
            }
            return ["typed": typed]
        }

        private func route(
            _ type: NSEvent.EventType, key: Key, code: UInt16, character: Character, in window: NSWindow
        ) {
            guard
                let event = NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: String(character),
                    charactersIgnoringModifiers: String(character), isARepeat: false, keyCode: code)
            else { return }
            let routed: KeyRouter<NSEvent>.Event =
                type == .keyDown ? .keyDown(key, isRepeat: false, characters: String(character)) : .keyUp(key)
            for step in router.route(routed, event, macModifiers: []).steps {
                if case .key(let transition, _) = step {
                    keys(transition)
                }
            }
        }

        private func settle() async throws {
            let deadline = ContinuousClock.now + latency.limit + .milliseconds(100)
            while latency.isWaiting, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            _ = latency.expire()
            try await Task.sleep(for: .milliseconds(150))
        }

        // The pointer goes there first, and the press 500 ms later, so the answer is the click's and not the pointer's.
        private func click(_ pixel: DisplayPoint) async throws -> [String: Any] {
            guard let view = measuredView, let window = view.window, let point = view.point(of: pixel) else {
                throw Failure.wrong("no view shows \(pixel)")
            }
            let location = view.convert(point, to: nil)
            if let moved = NSEvent.mouseEvent(
                with: .mouseMoved, location: location, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                eventNumber: 0, clickCount: 0, pressure: 0)
            {
                view.mouseMoved(with: moved)
            }
            try await Task.sleep(for: .milliseconds(500))
            guard let down = MacButtonEvent.make(.leftMouseDown, button: .left, location: location, window: window),
                let up = MacButtonEvent.make(.leftMouseUp, button: .left, location: location, window: window)
            else { throw Failure.wrong("no mouse event") }
            startTiming("click")
            view.mouseDown(with: down)
            try await Task.sleep(for: .milliseconds(30))
            view.mouseUp(with: up)
            try await settle()
            let mapped = view.pixel(at: point)
            return ["pixel": [pixel.x, pixel.y], "mapped": mapped.map { [$0.x, $0.y] } ?? []]
        }

        // Moves each refresh as a drag does, and answers at once so input goes while it moves.
        private func move(for seconds: Double, by points: Double) throws -> [String: Any] {
            guard let appWindow, let content = appWindow.contentView else { throw Failure.wrong("no app window") }
            stopMoving()
            let link = content.displayLink(target: self, selector: #selector(step(_:)))
            let now = CACurrentMediaTime()
            mover = (link, appWindow.frame.origin, now, now + seconds, CGFloat(points))
            moves = 0
            link.add(to: .main, forMode: .common)
            return ["moving": seconds]
        }

        private func stopMoving() {
            guard let mover else { return }
            mover.link.invalidate()
            appWindow?.setFrameOrigin(mover.origin)
            self.mover = nil
            write(["moved": moves])
        }

        @objc private func step(_ link: CADisplayLink) {
            guard let mover, let appWindow else { return }
            let elapsed = link.targetTimestamp - mover.started
            guard link.targetTimestamp < mover.until else { return stopMoving() }
            let phase = elapsed.truncatingRemainder(dividingBy: 2) / 2
            let offset = mover.points * CGFloat(phase < 0.5 ? phase * 2 : 2 - phase * 2)
            appWindow.setFrameOrigin(NSPoint(x: mover.origin.x - offset, y: mover.origin.y))
            moves += 1
        }

        // The spike's windows take the mouse only for this one hit test.
        // AppKit answered the keyed window over its key colour too, so on it the window's own pixel decides.
        private func hit(_ pixel: DisplayPoint) async throws -> [String: Any] {
            guard let view = measuredView, let window = view.window, let point = view.point(of: pixel) else {
                throw Failure.wrong("no view shows \(pixel)")
            }
            let screen = window.convertPoint(toScreen: view.convert(point, to: nil))
            let windows = [appWindow, keyWindow].compactMap(\.self)
            for window in windows {
                window.ignoresMouseEvents = false
            }
            defer {
                for window in windows {
                    window.ignoresMouseEvents = true
                }
            }
            try await Task.sleep(for: .milliseconds(50))
            let number = NSWindow.windowNumber(at: screen, belowWindowWithWindowNumber: 0)
            var answer: [String: Any] = ["pixel": [pixel.x, pixel.y]]
            switch number {
            case keyWindow?.windowNumber:
                guard let keyWindow else { throw Failure.wrong("no key window") }
                let image = try await Self.capture(
                    window: CGWindowID(keyWindow.windowNumber), scale: keyWindow.backingScaleFactor)
                let inWindow = keyWindow.convertPoint(fromScreen: screen)
                guard let alpha = WindowPixel.alpha(of: image, at: inWindow, inWindowOf: keyWindow.frame.size) else {
                    throw Failure.wrong("the key window's capture has no pixel at \(inWindow)")
                }
                answer["alpha"] = Int(alpha)
                answer["hit"] = alpha == 0 ? "through" : "key"
            case appWindow?.windowNumber:
                answer["hit"] = "app"
            case machineWindow()?.windowNumber:
                answer["hit"] = "machine"
            default:
                answer["hit"] = "other"
            }
            return answer
        }

        // ScreenCaptureKit lets a process capture its own windows without asking.
        private func capture() async throws -> [String: Any] {
            guard let appWindow, let crop else { throw Failure.wrong("no app window") }
            let image = try await Self.capture(
                window: CGWindowID(appWindow.windowNumber), scale: appWindow.backingScaleFactor)
            let whole = DisplayRect(x: 0, y: 0, width: image.width, height: image.height)
            return [
                "width": image.width, "height": image.height, "black": Self.isBlack(image, in: whole),
                "crop": [crop.x, crop.y, crop.width, crop.height], "minimised": appWindow.isMiniaturized,
            ]
        }

        // The window's own pixels: what it does not draw stays clear, ScreenCaptureKit's default background.
        nonisolated private static func capture(window number: CGWindowID, scale: CGFloat) async throws -> CGImage {
            let content = try await SCShareableContent.currentProcess
            guard let window = content.windows.first(where: { $0.windowID == number }) else {
                throw Failure.wrong("ScreenCaptureKit lists no window \(number) of the spike")
            }
            let configuration = SCStreamConfiguration()
            configuration.width = Int(window.frame.width * scale)
            configuration.height = Int(window.frame.height * scale)
            configuration.ignoreShadowsSingleWindow = true
            configuration.colorSpaceName = CGColorSpace.sRGB
            return try await SCScreenshotManager.captureImage(
                contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: configuration)
        }

        // MARK: - The report

        private func report() -> [String: Any] {
            _ = latency.expire(at: .now + latency.limit + .seconds(1))
            let frames = framesShown.keys.sorted().map { "\($0) \(framesShown[$0] ?? 0)/\(blackFrames[$0] ?? 0)" }
            let restored = restores.map { "\(Self.ms($0.latency)) ms\($0.isBlack ? " black" : "")" }
            let answers = woke.sorted { $0.key.rawValue < $1.key.rawValue }.map { "\($0.key.rawValue) \($0.value)" }
            let lines = [
                "App window spike on \(machine.name), Debug build", "", latency.report, "",
                "frames shown in the app window, of them black: \(frames.joined(separator: ", "))",
                "restored, to the first frame: \(restored.joined(separator: ", "))",
                "crop after the agent's answer, median and p95 ms: \(Self.ms(Self.median(cropLags))) "
                    + "\(Self.ms(Self.p95(cropLags))) of \(cropLags.count)",
                "image a frame, median ms: \(Self.ms(Self.median(imageTimes)))",
                "keying a frame, median ms: \(Self.ms(Self.median(keyingTimes)))",
                "agent answers by what woke them: \(answers.joined(separator: ", "))",
                "voided trials: \(voided.sorted().joined(separator: ", "))",
            ]
            let text = lines.joined(separator: "\n")
            logger.notice("\(text, privacy: .public)")
            let summaries = latency.summaries.map { summary -> [String: Any] in
                [
                    "trial": summary.trial, "count": summary.count, "missed": summary.missed,
                    "median": Self.milliseconds(summary.median), "p95": Self.milliseconds(summary.p95),
                    "max": Self.milliseconds(summary.maximum), "voided": voided.contains(summary.trial),
                    "frames": framesShown[summary.trial] ?? 0, "black": blackFrames[summary.trial] ?? 0,
                ]
            }
            return [
                "report": text, "trials": summaries,
                "restores": restores.map { ["ms": Self.milliseconds($0.latency), "black": $0.isBlack] },
                "cropLags": cropLags.map { Self.milliseconds($0) }, "blinks": latency.blinks,
            ]
        }

        private static func ms(_ duration: Duration?) -> String {
            InputLatency<ContinuousClock>.milliseconds(duration)
        }

        private static func median(_ times: [Duration]) -> Duration? {
            InputLatency<ContinuousClock>.percentile(50, of: times.sorted())
        }

        private static func p95(_ times: [Duration]) -> Duration? {
            InputLatency<ContinuousClock>.percentile(95, of: times.sorted())
        }

        private static func milliseconds(_ duration: Duration?) -> Double {
            guard let duration else { return -1 }
            let (seconds, attoseconds) = duration.components
            return Double(seconds) * 1000 + Double(attoseconds) / 1e15
        }

        // One JSON line a result; guest titles are only here, escaped by JSON.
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
    nonisolated private final class SpikeCommands: NSObject, Sendable {
        nonisolated(unsafe) private var observation: NSKeyValueObservation?

        init(changed: @escaping @Sendable () -> Void) {
            super.init()
            observation = UserDefaults.standard.observe(\.spikeAppWindow) { _, _ in changed() }
        }
    }

    // Never key, so the person's keys stay where they were.
    private final class SpikeWindow: NSWindow {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }

    extension UserDefaults {
        @objc(SpikeAppWindow) nonisolated dynamic fileprivate var spikeAppWindow: [String: Any]? {
            dictionary(forKey: "SpikeAppWindow")
        }
    }
#endif
