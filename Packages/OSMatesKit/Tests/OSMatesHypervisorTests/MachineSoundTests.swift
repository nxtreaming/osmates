import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesHypervisor

// The Mac's side as a script: what started, what the guest played and what macOS was asked. A paced input gives what
// the test put in `microphone` as the Mac's input would, an unpaced one as the test file host does.
final class ScriptedSoundHost: Sendable {
    struct State {
        var outputs = 0
        var outputStops = 0
        var played: [Int16] = []
        var buffered = 0
        var inputs = 0
        var inputStops = 0
        // Starts of the input that fail before one succeeds, and every start tried.
        var inputFailures = 0
        var inputAttempts = 0
        // How the streams that started say they ended, as when the Mac's device went away.
        var problems: [@Sendable (String) -> Void] = []
        var microphone: [Int16] = []
        var access = MicrophoneAccess.undetermined
        var requests = 0
        var answers: [@Sendable (Bool) -> Void] = []
    }

    let state = Mutex(State())
    let pacedInput: Bool

    init(pacedInput: Bool = false) {
        self.pacedInput = pacedInput
    }

    struct Unavailable: Error {}

    var host: HypervisorEngine.SoundHost {
        HypervisorEngine.SoundHost(
            startOutput: { [self] problem in
                state.withLock {
                    $0.outputs += 1
                    $0.problems.append(problem)
                }
                return HypervisorEngine.SoundHost.Output(
                    write: { samples in self.state.withLock { $0.played += samples } },
                    buffered: { self.state.withLock { $0.buffered } }, isPaced: true, device: { "Speakers" },
                    latency: { nil }, underruns: { 0 }, stop: { self.state.withLock { $0.outputStops += 1 } })
            },
            startInput: { [self] problem in
                try state.withLock { state in
                    state.inputAttempts += 1
                    guard state.inputFailures == 0 else {
                        state.inputFailures -= 1
                        throw Unavailable()
                    }
                    state.inputs += 1
                    state.problems.append(problem)
                }
                return HypervisorEngine.SoundHost.Input(
                    available: { self.state.withLock { $0.microphone.count } },
                    read: { buffer in
                        self.state.withLock { state in
                            let count = min(buffer.count, state.microphone.count)
                            for index in 0..<count { buffer[index] = state.microphone[index] }
                            state.microphone.removeFirst(count)
                            return count
                        }
                    }, isPaced: pacedInput, device: { "Microphone" }, latency: { nil },
                    stop: { self.state.withLock { $0.inputStops += 1 } })
            },
            microphoneAccess: { [self] in state.withLock { $0.access } },
            requestMicrophoneAccess: { [self] answer in
                state.withLock { state in
                    state.requests += 1
                    state.answers.append(answer)
                }
            })
    }

    // Every stream that started ends as a lost device ends it.
    func lose(_ problem: String) {
        let problems = state.withLock { state in
            defer { state.problems = [] }
            return state.problems
        }
        for lost in problems { lost(problem) }
    }

    func answer(_ granted: Bool) {
        let answers = state.withLock { state in
            state.access = granted ? .granted : .denied
            defer { state.answers = [] }
            return state.answers
        }
        for answer in answers { answer(granted) }
    }
}

@Suite struct MachineSoundTests {
    final class Clock: Sendable {
        let now = Mutex(Duration.seconds(1000))
        func advance(_ duration: Duration) { now.withLock { $0 += duration } }
    }

    final class Reports: Sendable {
        let events = Mutex<[MachineEvent]>([])
        // Each state the microphone settled in, in order, as the runner records them.
        var microphones: [MicrophoneState] {
            let states = events.withLock {
                $0.compactMap { if case .sound(let report) = $0 { report.microphone } else { nil } }
            }
            return states.enumerated().filter { $0.offset == 0 || states[$0.offset - 1] != $0.element }.map(\.element)
        }
    }

    let scripted = ScriptedSoundHost()
    let clock = Clock()
    let reports = Reports()

    func sound(_ settings: SoundSettings) -> MachineSound {
        let (clock, reports) = (clock, reports)
        return MachineSound(
            settings: settings, host: scripted.host, report: { event in reports.events.withLock { $0.append(event) } },
            now: { clock.now.withLock { $0 } }, perform: { $0() })
    }

    static func packet(_ samples: [Int16]) -> Data {
        samples.withUnsafeBytes { Data($0) }
    }

    static func samples(_ data: Data) -> [Int16] {
        stride(from: 0, to: data.count, by: 2).map { Int16(data[$0]) | Int16(data[$0 + 1]) << 8 }
    }

    // A stream's end counts the frames it sent while the microphone was off, and those not zero: none while off, and
    // the Mac's frames sent while on are not counted.
    @Test func countsWhatTheMicrophoneSentWhileOff() {
        let sound = sound(SoundSettings(muted: true, microphone: false))
        sound.announce()
        _ = sound.record(maximum: 98)
        _ = sound.record(maximum: 98)
        let off = sound.microphoneStreamEnded()
        #expect(off.frames == 96 && off.notZero == 0)
        let none = sound.microphoneStreamEnded()
        #expect(none.frames == 0 && none.notZero == 0, "each end counts its own stream")

        sound.set(SoundSettings(muted: true, microphone: true))
        scripted.answer(true)
        scripted.state.withLock { $0.microphone = (1...96).map { Int16($0) } }
        sound.prepare()
        #expect(Self.samples(sound.record(maximum: 98)).allSatisfy { $0 != 0 }, "the Mac's frames")
        let on = sound.microphoneStreamEnded()
        #expect(on.frames == 0 && on.notZero == 0, "frames sent while on are not counted")
        sound.set(SoundSettings(muted: true, microphone: false))
        _ = sound.record(maximum: 98)
        let offAgain = sound.microphoneStreamEnded()
        #expect(offAgain.frames == 48 && offAgain.notZero == 0)
    }

    // macOS is asked once, when the person turns the microphone on; granted, the guest's IN packets carry the Mac's
    // frames; denied, zeros and one denied report.
    @Test func microphoneWiring() {
        let sound = sound(SoundSettings(muted: true, microphone: false))
        sound.announce()
        #expect(Self.samples(sound.record(maximum: 98)) == Array(repeating: 0, count: 48))
        #expect(scripted.state.withLock { $0.requests } == 0, "off asks nothing")
        sound.set(SoundSettings(muted: true, microphone: true))
        #expect(scripted.state.withLock { $0.requests } == 1)
        #expect(reports.microphones.last == .asking)
        #expect(Self.samples(sound.record(maximum: 98)).allSatisfy { $0 == 0 }, "zeros while macOS asks")
        scripted.answer(true)
        #expect(scripted.state.withLock { $0.inputs } == 1)
        #expect(reports.microphones.last == .live)
        let tone = (0..<96).map { Int16($0 * 100) }
        scripted.state.withLock { $0.microphone = tone }
        sound.prepare()
        let first = Self.samples(sound.record(maximum: 98))
        let second = Self.samples(sound.record(maximum: 98))
        #expect(first + second == tone)
        #expect(scripted.state.withLock { $0.requests } == 1)

        let denied = ScriptedSoundHost()
        let reports = Reports()
        let refused = MachineSound(
            settings: SoundSettings(muted: true, microphone: true), host: denied.host,
            report: { event in reports.events.withLock { $0.append(event) } }, now: { .seconds(5) }, perform: { $0() })
        _ = refused.record(maximum: 98)
        #expect(denied.state.withLock { $0.requests } == 1, "a machine started with it on asks at its first capture")
        denied.answer(false)
        #expect(reports.microphones.filter { $0 == .denied }.count == 1)
        #expect(Self.samples(refused.record(maximum: 98)).allSatisfy { $0 == 0 })
        #expect(denied.state.withLock { $0.inputs } == 0)
    }

    // Streams opened and closed 100 times a second: at most one output start a second, one question, one live and
    // one idle.
    @Test func flappingGuest() {
        let sound = sound(SoundSettings(muted: false, microphone: true))
        sound.announce()
        for _ in 0..<100 {
            sound.play(Self.packet(Array(repeating: 1000, count: 96)))
            _ = sound.record(maximum: 98)
            clock.advance(.milliseconds(5))
            sound.check()
            clock.advance(.milliseconds(5))
        }
        scripted.answer(true)
        for _ in 0..<100 {
            _ = sound.record(maximum: 98)
            clock.advance(.milliseconds(10))
            sound.check()
        }
        clock.advance(.seconds(3))
        sound.check()
        #expect(scripted.state.withLock { $0.outputs } == 1)
        #expect(scripted.state.withLock { $0.requests } == 1)
        #expect(reports.microphones.filter { $0 == .live }.count == 1)
        #expect(reports.microphones.filter { $0 == .idle }.count <= 2)
        #expect(scripted.state.withLock { $0.inputStops } == 1)
    }

    // Muted, the Mac's output stops and the feedback is nominal, while frames and the peak still count.
    @Test func muteAndSilence() {
        let sound = sound(.standard)
        sound.play(Self.packet(Array(repeating: 8192, count: 96)))
        #expect(scripted.state.withLock { $0.outputs } == 1)
        scripted.state.withLock { $0.buffered = 900 }
        #expect(sound.feedbackValue() < 48 << 16)
        sound.set(.quiet)
        #expect(scripted.state.withLock { $0.outputStops } == 1)
        #expect(sound.feedbackValue() == 48 << 16)
        sound.play(Self.packet(Array(repeating: 8192, count: 96)))
        let status = sound.status()
        #expect(status.output?.frames == 96)
        #expect(status.output?.peak.map { abs($0 + 12.04) < 0.01 } == true)
        #expect(scripted.state.withLock { $0.outputs } == 1)
    }

    @Test func carriesSamplesExactly() {
        let sound = sound(.standard)
        let sine = (0..<480).map { Int16((16384 * sin(2 * Double.pi * 1000 * Double($0) / 48000)).rounded()) }
        let stereo = sine.flatMap { [$0, $0] }
        for start in stride(from: 0, to: stereo.count, by: 96) {
            sound.play(Self.packet(Array(stereo[start..<start + 96])))
        }
        // The first packet opens the Mac's output, which plays it first.
        #expect(scripted.state.withLock { $0.played } == stereo)
        #expect(sound.status().output?.peak.map { abs($0 + 6.02) < 0.01 } == true)
    }

    // A held guest sends nothing: both gates close 2 s later, by the host's time.
    @Test func frozenGuestClosesTheGates() {
        let sound = sound(SoundSettings(muted: false, microphone: true))
        scripted.state.withLock { $0.access = .granted }
        sound.set(SoundSettings(muted: false, microphone: true))
        sound.play(Self.packet(Array(repeating: 1000, count: 96)))
        _ = sound.record(maximum: 98)
        #expect(scripted.state.withLock { ($0.outputs, $0.inputs) } == (1, 1))
        clock.advance(.milliseconds(1900))
        sound.check()
        #expect(scripted.state.withLock { ($0.outputStops, $0.inputStops) } == (0, 0))
        clock.advance(.milliseconds(200))
        sound.check()
        #expect(scripted.state.withLock { ($0.outputStops, $0.inputStops) } == (1, 1))
    }

    // The Mac's input fails to start twice: the machine shows the microphone unavailable, reports it once, and while the
    // guest captures tries again a second later each time, until it is live without a restart.
    @Test func triesTheMacsInputAgain() {
        scripted.state.withLock {
            $0.access = .granted
            $0.inputFailures = 2
        }
        let sound = sound(SoundSettings(muted: true, microphone: true))
        sound.announce()
        _ = sound.record(maximum: 98)
        #expect(scripted.state.withLock { $0.inputAttempts } == 1)
        #expect(reports.microphones.last == .unavailable)
        clock.advance(.milliseconds(500))
        _ = sound.record(maximum: 98)
        #expect(scripted.state.withLock { $0.inputAttempts } == 1)
        clock.advance(.milliseconds(600))
        _ = sound.record(maximum: 98)
        #expect(scripted.state.withLock { $0.inputAttempts } == 2)
        clock.advance(.milliseconds(1100))
        _ = sound.record(maximum: 98)
        #expect(scripted.state.withLock { ($0.inputAttempts, $0.inputs) } == (3, 1))
        #expect(reports.microphones.last == .live)
        let problems = reports.events.withLock { $0.filter { if case .soundUnavailable = $0 { true } else { false } } }
        #expect(problems.count == 1)

        // Off and on again tries at the next capture.
        scripted.state.withLock { $0.inputFailures = 1 }
        sound.set(SoundSettings(muted: true, microphone: false))
        sound.set(SoundSettings(muted: true, microphone: true))
        _ = sound.record(maximum: 98)
        #expect(reports.microphones.last == .unavailable)
        sound.set(SoundSettings(muted: true, microphone: false))
        sound.set(SoundSettings(muted: true, microphone: true))
        _ = sound.record(maximum: 98)
        #expect(scripted.state.withLock { $0.inputs } == 2)
        #expect(reports.microphones.last == .live)
    }

    // The guest pauses its capture for 1.5 s while the Mac's input runs on: when it records again it gets the newest
    // 20 ms, under the 25 ms OSMates may add, and nothing of the backlog; whether or not the scheduler woke meanwhile.
    @Test(arguments: [false, true]) func dropsWhatAPauseLeft(wakesMeanwhile: Bool) {
        let scripted = ScriptedSoundHost(pacedInput: true)
        scripted.state.withLock { $0.access = .granted }
        let clock = clock
        let sound = MachineSound(
            settings: SoundSettings(muted: true, microphone: true), host: scripted.host, report: { _ in },
            now: { clock.now.withLock { $0 } }, perform: { $0() })
        func macRecords(_ value: Int16, frames: Int) {
            scripted.state.withLock { $0.microphone += Array(repeating: value, count: frames) }
        }
        _ = sound.record(maximum: 98)
        #expect(scripted.state.withLock { $0.inputs } == 1)
        for _ in 0..<100 {
            macRecords(1, frames: 48)
            clock.advance(.milliseconds(1))
            sound.prepare()
            _ = sound.record(maximum: 98)
        }
        for tick in 0..<1500 {
            macRecords(tick < 1480 ? 7 : 9, frames: 48)
            clock.advance(.milliseconds(1))
            if wakesMeanwhile { sound.prepare() }
        }
        sound.prepare()
        var recorded: [Int16] = []
        for _ in 0..<40 {
            recorded += Self.samples(sound.record(maximum: 98))
        }
        #expect(!recorded.contains(7))
        #expect(!recorded.contains(1))
        #expect(recorded.filter { $0 == 9 }.count == MachineSound.stagedLimit)
        #expect(MachineSound.stagedLimit < 1200, "25 ms of 48 kHz")
    }

    // While an agent drives, the guest hears zeros and macOS is not asked; the person taking control lifts it.
    @Test func holdsTheMicrophoneForAnAgent() {
        let sound = sound(SoundSettings(muted: true, microphone: false))
        sound.setAgentDrives(true)
        sound.set(SoundSettings(muted: true, microphone: true))
        _ = sound.record(maximum: 98)
        #expect(scripted.state.withLock { $0.requests } == 0)
        #expect(reports.microphones.last == .heldForAgent)
        sound.setAgentDrives(false)
        #expect(scripted.state.withLock { $0.requests } == 1)
    }
}
