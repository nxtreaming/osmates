import Foundation
import OSMatesDomain
import Testing

// ADR-0167: a Linux machine's Secure Boot, on by default for a signed loader, three states in config.json, changed
// while the machine is shut down, and refused for Windows and macOS.
@Suite struct LinuxSecureBootTests {
    static let loader = "\\EFI\\BOOT\\BOOTAA64.EFI on partition 15 (EFI system)"
    static let microsoft = ["Microsoft Corporation UEFI CA 2011"]

    @Test func aSignedLoaderTurnsItOnAndAnotherLeavesTheStore() throws {
        #expect(try LinuxSecureBoot.forNewMachine(requested: nil, signers: Self.microsoft, loader: Self.loader) == true)
        #expect(try LinuxSecureBoot.forNewMachine(requested: nil, signers: [], loader: Self.loader) == nil)
        #expect(try LinuxSecureBoot.forNewMachine(requested: nil, signers: nil, loader: nil) == nil)
        let both = Self.microsoft + ["Microsoft UEFI CA 2023"]
        #expect(try LinuxSecureBoot.forNewMachine(requested: nil, signers: both, loader: Self.loader) == true)
    }

    // Fedora 44's shim is signed under the 2023 CA alone, and its system did not start with Secure Boot on.
    @Test func aLoaderSignedUnderThe2023CAAloneIsOnOnlyWhenAsked() throws {
        let fedora = ["Microsoft UEFI CA 2023"]
        #expect(try LinuxSecureBoot.forNewMachine(requested: nil, signers: fedora, loader: Self.loader) == nil)
        #expect(try LinuxSecureBoot.forNewMachine(requested: true, signers: fedora, loader: Self.loader) == true)
        #expect(LinuxSecureBoot.startedUnder == [SecureBootCertificate.microsoftUEFICA2011.name])
        #expect(!LinuxSecureBoot.startsByDefault(fedora) && LinuxSecureBoot.startsByDefault(Self.microsoft))
    }

    @Test func aRequestTurnsItOffOrOnForASignedLoaderOnly() throws {
        #expect(
            try LinuxSecureBoot.forNewMachine(requested: false, signers: Self.microsoft, loader: Self.loader) == false)
        #expect(try LinuxSecureBoot.forNewMachine(requested: false, signers: [], loader: Self.loader) == false)
        #expect(
            try LinuxSecureBoot.forNewMachine(requested: true, signers: Self.microsoft, loader: Self.loader) == true)
        #expect(throws: SecureBootError.unsignedLoader(Self.loader)) {
            try LinuxSecureBoot.forNewMachine(requested: true, signers: [], loader: Self.loader)
        }
        #expect(throws: SecureBootError.unsignedLoader(nil)) {
            try LinuxSecureBoot.forNewMachine(requested: true, signers: nil, loader: nil)
        }
        #expect(
            SecureBootError.unsignedLoader(Self.loader).description
                == "Secure Boot would stop this image: its \(Self.loader) is not signed with a key the firmware trusts."
        )
    }

    @Test func theSettingHasThreeStatesInConfigAndSpec() throws {
        for setting in [nil, true, false] as [Bool?] {
            var machine = MachineSettingChangeTests.machine(.linux)
            machine.secureBoot = setting
            let data = try JSONEncoder().encode(machine)
            let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect((object["secureBoot"] as? Bool) == setting, "\(String(describing: setting))")
            #expect(setting != nil || object["secureBoot"] == nil)
            #expect(try JSONDecoder().decode(MachineConfiguration.self, from: data).secureBoot == setting)
            guard case .uefi(let boot) = MachineSettingChangeTests.spec(of: machine).boot else {
                Issue.record("a Linux machine boots UEFI")
                return
            }
            #expect(boot.secureBoot == setting)
        }
        #expect(MachineSettingChangeTests.machine(.linux).takesSecureBoot)
        #expect(!MachineSettingChangeTests.machine(.windows).takesSecureBoot)
        #expect(!MachineSettingChangeTests.machine(.macOS).takesSecureBoot)
    }

    @Test func aChangeWaitsForAStoppedLinuxMachineAndWritesTrueOrFalse() throws {
        var machine = MachineSettingChangeTests.machine(.linux)
        var spec = MachineSettingChangeTests.spec(of: machine)
        #expect(MachineSettingChange.secureBoot(true).timing == .whileStopped)
        try MachineSettingChange.secureBoot(true).validate(for: spec)
        MachineSettingChange.secureBoot(true).apply(to: &machine)
        #expect(machine.secureBoot == true)
        MachineSettingChange.secureBoot(false).apply(to: &machine)
        #expect(machine.secureBoot == false)
        let before = spec
        MachineSettingChange.secureBoot(true).apply(to: &spec)
        #expect(spec == before)
        #expect(MachineSettingChange.secureBoot(true).description == "Secure Boot on")
        #expect(MachineSettingChange.secureBoot(false).description == "Secure Boot off")
        #expect(AuditDetail.settingChange(.secureBoot(false)) == ["secureBoot": false])
    }

    @Test func windowsAndMacOSRefuseIt() {
        for system in [GuestOperatingSystem.windows, .macOS] {
            let spec = MachineSettingChangeTests.spec(of: MachineSettingChangeTests.machine(system))
            #expect(throws: SecureBootError.notOnThisMachine) {
                try MachineSettingChange.secureBoot(true).validate(for: spec)
            }
        }
    }

    @Test func aRequestTakesItForLinuxFromADiskOnly() throws {
        let host = HostCapacity(
            processorCount: 10, memorySize: 32 << 30,
            virtualization: EngineLimits(cpuCounts: 1...10, memorySizes: (128 << 20)...(28 << 30)))
        let debian = try #require(MachineTemplate.named("debian-13"))
        var request = MachineRequest(template: debian, name: "dev")
        request.secureBoot = true
        #expect(request.problems(template: debian, host: host).isEmpty)
        #expect(debian.takesSecureBoot && MachineTemplate.linuxImage.takesSecureBoot)
        for template in [MachineTemplate.windows, .macOS] {
            var other = MachineRequest(template: template, name: "other")
            other.secureBoot = false
            #expect(
                other.problems(template: template, host: host).contains(
                    MachineRequestProblem(.secureBoot, .secureBootNotForSystem)))
        }
        let installers = MachineTemplate.catalog().filter { $0.installer != nil }
        #expect(!installers.isEmpty && installers.allSatisfy { !$0.takesSecureBoot })
        #expect(AuditDetail.machineRequest(request)["secureBoot"] == true)
    }

    @Test func virtualizationsDefaultsAreMicrosoftsCAs() {
        #expect(
            SecureBoot.virtualizationSignatureDatabase.map(\.sha256) == [
                "48e99b991f57fc52f76149599bff0a58c47154229b9f8d603ac40d3500248507",
                "f6124e34125bee3fe6d79a574eaa7b91c0e7bd9d929c1a321178efd611dad901",
            ])
        #expect(
            SecureBoot.virtualizationKeyExchangeKeys.map(\.sha256) == [
                "a1117f516a32cefcba3f2d1ace10a87972fd6bbe8fe0d0b996e09e65d802a503",
                "3cd3f0309edae228767a976dd40d9f4affc4fbd5218f2e8cc3c9dd97e8ac6f9d",
            ])
    }
}
