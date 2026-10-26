import Foundation
import OSMatesApplication
import OSMatesDomain
import Testing

@testable import OSMatesGuestAgent

// usb/controllers, which decides whether a Linux guest's memory is saved; its addresses and drivers are shown, so the
// host takes only what sysfs and the kernel name (ADR-0079).
extension GuestAgentClientTests {
    @Test func namesTheUSBControllersAndTheirDrivers() async throws {
        let agent = try ScriptedAgent { id, method, _, _ in
            #expect(method == "usb/controllers")
            return .send([
                ScriptedAgent.result(
                    id,
                    ["controllers": [["address": "0000:00:0b.0", "driver": "xhci_hcd"], ["address": "0000:00:0c.0"]]])
            ])
        }
        let client = try await agent.connect()

        #expect(
            try await client.usbControllers() == [
                GuestUSBController(address: "0000:00:0b.0", driver: "xhci_hcd"),
                GuestUSBController(address: "0000:00:0c.0"),
            ])
    }

    @Test(arguments: [
        ["address": "../../etc"], ["address": "0000:00:0b.8"], ["address": "0000:00:0b.0", "driver": ""],
        ["address": "0000:00:0b.0", "driver": "xhci\u{1B}[31m"],
        ["address": "0000:00:0b.0", "driver": String(repeating: "x", count: 65)],
    ])
    func closesTheConnectionOnAControllerSysfsWouldNotName(_ controller: [String: String]) async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.result(id, ["controllers": [controller]])])
        }
        let client = try await agent.connect()

        await #expect {
            _ = try await client.usbControllers()
        } throws: { error in
            if case .guestAgentUnavailable = error as? ServiceError { true } else { false }
        }
        #expect(!client.isConnected)
    }

    @Test func closesTheConnectionOnTooManyControllers() async throws {
        let controllers = (0...GuestAgentClient.mostUSBControllers).map {
            ["address": String(format: "0000:00:%02x.0", $0)]
        }
        let agent = try ScriptedAgent { id, _, _, _ in .send([ScriptedAgent.result(id, ["controllers": controllers])]) }
        let client = try await agent.connect()

        await #expect(throws: ServiceError.self) { try await client.usbControllers() }
        #expect(!client.isConnected)
    }
}
