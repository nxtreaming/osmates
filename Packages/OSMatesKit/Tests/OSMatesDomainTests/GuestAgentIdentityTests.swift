import Foundation
import OSMatesDomain
import Testing

@Suite struct GuestAgentIdentityTests {
    let build = String(repeating: "3fa2c1d0", count: 8)

    @Test func aBuildIsASHA256InLowercaseHex() throws {
        let parsed = try GuestAgentBuild(build)

        #expect(parsed.short == "3fa2c1d0")
        for text in [build.uppercased(), String(build.dropLast()), build + "0", String(build.dropLast()) + "g"] {
            #expect(throws: GuestAgentIdentityError.invalidBuild(text)) { try GuestAgentBuild(text) }
        }
    }

    @Test func describesAnAgentByVersionAndShortBuild() throws {
        let identity = GuestAgentIdentity(
            version: "0.2.0", build: try GuestAgentBuild(build), system: .windows, architecture: "aarch64")

        #expect(identity.description == "0.2.0 (3fa2c1d0)")
        try identity.validate()
    }

    // The guest is untrusted: what it says about itself is short and printable.
    @Test func refusesAnIdentityThatIsNotShortAndPrintable() throws {
        var identity = GuestAgentIdentity(
            version: "0.2.0", build: try GuestAgentBuild(build), system: .linux, architecture: "aarch64")

        identity.version = String(repeating: "1", count: 65)
        #expect(throws: GuestAgentIdentityError.invalidVersion) { try identity.validate() }
        identity.version = "0.2.0\n"
        #expect(throws: GuestAgentIdentityError.invalidVersion) { try identity.validate() }
        identity.version = "0.2.0"
        identity.architecture = "ARM 64"
        #expect(throws: GuestAgentIdentityError.invalidArchitecture) { try identity.validate() }
    }

    @Test func keepsAFailedUpdatesReasonPrintableAndShort() throws {
        let failed = GuestAgentFailedUpdate(
            build: try GuestAgentBuild(build),
            reason: "Access is denied.\r\n\u{1B}[31m" + String(repeating: "é", count: 600))

        #expect(failed.reason.hasPrefix("Access is denied.  [31m"))
        #expect(failed.reason.utf8.count <= GuestAgentFailedUpdate.maximumReason)
        #expect(failed.reason.utf8.count > GuestAgentFailedUpdate.maximumReason - 2)
        #expect(failed.reason.hasSuffix("é"))
    }

    @Test func describesTheUpdateEvents() {
        #expect(
            VirtualMachineEvent.Kind.agentUpdating(from: "0.2.0 (01010101)", to: "0.2.0 (aaaaaaaa)").description
                == "updating the guest agent from 0.2.0 (01010101) to 0.2.0 (aaaaaaaa)")
        #expect(
            VirtualMachineEvent.Kind.agentConnected(agent: "0.2.0 (aaaaaaaa)").description
                == "guest agent 0.2.0 (aaaaaaaa) connected")
        #expect(
            VirtualMachineEvent.Kind.agentUpdateFailed(reason: "Defender blocked it").description
                == "the guest agent could not be updated: Defender blocked it")
    }

    @Test func aManifestNamesEachSystemOnceInsideTheResources() throws {
        let digest = String(repeating: "0", count: 64)
        let build = try GuestAgentBuild(self.build)
        func entry(_ system: GuestOperatingSystem, _ file: String, sha256: String? = nil) -> GuestAgentManifest.Entry {
            GuestAgentManifest.Entry(
                system: system, architecture: "aarch64", version: "0.2.0", file: file, sha256: sha256 ?? digest,
                agentSHA256: build)
        }

        try GuestAgentManifest(agents: [
            entry(.linux, "osmates-agent-linux-arm64"), entry(.macOS, "MacGuestTools/OSMates Agent.pkg"),
        ]).validate()
        #expect(throws: GuestAgentManifestError.duplicateSystem(.linux)) {
            try GuestAgentManifest(agents: [entry(.linux, "a"), entry(.linux, "b")]).validate()
        }
        for file in ["/etc/passwd", "../agent", "MacGuestTools//agent", ""] {
            #expect(throws: GuestAgentManifestError.invalidFile(file)) {
                try GuestAgentManifest(agents: [entry(.linux, file)]).validate()
            }
        }
        #expect(throws: GuestAgentManifestError.invalidDigest("a")) {
            try GuestAgentManifest(agents: [entry(.linux, "a", sha256: "abc")]).validate()
        }
    }
}
