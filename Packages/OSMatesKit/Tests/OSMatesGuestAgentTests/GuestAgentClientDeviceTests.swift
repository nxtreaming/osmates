import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

// device/drivers and device/install: instances of PCI's form, published INF names and versions, at most 64 devices,
// or the connection closes (ADR-0193).
extension GuestAgentClientTests {
    static let accelerated = #"PCI\VEN_1AF4&DEV_1050&SUBSYS_11011AF4&REV_02\3&11583659&0&18"#
    static let standard = #"PCI\VEN_1AF4&DEV_1050&SUBSYS_11011AF4&REV_01\3&11583659&0&18"#

    @Test func listsTheGPUsDriversAndInstallsOne() async throws {
        let requests = GuestAgentClientClipboardTests.Requests()
        let agent = try ScriptedAgent { id, method, params, data in
            requests.record(method, params, data)
            switch method {
            case "device/install": return .send([ScriptedAgent.result(id, ["restart": true])])
            default:
                return .send([
                    ScriptedAgent.result(
                        id,
                        [
                            "devices": [
                                [
                                    "instance": Self.accelerated, "present": true, "inf": "oem4.inf",
                                    "version": "100.6.101.58000",
                                ],
                                ["instance": Self.standard, "present": false, "inf": "oem0.inf"],
                                ["instance": Self.standard + "1", "present": true, "problem": 43],
                            ]
                        ])
                ])
            }
        }
        let client = try await agent.connect()

        #expect(
            try await client.deviceDrivers(matching: WindowsGraphicsDriver.gpuID) == [
                GuestDeviceDriver(
                    instance: Self.accelerated, present: true, inf: "oem4.inf", version: "100.6.101.58000"),
                GuestDeviceDriver(instance: Self.standard, present: false, inf: "oem0.inf"),
                GuestDeviceDriver(instance: Self.standard + "1", present: true, problem: 43),
            ])
        let inf = WindowsGraphicsDriver.current.stagedSetupFile
        #expect(try await client.installDriver(inf, on: WindowsGraphicsDriver.acceleratedGPUID))

        #expect(requests.methods == ["device/drivers", "device/install"])
        let sent = try requests.all.map { try JSONSerialization.jsonObject(with: $0.json) as? [String: String] }
        #expect(sent[0] == ["id": WindowsGraphicsDriver.gpuID])
        #expect(sent[1] == ["inf": inf, "id": WindowsGraphicsDriver.acceleratedGPUID])
    }

    @Test func aRefusedInstallIsTheGuestsError() async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([
                ScriptedAgent.error(
                    id, code: -32000,
                    message:
                        "UpdateDriverForPlugAndPlayDevices: The hash for the file is not present (os error -536870353)")
            ])
        }
        let client = try await agent.connect()

        await #expect {
            _ = try await client.installDriver(#"C:\a.inf"#, on: WindowsGraphicsDriver.acceleratedGPUID)
        } throws: { error in
            guard case .guestRequestFailed(let reason) = error as? ServiceError else { return false }
            return reason.contains("UpdateDriverForPlugAndPlayDevices")
        }
        #expect(client.isConnected)
    }

    // An instance with a space or past 200 bytes, an INF that is a path, a version of letters, a problem code past
    // Windows' or for a device that is not there, or more devices than a guest has: a broken agent.
    @Test func closesTheConnectionOnDevicesOutOfShape() async throws {
        let device: [String: Any] = ["instance": Self.accelerated, "present": true]
        let replies: [[String: Any]] = [
            device.merging(["instance": "PCI VEN"]) { $1 },
            device.merging(["instance": String(repeating: "P", count: 201)]) { $1 },
            device.merging(["inf": #"C:\Windows\INF\oem4.inf"#]) { $1 },
            device.merging(["inf": "oem4.sys"]) { $1 },
            device.merging(["version": "100.six"]) { $1 },
            device.merging(["version": "100.65536"]) { $1 },
            device.merging(["version": "1.2.3.4.5"]) { $1 },
            device.merging(["problem": 256]) { $1 },
            device.merging(["present": false, "problem": 43]) { $1 },
        ]
        let many = (0...GuestDeviceDriver.mostDevices).map { device.merging(["instance": "PCI\\\($0)"]) { $1 } }
        for devices in replies.map({ [$0] }) + [many] {
            let json = try JSONSerialization.data(withJSONObject: ["devices": devices])
            let agent = try ScriptedAgent { id, _, _, _ in
                .send([ScriptedAgent.result(id, (try? JSONSerialization.jsonObject(with: json)) ?? [:])])
            }
            let client = try await agent.connect()

            await #expect(throws: ServiceError.self, "\(devices.first ?? [:])") {
                _ = try await client.deviceDrivers(matching: WindowsGraphicsDriver.gpuID)
            }
            #expect(!client.isConnected, "\(devices.first ?? [:])")
        }
    }
}
