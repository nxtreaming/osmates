import Foundation
import OSMatesDomain
import Testing
import Virtualization

// A library Linux machine made with no flag starts with Secure Boot on when its image's shim is signed under
// Microsoft's 2011 UEFI CA, as the guest's mokutil reads it, and `vm set --no-secure-boot` turns it off from the next
// start; an image whose loader is not signed keeps its store, and `--secure-boot` with it is refused (ADR-0167).
extension IntegrationTests.CloudImages {
    // mokutil reads SecureBoot and SetupMode; the catalog's cloud images may lack it.
    func secureBootState(in name: String, environment: IntegrationEnvironment) throws -> String {
        let install =
            "command -v mokutil > /dev/null || { if command -v apt-get > /dev/null; then "
            + "DEBIAN_FRONTEND=noninteractive apt-get install -y -q mokutil; else dnf install -y -q mokutil; fi; } "
            + "> /dev/null 2>&1; mokutil --sb-state"
        return try environment.guestOutput(name, "/bin/sh", "-c", install)
    }

    func lockdown(in name: String, environment: IntegrationEnvironment) -> String {
        (try? environment.guestOutput(name, "cat", "/sys/kernel/security/lockdown")) ?? "unreadable"
    }

    @Test(.timeLimit(.minutes(60)), arguments: ["debian-13", "ubuntu-26.04"])
    func startsWithSecureBootAndTurnsItOff(from image: String) async throws {
        let environment = try #require(environment)
        let name = "it-sb-\(image.prefix { $0 != "-" })-\(UUID().uuidString.prefix(6).lowercased())"
        let machine = try PublishedJSON.decoder().decode(
            MachineDetails.self,
            from: Data(
                environment.run(
                    environment.cli, "vm", "create", name, "--image", image, "--memory", "2G", "--disk", "8G",
                    "--json", timeout: .seconds(2700)
                ).utf8))
        defer { environment.remove(name) }
        #expect(machine.secureBoot == true, "made with no flag")

        // (1) On: the guest's firmware says so, its kernel is locked down, and the agent answers.
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        #expect(try secureBootState(in: name, environment: environment).contains("SecureBoot enabled"))
        print("\(image) with Secure Boot: lockdown \(lockdown(in: name, environment: environment))")
        #expect(try environment.guestOutput(name, "systemctl", "is-active", "osmates-agent") == "active")
        #expect(try environment.run(environment.cli, "vm", "info", name).contains("Secure Boot: on"))

        // (2) It changes only while the machine is shut down.
        let running = environment.failure(["vm", "set", name, "--no-secure-boot"])
        #expect(running?.contains("only while it is shut down") == true, "\(running ?? "a running machine took it")")
        try await environment.stopsAndWaits(name)
        let set = try environment.run(environment.cli, "vm", "set", name, "--no-secure-boot")
        #expect(set.contains("Secure Boot: off."), "\(set)")
        #expect(try environment.info(of: name).configuration?.secureBoot == false)

        // (3) Off from the next start, with the keys kept.
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        #expect(try secureBootState(in: name, environment: environment).contains("SecureBoot disabled"))
        #expect(try environment.guestOutput(name, "systemctl", "is-active", "osmates-agent") == "active")

        // (4) On again.
        try await environment.stopsAndWaits(name)
        try environment.run(environment.cli, "vm", "set", name, "--secure-boot")
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        #expect(try secureBootState(in: name, environment: environment).contains("SecureBoot enabled"))
    }
}

extension IntegrationTests.CloudImages {
    // Fedora 44's shim is signed under the 2023 CA alone, and its system did not start with Secure Boot on: a machine
    // made with no flag leaves the store, starts and answers with Secure Boot disabled (ADR-0167).
    @Test(.timeLimit(.minutes(60)))
    func aFedoraMachineStartsWithoutSecureBoot() async throws {
        let environment = try #require(environment)
        let name = "it-sb-fedora-off-\(UUID().uuidString.prefix(6).lowercased())"
        let machine = try PublishedJSON.decoder().decode(
            MachineDetails.self,
            from: Data(
                environment.run(
                    environment.cli, "vm", "create", name, "--image", "fedora-44", "--memory", "2G", "--disk", "8G",
                    "--json", timeout: .seconds(2700)
                ).utf8))
        defer { environment.remove(name) }
        #expect(machine.secureBoot == nil, "made with no flag")
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        #expect(try secureBootState(in: name, environment: environment).contains("SecureBoot disabled"))
        #expect(try environment.run(environment.cli, "vm", "info", name).contains("Secure Boot: off."))
    }
}

extension IntegrationTests.CustomImages {
    // Alpine's Limine is not signed: its machine keeps its store as the firmware makes it, and asking for Secure Boot
    // is refused after the unpack, with no creation left and the image cached.
    @Test(.timeLimit(.minutes(30)))
    func anUnsignedLoaderKeepsItsStoreAndRefusesSecureBoot() async throws {
        let environment = try #require(environment)
        let image = try #require(Self.images.first { $0.name == "alpine" })
        guard case .url(let url, let checksum) = image.source else {
            Issue.record("Alpine comes by URL")
            return
        }
        let refused = "it-alpine-sb-\(UUID().uuidString.prefix(6).lowercased())"
        let reason = environment.failure([
            "vm", "create", refused, "--image", url, "--checksum", checksum, "--secure-boot",
        ])
        #expect(
            reason?.contains("Secure Boot would stop this image: its \\EFI\\BOOT\\BOOTAA64.EFI on") == true,
            "\(reason ?? "it was made")")
        #expect(reason?.contains("not signed with a key the firmware trusts") == true)
        #expect(try !environment.run(environment.cli, "vm", "list").contains(refused), "no creation is left")

        let started = ContinuousClock.now
        let machine = try Self.decoder.decode(
            MachineDetails.self,
            from: Data(
                environment.run(
                    environment.cli, "vm", "create", refused, "--image", url, "--checksum", checksum, "--json",
                    timeout: .seconds(1200)
                ).utf8))
        defer { environment.remove(refused) }
        print("Alpine from the cache in \(ContinuousClock.now - started)")
        #expect(machine.secureBoot == nil)
        #expect(try environment.run(environment.cli, "vm", "info", refused).contains("Secure Boot: off."))
    }
}

extension IntegrationTests {
    // On the Mac, with no guest: what Virtualization.framework's default enrollment writes is what the boot check
    // trusts, so that a macOS update that changes it fails here and not in every pull request. The store's Secure Boot
    // calls are macOS 27's (ADR-0221).
    @Suite struct SecureBootStore {
        @available(macOS 27.0, *)
        @Test func theDefaultEnrollmentIsTheDomainsLists() throws {
            let folder = FileManager.default.temporaryDirectory.appending(
                path: "osmates-secure-boot-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let store = try VZEFIVariableStore(creatingVariableStoreAt: folder.appending(path: "nvram.bin"))
            try store.enrollDefaultSecureBootSignatures()
            let enrolled = try store.enrolledSecureBootSignatures
            func certificates(_ lists: [VZEFISignatureList]) -> [Data] {
                lists.flatMap(\.signatures).compactMap {
                    if case .x509Certificate(let certificate) = $0 {
                        SecCertificateCopyData(certificate) as Data
                    } else {
                        nil
                    }
                }
            }
            #expect(certificates(enrolled.keyExchangeKeys) == SecureBoot.virtualizationKeyExchangeKeys.map(\.der))
            #expect(certificates(enrolled.dbSignatures) == SecureBoot.virtualizationSignatureDatabase.map(\.der))
            let revoked = enrolled.dbxSignatures.flatMap(\.signatures).compactMap {
                if case .sha256(let digest) = $0 { digest.map { String(format: "%02x", $0) }.joined() } else { nil }
            }
            #expect(Set(SecureBoot.revokedImages).isSubset(of: Set(revoked)))
        }
    }
}
