#if DEBUG
    import Foundation

    // A Debug build's switch, which a Release build compiles out: Secure Boot off on a clone of a Windows machine, so
    // that a test-signed driver loads in it, and the boot's 3D driver step leaves the driver its developer installs.
    // `vm set --no-secure-boot` turns it off and `--secure-boot` on again; the app never offers it (ADR-0193 point 11).
    public enum DeveloperSecureBoot {
        // EDK2's SecureBootEnable of gEfiSecureBootEnableDisableGuid, as its Secure Boot Configuration form writes it:
        // with a platform key enrolled, 0 turns Secure Boot off from the next start and keeps every key.
        public static let name = "SecureBootEnable"
        public static let vendor = UUID(
            uuid: (0xF0, 0xA3, 0x0B, 0xC7, 0xAF, 0x08, 0x45, 0x56, 0x99, 0xC4, 0x00, 0x10, 0x09, 0xC9, 0x3A, 0x44))
        static let attributes =
            FirmwareVariableStore.Attributes.nonVolatile | FirmwareVariableStore.Attributes.bootService

        // The setting's change of a clone of a Windows machine, or of its snapshot, that is not a template; any other
        // Windows machine refuses it as a Release build does.
        public static func isSwitch(_ change: MachineSettingChange, for machine: some ConfiguredMachine) -> Bool {
            guard case .secureBoot = change else { return false }
            return machine.operatingSystem == .windows && machine.engine == .hypervisor && machine.origin != nil
                && !machine.isTemplate
        }

        // Only the switch records a Windows machine's Secure Boot as off: its GPU keeps whatever 3D driver it has, and
        // TdrDebugMode stays as that driver wrote it.
        public static func keepsOwnGraphicsDriver(_ machine: MachineConfiguration) -> Bool {
            machine.operatingSystem == .windows && machine.secureBoot == false
        }
    }

    extension FirmwareVariableStore {
        // One byte, 1 on and 0 off; nil before the firmware's first start wrote it.
        public var secureBootEnable: Bool? {
            self[DeveloperSecureBoot.name, DeveloperSecureBoot.vendor]?.data.first.map { $0 != 0 }
        }

        public mutating func setSecureBootEnable(_ on: Bool) {
            set(
                Variable(
                    name: DeveloperSecureBoot.name, vendor: DeveloperSecureBoot.vendor,
                    attributes: DeveloperSecureBoot.attributes, data: Data([on ? 1 : 0])))
        }
    }
#endif
