import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesStorage
import Testing

// The machine's key made by ssh-keygen, the pinned host keys, and OSMates' ssh_config as ssh reads it (ADR-0056).
extension FileMachineStoreTests {
    func mode(of url: URL) throws -> Int? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    static func run(_ tool: String, _ arguments: [String]) throws -> String {
        let process = Process()
        process.executableURL = URL(filePath: tool)
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    @Test func makesTheMachinesKeyOnceWithSSHKeygen() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)

        let key = try await store.sshKey(for: configuration.id, name: "dev")

        #expect(key.type == "ssh-ed25519")
        #expect(try mode(of: bundle.sshIdentity) == 0o600)
        #expect(try mode(of: bundle.sshFolder) == 0o700)
        let derived = try SSHPublicKey(line: Self.run("/usr/bin/ssh-keygen", ["-y", "-f", bundle.sshIdentity.path]))
        #expect(derived == key)
        let comment = try String(contentsOf: bundle.sshIdentity.appendingPathExtension("pub"), encoding: .utf8)
        #expect(comment.hasSuffix(" osmates dev\n"))
        #expect(try await store.sshKey(for: configuration.id, name: "dev") == key)

        try FileManager.default.removeItem(at: bundle.sshIdentity.appendingPathExtension("pub"))
        #expect(try await store.sshKey(for: configuration.id, name: "dev") == key, "the public key is derived again")
    }

    @Test func pinsHostKeysInAFileOnlyItsOwnerReads() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        #expect(try await store.pinnedHostKeys(for: configuration.id) == nil)
        let keys = try [
            "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKx486SkxSYQRKNGegDs5OqhOs+OOcmWmQpF7H7BG5ql",
            "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBDXdCjEgLyQUVJ9ESBnUuxq6fsvw6eGQ"
                + "KrOF+EDabGvCqiN4Ke8044E7hk9INBzWurQoouQaIJ1PRNKGTVa8s3g=",
        ].map { try SSHPublicKey(line: $0) }

        try await store.pinHostKeys(keys, alias: "4f2c", for: configuration.id)

        #expect(try await store.pinnedHostKeys(for: configuration.id) == keys)
        #expect(try mode(of: bundle.sshKnownHosts) == 0o600)
        let text = try String(contentsOf: bundle.sshKnownHosts, encoding: .utf8)
        #expect(text == keys.map { $0.knownHostsLine(alias: "4f2c") + "\n" }.joined())
    }

    @Test func refusesAPinItCannotRead() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        try FileManager.default.createDirectory(at: bundle.sshFolder, withIntermediateDirectories: true)

        for contents in [Data("garbage\n4f2c not-a-key\n".utf8), Data(), Data([0xFF, 0xFE, 0x0A])] {
            try contents.write(to: bundle.sshKnownHosts)
            await #expect(throws: StorageError.self) { try await store.pinnedHostKeys(for: configuration.id) }
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: bundle.sshKnownHosts.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: bundle.sshKnownHosts.path)
        }
        await #expect(throws: StorageError.self) { try await store.pinnedHostKeys(for: configuration.id) }
    }

    @Test func aCloneGetsNeitherKeyNorPin() async throws {
        let source = configuration()
        _ = try await store.create(source, rootDiskFrom: baseImage, seed: seed)
        _ = try await store.sshKey(for: source.id, name: "dev")
        let clone = configuration(name: "web")

        let bundle = try await store.clone(clone, from: source.id, files: nil, seed: nil)

        #expect(!FileManager.default.fileExists(atPath: bundle.sshFolder.path))
    }

    // The bundle waits in the trash; the private key and the pin do not wait with it.
    @Test func deletesTheKeyAndThePinAtOnce() async throws {
        let (store, gate) = gatedStore()
        let configuration = configuration()
        _ = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        _ = try await store.sshKey(for: configuration.id, name: "dev")
        let hostKey = try SSHPublicKey(
            line: "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKx486SkxSYQRKNGegDs5OqhOs+OOcmWmQpF7H7BG5ql")
        try await store.pinHostKeys([hostKey], alias: "4f2c", for: configuration.id)

        try await store.delete(configuration.id)

        let trashed = try #require(trashed(by: store).first.map { MachineBundle(url: $0) })
        #expect(FileManager.default.fileExists(atPath: trashed.configuration.path), "the bundle waits in the trash")
        #expect(!FileManager.default.fileExists(atPath: trashed.sshFolder.path))
        gate.open()
        await store.trash.settle()
    }

    // ssh -G prints what ssh would use, without connecting: the machine's options win over the person's `Host *`.
    @Test func writesAConfigurationSSHReads() async throws {
        let configuration = configuration()
        let bundle = try await store.create(configuration, rootDiskFrom: baseImage, seed: seed)
        let entry = SSHHostEntry(
            names: SSHNames(machine: "dev"), id: configuration.id, user: "dat", identity: bundle.sshIdentity,
            knownHosts: bundle.sshKnownHosts)
        let command = URL(filePath: "/Applications/OSMates.app/Contents/Helpers/osmates")
        try await store.writeSSHConfiguration(SSHConfiguration.text(for: [entry], command: command))
        #expect(try mode(of: store.sshConfiguration) == 0o600)
        let person = root.appending(path: "person-config")
        try """
        Include "\(store.sshConfiguration.path)"

        Host *
          User x
          Port 2222
          ForwardAgent yes
          ForwardX11 yes
          ControlMaster auto
          ControlPath ~/.ssh/%C
          ProxyJump b
          IdentityFile ~/.ssh/id_work

        """.write(to: person, atomically: true, encoding: .utf8)

        let printed = try Self.run("/usr/bin/ssh", ["-G", "-F", person.path, "dev.osmates"])
        let options = Dictionary(
            printed.split(separator: "\n").map { line -> (String, String) in
                let parts = line.split(separator: " ", maxSplits: 1)
                return (String(parts[0]), parts.count > 1 ? String(parts[1]) : "")
            }, uniquingKeysWith: { first, _ in first })

        #expect(options["user"] == "dat")
        #expect(options["port"] == "22")
        #expect(options["hostkeyalias"] == configuration.id.description.lowercased())
        #expect(options["userknownhostsfile"]?.contains(bundle.sshKnownHosts.path) == true)
        #expect(options["globalknownhostsfile"] == "/dev/null")
        #expect(options["stricthostkeychecking"] == "true")
        #expect(options["updatehostkeys"] == "false")
        #expect(options["forwardagent"] == "no")
        #expect(options["forwardx11"] == "no")
        #expect(options["controlpath"] == nil)
        #expect(options["proxyjump"] == nil)
        #expect(options["proxyusefdpass"] == "yes")
        #expect(options["proxycommand"] == "'\(command.path)' ssh-proxy \(configuration.id) %p '%r'")
        #expect(options["identityfile"]?.contains(bundle.sshIdentity.path) == true)
        #expect(printed.components(separatedBy: "\n").filter { $0.hasPrefix("identityfile ") }.count == 2)
        #expect(options["identitiesonly"] == "yes")
    }
}
