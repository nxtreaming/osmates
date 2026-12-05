import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

// A machine's name, its host name, the library's one namespace, references, defaults and the migration (ADR-0235).
@Suite struct MachineNameTests {
    @Test func normalizesToOneLineOfNFC() {
        let decomposed = "Ma\u{0301}y"
        #expect(MachineName.normalized(decomposed) == "Máy")
        #expect(MachineName.normalized("  Build \t\n Server\u{00A0} ") == "Build Server")
        #expect(MachineName.normalized("A\u{3000}B") == "A B")
    }

    @Test func takesFreeTextInAnyScript() {
        for name in ["Windows 11", "Build Server", "Máy ảo của tôi", "開発マシン", "Dev 🛠", "Persian\u{200C}Name", "👩‍💻"] {
            #expect(MachineName.problem(of: name) == nil, "\(name)")
        }
    }

    @Test func refusesWhatIsNoName() {
        #expect(MachineName.problem(of: "") == .empty)
        #expect(MachineName.problem(of: "\u{200D}\u{FE0F}") == .empty, "joiners alone show nothing")
        #expect(MachineName.problem(of: String(repeating: "a", count: 64)) == nil)
        #expect(MachineName.problem(of: String(repeating: "a", count: 65)) == .tooLong)
        for hidden in ["a\u{202E}b", "a\u{E0041}b", "a\u{200B}b", "a\u{7}b"] {
            #expect(MachineName.problem(of: hidden) == .hiddenCharacters, "\(hidden.unicodeScalars.map(\.value))")
        }
        #expect(MachineName.problem(of: "a/b") == .separator)
        #expect(MachineName.problem(of: "a:b") == .separator)
        #expect(MachineName.problem(of: VirtualMachineID().description) == .identifier)
        #expect(MachineName.problem(of: VirtualMachineID().description.lowercased()) == .identifier)
    }

    @Test func keysFoldCaseAndKeepAccents() {
        #expect(MachineName.key("UBUNTU") == MachineName.key("ubuntu"))
        #expect(MachineName.key("Ubuntu") == MachineName.key(" ubuntu "))
        #expect(MachineName.key("Máy") != MachineName.key("May"))
        #expect(MachineName.key("MÁY ẢO".decomposedStringWithCanonicalMapping) == MachineName.key("máy ảo"))
        #expect(MachineName.key("Ubuntu\u{200D}") == MachineName.key("Ubuntu"), "a joiner shows nothing")
        #expect(MachineName.key("Dev 🛠\u{FE0F}") == MachineName.key("Dev 🛠"), "nor does a variation selector")
    }

    @Test func hostNamesKeepTheLabelRule() {
        for valid in ["dev", "a", "web-1", String(repeating: "a", count: 63)] {
            #expect(HostName.isValid(valid), "\(valid)")
        }
        for invalid in ["", "Dev", "dev_1", "-dev", "dev-", "dev.local", String(repeating: "a", count: 64)] {
            #expect(!HostName.isValid(invalid), "\(invalid)")
        }
        #expect(HostName.windowsProblem(of: "a-name-of-fifte") == nil)
        #expect(HostName.windowsProblem(of: "a-name-too-long1") == .windowsHostNameTooLong(maximum: 15))
        #expect(HostName.windowsProblem(of: "2026") == .windowsHostNameAllDigits)
    }

    @Test func makesAHostNameFromAName() {
        #expect(HostName.base(from: "Windows 11") == "windows-11")
        #expect(HostName.base(from: "Windows 11 2") == "windows-11-2")
        #expect(HostName.base(from: "Ubuntu") == "ubuntu")
        #expect(HostName.base(from: "macOS") == "macos")
        #expect(HostName.base(from: "macOS for Xcode") == "macos-for-xcode")
        #expect(HostName.base(from: "Build Server") == "build-server")
        #expect(HostName.base(from: "Máy ảo của tôi") == "may-ao-cua-toi")
        #expect(HostName.isValid(HostName.base(from: "開発マシン")))
        #expect(HostName.base(from: "!!!", system: .linux) == "linux")
        #expect(HostName.base(from: "!!!", system: .macOS) == "macos")
        #expect(HostName.base(from: "2026", system: .windows, windowsFromISO: true) == "windows-2026")
        #expect(
            HostName.base(from: "My Very Long Windows Machine", system: .windows, windowsFromISO: true)
                == "my-very-long-wi")
        #expect(HostName.base(from: String(repeating: "a", count: 80)).count == 63)
    }

    @Test func numbersAHostNamePastTheOnesInUse() {
        let taken: Set<String> = ["ubuntu", "ubuntu-2"]
        #expect(HostName.derived(from: "Ubuntu") { taken.contains($0) } == "ubuntu-3")
        let long = String(repeating: "a", count: 63)
        let numbered = HostName.numbered(long) { $0 == long }
        #expect(numbered.count == 63 && numbered.hasSuffix("-2"))
        let ten = HostName.numbered("windows", limit: 15) { $0 != "windows-10" }
        #expect(ten == "windows-10")
    }

    @Test func oneNamespaceForNamesAndHostNames() {
        let ubuntu = VirtualMachineID()
        let index = MachineNameIndex([
            .init(.machine(ubuntu), name: "Ubuntu", hostName: "ubuntu"),
            .init(.creation(VirtualMachineID()), name: "Build Server", hostName: "build-server"),
            .init(.reserved, name: "Pulling", hostName: "pulling"),
        ])
        #expect(index.isTaken("UBUNTU"))
        #expect(index.isTaken("build-server"))
        #expect(index.isTaken("pulling"))
        #expect(!index.isTaken("Ubuntu", besides: ubuntu), "a machine may keep its own names")
        #expect(
            index.problem(with: MachineNames(name: "ubuntu", hostName: "web"))
                == MachineRequestProblem(.name, .nameTaken("ubuntu")))
        #expect(
            index.problem(with: MachineNames(name: "Web", hostName: "build-server"))
                == MachineRequestProblem(.hostName, .nameTakenByCreation("build-server")))
        #expect(
            index.problem(with: MachineNames(name: "Web", hostName: "build-server"), checkingHostName: false) == nil)
    }

    @Test func suggestsTheFamilyNameNumberedWithItsHostName() {
        let empty = MachineNameIndex()
        #expect(empty.suggestion(for: .windows) == MachineNames(name: "Windows 11", hostName: "windows-11"))
        let index = MachineNameIndex(taken: ["ubuntu"])
        #expect(index.suggestion(for: "Ubuntu", system: .linux) == MachineNames(name: "Ubuntu 2", hostName: "ubuntu-2"))
        // A renamed machine that kept its host name moves the default too.
        let renamed = MachineNameIndex([.init(.machine(VirtualMachineID()), name: "Mine", hostName: "debian")])
        #expect(
            renamed.suggestion(for: "Debian", system: .linux) == MachineNames(name: "Debian 2", hostName: "debian-2"))
    }

    @Test func templatesHaveFamilyNames() throws {
        let names = Dictionary(uniqueKeysWithValues: MachineTemplate.catalog().map { ($0.id, $0.machineName) })
        #expect(names["windows"] == "Windows 11")
        #expect(names["macos"] == "macOS")
        #expect(names["macos-xcode"] == "macOS for Xcode")
        #expect(names["debian-13"] == "Debian")
        #expect(names["debian-13-desktop"] == "Debian")
        #expect(names["ubuntu-26.04"] == "Ubuntu")
        #expect(names["ubuntu-26.04-server-iso"] == "Ubuntu")
        #expect(names["fedora-44-workstation-iso"] == "Fedora")
        #expect(names["centos-stream-10-iso"] == "CentOS Stream")
        #expect(names["opensuse-leap-16.0-iso"] == "openSUSE Leap")
        #expect(names["omarchy"] == "Omarchy")
        #expect(names["freebsd-15.1"] == "FreeBSD")
        #expect(names["linux-iso"] == "Linux")
        #expect(names["agent-linux"] == "agent-linux")
        for (id, name) in names {
            #expect(MachineName.problem(of: name) == nil, "\(id)")
        }
    }

    @Test func resolvesAnIdentifierThenAHostNameThenAName() {
        struct Machine {
            var id = VirtualMachineID()
            var name: String
            var hostName: String?
        }
        let build = Machine(name: "Build Server", hostName: "build")
        let dev = Machine(name: "dev", hostName: "dev")
        let specRun = Machine(name: "Spec", hostName: nil)
        let machines = [build, dev, specRun]
        func resolve(_ text: String) -> VirtualMachineID? {
            MachineReference(text).resolve(machines, id: \.id, name: \.name, hostName: \.hostName)?.id
        }
        #expect(resolve(build.id.description.lowercased()) == build.id)
        #expect(resolve("BUILD") == build.id)
        #expect(resolve("build server") == build.id)
        #expect(resolve(" Build   Server ") == build.id)
        #expect(resolve("spec") == specRun.id)
        #expect(resolve(VirtualMachineID().description) == nil, "an identifier never falls through to names")
        #expect(resolve("nobody") == nil)
    }
}

// Version 1 had one name, which version 2 keeps as the name and takes as the host name (ADR-0235 point 10).
@Suite struct MachineConfigurationMigrationTests {
    // A configuration as 0.2.0 wrote it: version 1, one name.
    static func versionOne(name: String = "dev") throws -> Data {
        let configuration = MachineConfiguration(
            name: name, cpuCount: 2, memorySize: 2 << 30, diskSize: 32 << 30, network: nil,
            account: GuestAccount(user: "me"), guestHostName: name)
        var object = try #require(JSONSerialization.jsonObject(with: configuration.encoded()) as? [String: Any])
        object["version"] = 1
        object["hostName"] = nil
        return try JSONSerialization.data(withJSONObject: object)
    }

    @Test func versionOneTakesItsNameAsItsHostName() throws {
        let configuration = try MachineConfiguration.decode(Self.versionOne())
        #expect(configuration.version == 2)
        #expect(configuration.name == "dev" && configuration.hostName == "dev")
        #expect(configuration.guestHostName == "dev")
        let encoded = try JSONSerialization.jsonObject(with: configuration.encoded()) as? [String: Any]
        #expect(encoded?["version"] as? Int == 2)
        #expect(encoded?["hostName"] as? String == "dev")
    }

    @Test func refusesANewerVersion() {
        let newer = Data(#"{"version":3,"name":"dev"}"#.utf8)
        #expect(throws: MachineConfigurationError.newerVersion(3)) { try MachineConfiguration.decode(newer) }
    }

    @Test func migratesEveryMachineOfAList() throws {
        var object: [String: Any] = [
            "machines": [
                try #require(JSONSerialization.jsonObject(with: Self.versionOne()) as? [String: Any]),
                try #require(JSONSerialization.jsonObject(with: Self.versionOne(name: "web")) as? [String: Any]),
            ]
        ]
        try MachineConfigurationMigration.migrate(machinesIn: &object, key: "machines")
        let machines = try #require(object["machines"] as? [[String: Any]])
        #expect(machines.map { $0["hostName"] as? String } == ["dev", "web"])
        #expect(machines.allSatisfy { $0["version"] as? Int == 2 })
    }
}

// A rename's timing, coding and what it changes (ADR-0235 point 8).
@Suite struct MachineRenameChangeTests {
    @Test func aNameAtAnyTimeAndAHostNameWhileStopped() {
        #expect(MachineSettingChange.rename(name: "Web", hostName: nil).timing == .anyTime)
        #expect(MachineSettingChange.rename(name: nil, hostName: "web").timing == .whileStopped)
        #expect(MachineSettingChange.rename(name: "Web", hostName: "web").timing == .whileStopped)
    }

    @Test func codesItsTwoNames() throws {
        let change = MachineSettingChange.rename(name: "Build Server", hostName: "build")
        let decoded = try JSONDecoder().decode(MachineSettingChange.self, from: JSONEncoder().encode(change))
        #expect(decoded == change)
    }

    @Test func changesTheConfigurationAndTheRunsTitle() {
        var configuration = MachineConfiguration(
            name: "dev", cpuCount: 2, memorySize: 2 << 30, diskSize: 32 << 30, network: nil,
            account: GuestAccount(user: "me"))
        MachineSettingChange.rename(name: "Build Server", hostName: nil).apply(to: &configuration)
        #expect(configuration.name == "Build Server" && configuration.hostName == "dev")
        MachineSettingChange.rename(name: nil, hostName: "build").apply(to: &configuration)
        #expect(configuration.hostName == "build")
        var spec = configuration.spec(in: MachineBundle(library: URL(filePath: "/"), id: configuration.id))
        MachineSettingChange.rename(name: "Web", hostName: nil).apply(to: &spec)
        #expect(spec.name == "Web")
    }
}
