import Foundation
import Testing

@testable import OSMatesDomain

// ADR-0195: the sample profile in docs/reference, Apple's ManagedPreferences payload, decodes to the policy it says,
// and the JSON Schema there names every key with its type.
@Suite struct ManagedProfileTests {
    static let reference = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "docs/reference")

    static func propertyList(_ text: String) throws -> Any {
        try PropertyListSerialization.propertyList(from: Data(text.utf8), format: nil)
    }

    static func profile(payload: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>PayloadContent</key><array>\(payload)</array>
        <key>PayloadType</key><string>Configuration</string></dict></plist>
        """
    }

    @Test func theSampleProfileDecodes() throws {
        let data = try Data(contentsOf: Self.reference.appending(path: "managed-preferences.mobileconfig"))
        let profile = try PropertyListSerialization.propertyList(from: data, format: nil)
        let policy = ManagedPolicy(values: try ManagedProfile.forcedValues(in: profile))

        #expect(policy.problems.isEmpty)
        var expected = ManagedPolicy(
            shares: false, clipboard: false, dragAndDrop: false, remoteLocal: true, remoteNetwork: false,
            remoteTailnet: false, remoteCloudClients: false, requiredEgress: .allowlist,
            egressRules: [try EgressRule("preset:packages"), try EgressRule("preset:github")])
        expected.auditExportFolder = "~/Library/Logs/OSMates Audit"
        expected.auditExportKeep = 30
        expected.imageRepositories = [RegistryReference(registry: "ghcr.io", repository: "acme/templates")]
        expected.otherMachineSources = true
        expected.imageSigningKeys = [try ImageSigningKey(pem: Self.sampleKey)]
        expected.organizationTeam = AccountTeamID("team_01jbvh7pn9e3sv4bzq4rqk4kzh")
        #expect(policy == expected)
        #expect(policy.managedKeys == ManagedKey.allCases)
    }

    static let sampleKey = """
        -----BEGIN PUBLIC KEY-----
        MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEOaYm0u7HbmElysXyhgRM7/ohkEaY
        i39nnerRXuxy80uYJQGyl23jgTDSne+IqFT/trzDoGgFKeRPSuxPLZQWuQ==
        -----END PUBLIC KEY-----
        """

    @Test func aPayloadOfTheDomainCountsAndSetOnceDoesNot() throws {
        let profile = try Self.propertyList(
            Self.profile(
                payload: """
                    <dict><key>PayloadType</key><string>com.osmates.OSMates</string>
                    <key>PayloadUUID</key><string>A</string><key>AllowClipboard</key><false/></dict>
                    <dict><key>PayloadType</key><string>com.apple.ManagedClient.preferences</string>
                    <key>PayloadContent</key><dict><key>com.osmates.OSMates</key><dict>
                    <key>Set-Once</key><array><dict><key>mcx_preference_settings</key><dict>
                    <key>AllowShares</key><false/></dict></dict></array></dict>
                    <key>com.example.other</key><dict><key>Forced</key><array><dict>
                    <key>mcx_preference_settings</key><dict><key>AllowDragAndDrop</key><false/></dict></dict></array>
                    </dict></dict></dict>
                    """))

        #expect(try ManagedProfile.forcedValues(in: profile) == ["AllowClipboard": .boolean(false)])
    }

    @Test func aFileThatIsNoProfileIsRefused() throws {
        #expect(throws: ManagedProfile.Problem.notAProfile) {
            try ManagedProfile.forcedValues(in: try Self.propertyList("<plist><dict/></plist>"))
        }
    }

    @Test func theSchemaNamesEveryKeyWithItsType() throws {
        let data = try Data(contentsOf: Self.reference.appending(path: "managed-preferences.json"))
        let schema = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let properties = try #require(schema["properties"] as? [String: [String: Any]])

        // AllowsReports is no ManagedKey: OSMatesReports reads it (ADR-0126 point 1).
        #expect(Set(properties.keys) == Set(ManagedKey.allCases.map(\.rawValue) + ["AllowsReports"]))
        #expect(properties["AllowsReports"]?["type"] as? String == "boolean")
        #expect(schema["additionalProperties"] as? Bool == false)
        for key in ManagedKey.allCases {
            let property = try #require(properties[key.rawValue])
            switch key.kind {
            case .boolean: #expect(property["type"] as? String == "boolean", "\(key)")
            case .string:
                #expect(property["type"] as? String == "string", "\(key)")
                #expect(property["enum"] as? [String] == ["allowlist", "blocked"])
            case .strings:
                #expect(property["type"] as? String == "array", "\(key)")
                #expect((property["items"] as? [String: String])?["type"] == "string")
            case .path: #expect(property["type"] as? String == "string", "\(key)")
            case .repositories, .keys:
                #expect(property["type"] as? String == "array", "\(key)")
                #expect((property["items"] as? [String: String])?["type"] == "string")
            case .count:
                #expect(property["type"] as? String == "integer", "\(key)")
                #expect(property["minimum"] as? Int == AuditExportSetting.keepRange.lowerBound)
                #expect(property["maximum"] as? Int == AuditExportSetting.keepRange.upperBound)
            case .team:
                #expect(property["type"] as? String == "string", "\(key)")
                #expect(property["pattern"] as? String == TeamMacReport.Pattern.team)
            }
        }
    }
}
