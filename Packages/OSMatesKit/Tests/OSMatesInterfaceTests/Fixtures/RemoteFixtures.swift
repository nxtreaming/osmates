import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesInterface
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

// Settings > Remote over fakes: this Mac's key, the paired Mac mini, the Studio it reaches, and tokens named for the
// clients they are for.
@MainActor
struct RemoteFixtures {
    static let thisKey = DeviceFingerprint(spki: Data("alex's MacBook Pro".utf8))
    static let miniKey = DeviceFingerprint(spki: Data("Mac mini".utf8))
    static let studioKey = DeviceFingerprint(spki: Data("Studio".utf8))
    static let now = Date(timeIntervalSince1970: 1_793_700_000)
    static let studio = RemoteMac(
        name: "Studio", fingerprint: studioKey, address: "studio.local", pairedAt: now.addingTimeInterval(-86_400 * 3))

    let service = FakeRemoteService()
    let devices: FakeRemoteDeviceService
    let nearby = FakeNearbyMacs()
    let settings: RemoteSettingsModel
    let pairing: PairingModel
    let nearbyMacs: NearbyMacsModel
    let library: LibraryModel

    init(
        local: Bool = false, network: Bool = false, tokens: Bool = false, paired: Bool = false,
        key: DeviceKeyProblem? = nil
    ) async throws {
        devices = FakeRemoteDeviceService(
            devices: RemoteDevices(
                thisMac: Self.thisKey,
                paired: paired
                    ? [
                        PairedMac(
                            name: "Mac mini", fingerprint: Self.miniKey, pairedAt: Self.now.addingTimeInterval(-86_400))
                    ] : [],
                reached: paired ? [Self.studio] : []))
        if local || network {
            _ = try await service.changeRemoteSettings(RemoteSettingsChange(local: local, network: network))
            await service.helperStarted()
            await service.report(fingerprint: Self.thisKey, key: key)
        }
        if tokens {
            _ = try await service.createRemoteToken(RemoteTokenRequest(name: "scripts", profile: .operator))
            _ = try await service.createRemoteToken(RemoteTokenRequest(name: "ci", profile: .readOnly, days: 30))
        }
        settings = RemoteSettingsModel(service: service, devices: devices)
        pairing = PairingModel(service: devices) { _ in FakeLineChannel() }
        nearbyMacs = NearbyMacsModel(nearby: nearby)
        library = try await SettingsFixtures().library
    }

    func pane() -> some View {
        RemoteSettingsView()
            .environment(settings)
            .environment(pairing)
            .environment(library)
    }
}
