#if DEBUG
    import ArgumentParser
    import Foundation
    import OSMatesApplication
    import OSMatesDomain
    import OSMatesPlatform
    import OSMatesXPC
    import Synchronization

    // A paired Mac's view played without the remote window, for guest checks on a Debug build only: it reads the view
    // as a viewer does, acknowledges each frame, sends the input it is given once the first frame came, and prints
    // what came as one JSON object (ADR-0174). Compiled out of Release, as the helper's second identity is.
    struct RemoteViewDriver: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "view-driver", abstract: "Play a paired Mac's view of a machine for guest checks.",
            shouldDisplay: false)

        @Argument var mac: String
        @Argument var machine: String
        @Option var seconds: Int = 10
        // Each step after the first frame, in order: `type:<text>`, `key:<name>`, `click:<x>,<y>`, `move:<x>,<y>`,
        // `wait:<ms>`, `stop-acks:<ms>`, which holds acknowledgments while `alive` goes on and then sends them as
        // dropped, `sign-in:<locked>`, a Sign In over the Mac's events, `true` when the screen is taken as locked, and
        // on those events `control:<pause|resume|end>`, `undo:<latest|<snapshot id>>` and
        // `power:<start|shutDown|suspend>`.
        @Option(name: .customLong("step")) var steps: [String] = []

        struct Report: Encodable {
            var streams: [ViewPixels] = []
            var frames = 0
            var keyFrames = 0
            var epochs: [UInt32] = []
            var displays: [ViewPixels] = []
            var modes: [ViewPixels] = []
            var firstFrameMilliseconds: Int?
            var held: [String] = []
            var resumed = 0
            var marks = 0
            var inputSent = 0
            var inputDone: UInt64 = 0
            var leases: [String] = []
            var ended: String?
            var bytes = 0
            // What came of each Sign In: the verification's status, or why it failed.
            var signIns: [String] = []
            // `<x>,<y>` or `none`.
            var agentPointers: [String] = []
            // `done`, or the host's words.
            var requests: [String] = []
        }

        func run() async throws {
            let (_, handle) = try await makeService().connectRemoteMac(
                RemoteMacRequest(mac: mac, route: .view(machine: machine)))
            let socket = ViewSocket(handle)
            let state = DriverState()
            let started = ContinuousClock.now
            let reading = Task {
                for await bytes in socket.messages {
                    guard let message = try? ViewMessage.decode(bytes, from: .toViewer) else { break }
                    state.take(message, bytes: bytes.count, since: started, on: socket)
                    if case .ended = message { break }
                }
            }
            let alive = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(5))
                    Self.write(.alive, on: socket)
                }
            }
            let driving = Task {
                while state.report.frames == 0, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(20))
                }
                for step in steps {
                    try await drive(step, on: socket, state: state)
                }
            }
            try? await Task.sleep(for: .seconds(seconds))
            driving.cancel()
            alive.cancel()
            socket.close()
            await reading.value
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            FileHandle.standardOutput.write(try encoder.encode(state.report) + Data("\n".utf8))
        }

        // Small messages, which a socket that has room takes whole; a full one is waited out a millisecond at a time.
        static func write(_ message: ViewMessage, on socket: ViewSocket) {
            var bytes = message.encoded
            while !bytes.isEmpty, let written = socket.write(bytes) {
                bytes = bytes.dropFirst(written)
                if !bytes.isEmpty { usleep(1000) }
            }
        }

        private func drive(_ step: String, on socket: ViewSocket, state: DriverState) async throws {
            let parts = step.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { throw ValidationError("A step is <kind>:<value>: \(step)") }
            let value = parts[1]
            let point = { () throws -> ViewPoint in
                let numbers = value.split(separator: ",").compactMap { Int($0) }
                guard numbers.count == 2, let epoch = state.epoch else { throw ValidationError("No point in \(step)") }
                return ViewPoint(epoch: epoch, x: numbers[0], y: numbers[1])
            }
            switch parts[0] {
            case "type":
                for piece in RemoteInput.pieces(of: value) ?? [] {
                    state.send(.text(piece), on: socket)
                }
            case "key":
                guard let key = Key(rawValue: value) else { throw ValidationError("No key \(value)") }
                state.send(.keyDown(key), on: socket)
                state.send(.keyUp(key), on: socket)
            case "click":
                let at = try point()
                state.send(.move(to: at), on: socket)
                state.send(.buttonDown(.left, at: at), on: socket)
                state.send(.buttonUp(.left, at: at), on: socket)
            case "move":
                state.send(.move(to: try point()), on: socket)
            case "wait":
                try await Task.sleep(for: .milliseconds(Int(value) ?? 0))
            case "stop-acks":
                state.holdAcks()
                try await Task.sleep(for: .milliseconds(Int(value) ?? 0))
                state.releaseAcks(on: socket)
            case "sign-in":
                state.signedIn(try await signIn(assumingLocked: value == "true"))
            case "control":
                guard let change = PersonControl(rawValue: value) else { throw ValidationError("No change \(value)") }
                state.requested(
                    try await ask(.control(machine: machine, change: change), within: .seconds(15)) {
                        guard case .controlled(machine, change, let failure) = $0 else { return nil }
                        return failure ?? "done"
                    })
            case "undo":
                state.requested(try await undo(value))
            case "power":
                guard let action = RemoteMachinePower(rawValue: value) else {
                    throw ValidationError("No power \(value)")
                }
                state.requested(
                    try await ask(.power(machine: machine, action: action), within: .seconds(300)) {
                        guard case .powered(machine, action, let failure) = $0 else { return nil }
                        return failure ?? "done"
                    })
            default:
                throw ValidationError("No step \(parts[0])")
            }
        }

        // `latest` reads the snapshot the host names first, as the window's question does.
        private func undo(_ value: String) async throws -> String {
            var expected = UUID(uuidString: value)
            if expected == nil {
                let read = try await ask(.sessionUndo(machine: machine), within: .seconds(15)) { event -> String? in
                    guard case .sessionUndo(machine, let undo, let failure) = event else { return nil }
                    return undo?.snapshot.uuidString ?? failure ?? "none"
                }
                guard let snapshot = UUID(uuidString: read) else { return read }
                expected = snapshot
            }
            guard let expected else { return "none" }
            return try await ask(.undoAgentSession(machine: machine, expecting: expected), within: .seconds(600)) {
                guard case .undone(machine, expected, let failure) = $0 else { return nil }
                return failure.map { "\($0.code): \($0.message)" } ?? "done"
            }
        }

        private func ask(
            _ request: DeviceEventRequest, within wait: Duration, answer: (DeviceEvent) -> String?
        ) async throws -> String {
            let (_, handle) = try await makeService().connectRemoteMac(RemoteMacRequest(mac: mac, route: .events))
            let events = LineSocket(handle, limit: DeviceProtocol.maximumFrame + 1)
            defer { events.close() }
            await events.send(DeviceFrames.encode(request))
            let waiting = Task {
                try? await Task.sleep(for: wait)
                events.close()
            }
            defer { waiting.cancel() }
            for await line in events.lines {
                guard let event = try? DeviceFrames.event(line), let answered = answer(event) else { continue }
                return answered
            }
            return "no answer"
        }

        // On the Mac's events, as the remote window will ask: the answer to this machine's Sign In within 3 minutes.
        private func signIn(assumingLocked: Bool) async throws -> String {
            let (_, handle) = try await makeService().connectRemoteMac(RemoteMacRequest(mac: mac, route: .events))
            let events = LineSocket(handle, limit: DeviceProtocol.maximumFrame + 1)
            defer { events.close() }
            await events.send(
                DeviceFrames.encode(DeviceEventRequest.signIn(machine: machine, assumingLocked: assumingLocked)))
            let waiting = Task {
                try? await Task.sleep(for: .seconds(180))
                events.close()
            }
            defer { waiting.cancel() }
            for await line in events.lines {
                guard case .signedIn(let named, let status, let failure)? = try? DeviceFrames.event(line),
                    named == machine
                else { continue }
                return status?.rawValue ?? failure ?? "failed"
            }
            return "no answer"
        }

        // What came, the newest mark and epoch, and the items' sequence, behind one lock. Acknowledgments are written
        // under it, so they go oldest first as the worker takes them.
        final class DriverState: Sendable {
            private let state = Mutex(
                (
                    report: Report(), mark: UInt64?.none, epoch: DisplayEpoch?.none, sequence: UInt64(0), holds: false,
                    unacknowledged: [UInt64]()
                ))

            var report: Report { state.withLock { $0.report } }
            var epoch: DisplayEpoch? { state.withLock { $0.epoch } }

            func holdAcks() {
                state.withLock { $0.holds = true }
            }

            // The frames that came meanwhile go back as dropped, then a key frame is asked for, as the window's flush
            // does.
            func releaseAcks(on socket: ViewSocket) {
                state.withLock { state in
                    state.holds = false
                    guard !state.unacknowledged.isEmpty else { return }
                    for sequence in state.unacknowledged {
                        RemoteViewDriver.write(.ack(sequence: sequence, dropped: true), on: socket)
                    }
                    state.unacknowledged = []
                    RemoteViewDriver.write(.keyFrame, on: socket)
                }
            }

            func signedIn(_ outcome: String) {
                state.withLock { $0.report.signIns.append(outcome) }
            }

            func requested(_ outcome: String) {
                state.withLock { $0.report.requests.append(outcome) }
            }

            func take(_ message: ViewMessage, bytes: Int, since started: ContinuousClock.Instant, on socket: ViewSocket)
            {
                state.withLock { state in
                    state.report.bytes += bytes
                    switch message {
                    case .stream(let format):
                        state.report.streams.append(format.size)
                    case .frame(let frame):
                        state.report.frames += 1
                        if frame.isKeyFrame { state.report.keyFrames += 1 }
                        if state.report.epochs.last != frame.epoch.rawValue {
                            state.report.epochs.append(frame.epoch.rawValue)
                        }
                        if state.report.displays.last != frame.display { state.report.displays.append(frame.display) }
                        if state.report.modes.last != frame.mode { state.report.modes.append(frame.mode) }
                        if state.report.firstFrameMilliseconds == nil {
                            state.report.firstFrameMilliseconds = Int(
                                (ContinuousClock.now - started) / .milliseconds(1))
                        }
                        state.epoch = frame.epoch
                        if state.holds {
                            state.unacknowledged.append(frame.sequence)
                        } else {
                            RemoteViewDriver.write(.ack(sequence: frame.sequence, dropped: false), on: socket)
                        }
                    case .mark(let milliseconds):
                        state.report.marks += 1
                        state.mark = milliseconds
                    case .inputDone(let through):
                        state.report.inputDone = through
                    case .held(let reason):
                        state.report.held.append(reason.rawValue)
                    case .resumed:
                        state.report.resumed += 1
                    case .lease(let control):
                        state.report.leases.append(control.map { $0.isPaused ? "paused" : "driving" } ?? "none")
                    case .ended(let end):
                        state.report.ended = end.rawValue
                    case .agentPointer(let point):
                        state.report.agentPointers.append(point.map { "\($0.x),\($0.y)" } ?? "none")
                    default:
                        break
                    }
                }
            }

            func send(_ input: RemoteInput, on socket: ViewSocket) {
                let item = state.withLock { state -> ViewInputItem? in
                    guard let mark = state.mark else { return nil }
                    state.sequence += 1
                    state.report.inputSent += 1
                    return ViewInputItem(sequence: state.sequence, after: mark, input: input)
                }
                guard let item else { return }
                RemoteViewDriver.write(.input(item), on: socket)
            }
        }
    }
#endif
