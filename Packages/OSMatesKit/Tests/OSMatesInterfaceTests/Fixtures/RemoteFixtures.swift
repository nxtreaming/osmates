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
        key: DeviceKeyProblem? = nil, channel: FakeLineChannel? = nil, refusing: Bool = false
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
        let lines = channel ?? FakeLineChannel()
        pairing = PairingModel(service: devices) { _ in
            if refusing {
                throw ServiceError.remoteUnavailable("studio.local didn't answer on port 7331")
            }
            return lines
        }
        nearbyMacs = NearbyMacsModel(nearby: nearby)
        library = try await SettingsFixtures().library
    }

    func pane() -> some View {
        RemoteSettingsView()
            .environment(settings)
            .environment(pairing)
            .environment(library)
    }

    func tokenSheet(name: String = "") -> some View {
        NewTokenSheet(name: name)
            .environment(settings)
    }

    func pairingSheet() -> some View {
        PairingSheet()
            .environment(pairing)
    }

    func connectSheet(announcing names: [String] = ["Mac mini", "Studio"]) -> some View {
        let nearby = nearby
        return ConnectToMacSheet()
            .environment(pairing)
            .environment(nearbyMacs)
            .task {
                for _ in 0..<10 {
                    nearby.announce(names)
                    try? await Task.sleep(for: .milliseconds(20))
                }
            }
    }
}
