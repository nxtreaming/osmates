import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesMCP
import OSMatesRemote
import OSMatesTesting
import Synchronization
import Testing

// ADR-0151 point 5, ADR-0150 point 3.
@Suite(.timeLimit(.minutes(1))) struct RemoteHelperNetworkTests {
    let opener = FakeRemoteSessionOpener()
    let devices = FakeRemoteDeviceHelper()
    let timing = RemoteHelper.Timing(
        silence: .milliseconds(300), wait: .milliseconds(30), sweep: .seconds(60), bind: .milliseconds(100),
        bindRetry: .milliseconds(20))

    final class Listening: DeviceListening, Sendable {
        // What it listened with, before any update.
        let started = Mutex<RemoteHelperState?>(nil)
        let states = Mutex<[RemoteHelperState]>([])
        let closes = Mutex(0)

        func update(_ state: RemoteHelperState) async {
            states.withLock { $0.append(state) }
        }

        func close() async {
            closes.withLock { $0 += 1 }
        }
    }

    // Unless `answer`, hosts say nothing and their dials wait until cancelled. Answered, a dial's connection runs until
    // `end`, and one made after it ends at once.
    final class Dials: Sendable {
        let answer: Bool
        let started = Mutex<[RemoteDialID]>([])
        let cancelled = Mutex<[RemoteDialID]>([])
        // Nil once `end` ran.
        let release = Mutex<[CheckedContinuation<Void, Never>]?>([])

        init(answer: Bool = true) {
            self.answer = answer
        }

        func dial(_ dial: RemoteDial, answering: @Sendable () async -> Void) async {
            guard answer else {
                started.withLock { $0.append(dial.id) }
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(5))
                }
                cancelled.withLock { $0.append(dial.id) }
                return
            }
            await answering()
            await withCheckedContinuation { continuation in
                // Kept before it shows as started, so an `end` that follows resumes it.
                let runs = release.withLock { waiters in
                    waiters?.append(continuation)
                    return waiters != nil
                }
                started.withLock { $0.append(dial.id) }
                if !runs {
                    continuation.resume()
                }
            }
        }

        func end() {
            for waiter in release.withLock({ waiters in
                defer { waiters = nil }
                return waiters ?? []
            }) {
                waiter.resume()
            }
        }
    }

    // The keychain as the helper meets it: a key that needs the person until `allow` runs.
    final class Keychain: Sendable {
        let refused = Mutex<DeviceKeyProblem?>(nil)
        let reads = Mutex(0)
        let dialog = Mutex<[CheckedContinuation<Void, Never>]>([])

        // The person's answer to the dialog, which the ask waits for.
        func answer() {
            for waiter in dialog.withLock({ waiters in
                defer { waiters = [] }
                return waiters
            }) {
                waiter.resume()
            }
        }
    }

    func helper(
        _ service: FakeRemoteHelperService, listening: Listening, dials: Dials = Dials(),
        failing: Bool = false, keychain: Keychain = Keychain(), nearby: FakeNearbyMacs? = nil,
        timing: RemoteHelper.Timing? = nil
    ) -> RemoteHelper {
        let sessions = DeviceMCPSessions(
            opener: opener, makeServer: MCPEndpoint.sessionServer(version: "1", recognizer: FakeTextRecognizer()))
        return RemoteHelper(
            daemon: service, hello: RemoteHelperHello(fingerprint: nil), endpoint: FakeRemoteEndpoint(),
            listen: { _ in FakeRemoteListener() },
            network: RemoteHelper.Network(
                service: devices,
                listen: { state in
                    if failing { throw ServiceError.remoteUnavailable("port 7331 is held") }
                    keychain.reads.withLock { $0 += 1 }
                    if let problem = keychain.refused.withLock({ $0 }) { throw DeviceKeyFailure(problem) }
                    listening.started.withLock { $0 = state }
                    return listening
                },
                dial: { dial, _, answering in await dials.dial(dial, answering: answering) },
                key: { request, _ in
                    await withCheckedContinuation { continuation in
                        keychain.dialog.withLock { $0.append(continuation) }
                    }
                    keychain.refused.withLock { $0 = nil }
                    return .ready(DeviceFingerprint(spki: Data("this Mac".utf8)))
                },
                sessions: sessions, nearby: nearby),
            timing: timing ?? self.timing)
    }

    @Test func thisNetworksListenerFollowsTheSettingAndOsmatesdsState() async throws {
        let service = FakeRemoteHelperService(settings: RemoteSettings(local: true, network: true))
        service.change { $0.machineNetworks = [IPRange("10.66.0.0/24")!] }
        let listening = Listening()
        let helper = helper(service, listening: listening)
        async let running = helper.run()
        try await eventually(timeout: .seconds(10)) { devices.reports == [.listening] }
        #expect(
            listening.started.withLock { $0?.machineNetworks } == [IPRange("10.66.0.0/24")!],
            "the machine networks are closed out before the first connection")
        let laptop = PairedMac(name: "Laptop", fingerprint: DeviceFingerprint(spki: Data("l".utf8)), pairedAt: .now)
        service.change {
            $0.paired = [laptop]
            $0.pairingUntil = .now.addingTimeInterval(300)
            $0.machineNetworks = [IPRange("10.77.0.0/24")!]
        }
        try await eventually(timeout: .seconds(10)) { listening.states.withLock { $0.last?.paired } == [laptop] }
        #expect(listening.states.withLock { $0.last?.machineNetworks } == [IPRange("10.77.0.0/24")!])

        service.change { $0.settings.network = false }
        try await eventually(timeout: .seconds(10)) {
            listening.closes.withLock { $0 } == 1 && devices.reports == [.listening, .off]
        }
        service.change { $0.settings.local = false }
        #expect(await running == .nothingOn)
    }

    // TN3179: the listener's announcement fails without a word, so a browse while it listens tells osmatesd, which
    // `osmates remote status` and Settings > Remote then say.
    @Test func aBrowseMacOSRefusesSaysThisMacIsNotAnnounced() async throws {
        let service = FakeRemoteHelperService(settings: RemoteSettings(local: true, network: true))
        let nearby = FakeNearbyMacs()
        let listening = Listening()
        let helper = helper(service, listening: listening, nearby: nearby)
        async let running = helper.run()
        try await eventually(timeout: .seconds(10)) { nearby.browsing && devices.reports == [.listening] }
        nearby.denyLocalNetwork()
        try await eventually(timeout: .seconds(10)) { devices.reports == [.listening, .localNetworkDenied] }
        nearby.announce(["Studio"])
        try await eventually(timeout: .seconds(10)) {
            devices.reports == [.listening, .localNetworkDenied, .listening]
        }
        nearby.announce(["Studio", "Laptop"])

        service.change { $0.settings.network = false }
        try await eventually(timeout: .seconds(10)) {
            !nearby.browsing && devices.reports == [.listening, .localNetworkDenied, .listening, .off]
        }
        #expect(listening.closes.withLock { $0 } == 1)
        service.change { $0.settings = RemoteSettings() }
        #expect(await running == .nothingOn)
    }

    @Test func aHeldPortFailsThisNetworkAloneAndLocalGoesOn() async throws {
        let service = FakeRemoteHelperService(settings: RemoteSettings(local: true, network: true))
        let helper = helper(service, listening: Listening(), failing: true)
        async let running = helper.run()
        try await eventually(timeout: .seconds(10)) {
            devices.reports.first.map { if case .failed = $0 { true } else { false } } ?? false
        }
        service.change { $0.settings = RemoteSettings() }
        #expect(await running == .nothingOn, "not cannotListen: Local listened")
    }

    // The helper comes up for a dial, and stays up while the connection it made runs, with nothing on.
    @Test func helperExitsWhenNothingIsOnOrOsmatesdIsSilent() async throws {
        let service = FakeRemoteHelperService(settings: RemoteSettings())
        let dial = RemoteDial(address: "studio.local", pin: nil, mac: nil, route: .events)
        service.change { $0.dials = [dial] }
        let dials = Dials()
        let helper = helper(service, listening: Listening(), dials: dials)
        async let running = helper.run()
        try await eventually(timeout: .seconds(10)) { dials.started.withLock { $0 } == [dial.id] }
        service.change { $0.dials = [] }
        try await Task.sleep(for: .milliseconds(150))
        #expect(dials.started.withLock { $0 }.count == 1, "a dial runs once")
        dials.end()
        #expect(await running == .nothingOn)

        let silent = FakeRemoteHelperService(settings: RemoteSettings(network: true))
        let quiet = self.helper(silent, listening: Listening())
        async let waiting = quiet.run()
        try await eventually(timeout: .seconds(10)) { devices.reports.contains(.listening) }
        silent.goSilent()
        #expect(await waiting == .osmatesdSilent)
    }

    @Test func aDialOsmatesdStoppedWaitingForIsCancelledAndTheHelperExits() async throws {
        let service = FakeRemoteHelperService(settings: RemoteSettings())
        let dial = RemoteDial(address: "studio.local", pin: nil, mac: nil, route: .events)
        service.change { $0.dials = [dial] }
        let dials = Dials(answer: false)
        let helper = helper(service, listening: Listening(), dials: dials)
        async let running = helper.run()
        try await eventually(timeout: .seconds(10)) { dials.started.withLock { $0 } == [dial.id] }
        try await Task.sleep(for: .milliseconds(100))
        #expect(dials.cancelled.withLock { $0 }.isEmpty, "osmatesd still waits")

        let started = ContinuousClock.now
        service.change { $0.dials = [] }
        #expect(await running == .nothingOn)
        #expect(dials.cancelled.withLock { $0 } == [dial.id])
        #expect(ContinuousClock.now - started < .seconds(5))
    }

    @Test func aKeyThatNeedsThePersonWaitsForAllowWithoutHoldingTheHelper() async throws {
        let service = FakeRemoteHelperService(settings: RemoteSettings(network: true))
        let keychain = Keychain()
        keychain.refused.withLock { $0 = .needsPermission }
        let dials = Dials()
        // A port's bind is tried again for 30 seconds; a key that needs the person is said at once.
        var patient = timing
        patient.bind = .seconds(30)
        let helper = helper(service, listening: Listening(), dials: dials, keychain: keychain, timing: patient)
        let started = ContinuousClock.now
        async let running = helper.run()
        try await eventually(timeout: .seconds(10)) { devices.reports == [.keyRefused(.needsPermission)] }
        #expect(ContinuousClock.now - started < .seconds(5))

        let request = DeviceKeyRequest(number: 1, action: .allow)
        service.change { $0.keyRequest = request }
        try await eventually(timeout: .seconds(10)) { keychain.dialog.withLock { $0.count } == 1 }
        let dial = RemoteDial(address: "studio.local", pin: nil, mac: nil, route: .events)
        service.change { $0.dials = [dial] }
        try await eventually(timeout: .seconds(10)) { dials.started.withLock { $0 } == [dial.id] }
        // osmatesd drops a dial once it has its socket; the helper may dial it again from a state it took before.
        service.change { $0.dials = [] }
        dials.end()

        keychain.answer()
        try await eventually(timeout: .seconds(10)) { devices.keysDone.map(\.0) == [request] }
        #expect(devices.keysDone.first?.1 == .ready(DeviceFingerprint(spki: Data("this Mac".utf8))))
        service.change { $0.keyRequest = nil }
        try await eventually(timeout: .seconds(10)) { devices.reports == [.keyRefused(.needsPermission), .listening] }
        service.change { $0.settings = RemoteSettings() }
        #expect(await running == .nothingOn)
    }

    @Test func aKeyAskWithThisNetworkOffStartsNoListener() async throws {
        let service = FakeRemoteHelperService(settings: RemoteSettings())
        let request = DeviceKeyRequest(number: 1, action: .allow)
        service.change { $0.keyRequest = request }
        let keychain = Keychain()
        let listening = Listening()
        let helper = helper(service, listening: listening, keychain: keychain)
        async let running = helper.run()
        try await eventually(timeout: .seconds(10)) { keychain.dialog.withLock { $0.count } == 1 }
        keychain.answer()
        try await eventually(timeout: .seconds(10)) { devices.keysDone.map(\.0) == [request] }
        #expect(devices.keysDone.first?.1 == .ready(DeviceFingerprint(spki: Data("this Mac".utf8))))
        #expect(keychain.reads.withLock { $0 } == 0 && listening.started.withLock { $0 } == nil)
        #expect(devices.reports.isEmpty, "This Network says nothing while it is off")
        service.change { $0.keyRequest = nil }
        #expect(await running == .nothingOn)
    }
}
