import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// The app follows who views its machines from osmatesd, for the menu bar extra's marks (ADR-0174).
@MainActor @Suite(.timeLimit(.minutes(1))) struct RemoteViewersModelTests {
    static let studio = DeviceReference(
        id: RemoteDeviceID("mac-0123456789ab") ?? RemoteDeviceID(), name: "Studio",
        fingerprint: DeviceFingerprint(spki: Data("studio".utf8)))

    func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(condition())
    }

    @Test func eachReadWaitsAfterTheLastAndAFailureShowsNobody() async throws {
        let service = FakeRemoteViewers()
        let model = RemoteViewersModel(
            service: service, timing: RemoteViewersModel.Timing(wait: .seconds(1), retry: .seconds(2)))
        let machine = VirtualMachineID()
        service.answer(RemoteViewers(machines: [.init(machine: machine, devices: [Self.studio])], sequence: 4))
        let following = model.follow()
        #expect(model.follow() == following, "one read at a time for the app's life")
        try await eventually { model.names == [machine: ["Studio"]] }
        try await eventually { service.asked.contains(4) }

        // A restarted osmatesd counts again from its own start.
        service.fail(.remoteUnavailable("osmatesd restarted"))
        try await eventually { model.names.isEmpty }
        service.answer(RemoteViewers(sequence: 1))
        try await eventually { service.asked.dropFirst().contains(nil) }
        #expect(model.names.isEmpty)
        following.cancel()
    }
}
