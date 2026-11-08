import Foundation
import Testing

// What macOS in a guest reports of the Mac Virtualization.framework gives it, through system_profiler (ADR-0132).
struct MacIdentity: Hashable, CustomStringConvertible {
    var model: String
    var serialNumber: String
    var platformUUID: String
    var provisioningUDID: String

    static func read(_ machine: String, in environment: IntegrationEnvironment) throws -> MacIdentity {
        let json = try environment.guestOutput(machine, "/usr/sbin/system_profiler", "SPHardwareDataType", "-json")
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        let overview = try #require((object?["SPHardwareDataType"] as? [[String: Any]])?.first, "\(json)")
        func field(_ key: String) throws -> String {
            try #require(overview[key] as? String, "\(key) in \(json)")
        }
        return MacIdentity(
            model: try field("machine_model"), serialNumber: try field("serial_number"),
            platformUUID: try field("platform_UUID"), provisioningUDID: try field("provisioning_UDID"))
    }

    var description: String {
        "model \(model), serial \(serialNumber), platform UUID \(platformUUID), provisioning UDID \(provisioningUDID)"
    }

    // Compare the clone's identity with its source (ADR-0132).
    func kept(by clone: MacIdentity) -> String {
        [
            ("serial number", serialNumber == clone.serialNumber),
            ("platform UUID", platformUUID == clone.platformUUID),
            ("provisioning UDID", provisioningUDID == clone.provisioningUDID),
        ].map { "\($0.0) \($0.1 ? "kept" : "new")" }.joined(separator: ", ")
    }
}
