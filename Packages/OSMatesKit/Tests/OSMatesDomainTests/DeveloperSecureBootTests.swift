#if DEBUG
    import Foundation
    import Testing

    @testable import OSMatesDomain

    // ADR-0193 point 11: a Debug build turns Secure Boot off on a clone of a Windows machine with EDK2's own variable.
    @Suite struct DeveloperSecureBootTests {
        static func windows(origin: MachineOrigin? = nil) -> MachineConfiguration {
            MachineConfiguration(
                name: "gpu3d-dev", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
                network: nil, account: GuestAccount(user: "me"), origin: origin)
        }

        static let base = MachineOrigin(machine: VirtualMachineID(), name: "winbase")

        // As the firmware's Secure Boot Configuration form writes it: one byte, non-volatile, boot services only.
        @Test func writesSecureBootEnableAndKeepsTheKeys() throws {
            var store = try FirmwareVariableStore(image: FirmwareVariableStoreTests.blank())
            store.set(FirmwareVariableStoreTests.variable("PK", [1, 2, 3], attributes: 0x27))
            #expect(store.secureBootEnable == nil, "before the firmware's first start")
            store.setSecureBootEnable(false)
            let written = try FirmwareVariableStore(image: store.image())
            let variable = try #require(written[DeveloperSecureBoot.name, DeveloperSecureBoot.vendor])
            #expect(variable.attributes == 0x3 && variable.data == Data([0]))
            #expect(written.secureBootEnable == false)
            #expect(written.variables.map(\.name) == ["PK", "SecureBootEnable"], "the platform key stays")

            var again = written
            again.setSecureBootEnable(true)
            #expect(try FirmwareVariableStore(image: again.image()).secureBootEnable == true)
            #expect(again.variables.count == 2, "in its place")
        }

        @Test func onlyAWindowsClonesSecureBootIsTheSwitch() {
            let clone = Self.windows(origin: Self.base)
            #expect(DeveloperSecureBoot.isSwitch(.secureBoot(false), for: clone))
            #expect(!DeveloperSecureBoot.isSwitch(.rosetta(true), for: clone))
            #expect(!DeveloperSecureBoot.isSwitch(.secureBoot(false), for: Self.windows()), "not a clone")

            var template = clone
            template.templateSince = Date(timeIntervalSince1970: 1_791_400_000)
            #expect(!DeveloperSecureBoot.isSwitch(.secureBoot(false), for: template))

            var linux = clone
            linux.operatingSystem = .linux
            #expect(!DeveloperSecureBoot.isSwitch(.secureBoot(false), for: linux), "Linux keeps its own setting")
        }

        // A clone the switch took Secure Boot off runs a test-signed 3D driver its developer installs, so its runs keep
        // the guest's own driver; `--secure-boot` gives the next start the app's package again.
        @Test func aCloneWithSecureBootOffKeepsItsOwnGraphicsDriver() {
            let bundle = MachineBundle(library: URL(filePath: "/library"), id: VirtualMachineID())
            var clone = Self.windows(origin: Self.base)
            #expect(clone.spec(in: bundle).ownGraphicsDriver == nil)
            MachineSettingChange.secureBoot(false).apply(to: &clone)
            #expect(DeveloperSecureBoot.keepsOwnGraphicsDriver(clone))
            #expect(clone.spec(in: bundle).ownGraphicsDriver == true)
            MachineSettingChange.secureBoot(true).apply(to: &clone)
            #expect(!DeveloperSecureBoot.keepsOwnGraphicsDriver(clone))
            #expect(clone.spec(in: bundle).ownGraphicsDriver == nil)

            var linux = Self.windows(origin: Self.base)
            linux.operatingSystem = .linux
            linux.secureBoot = false
            #expect(!DeveloperSecureBoot.keepsOwnGraphicsDriver(linux), "a Linux machine's own Secure Boot setting")
            #expect(linux.spec(in: bundle).ownGraphicsDriver == nil)
        }
    }
#endif
