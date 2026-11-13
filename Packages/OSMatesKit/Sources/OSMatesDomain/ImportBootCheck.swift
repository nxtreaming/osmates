import Foundation

// Which system an imported boot disk starts, in the survey's order: Windows Boot Manager for Arm, a macOS disk, then an
// arm64 removable-media loader (ADR-0117 point 12, ADR-0147 point 1). The checks read only what EFIBootCheck,
// MacOSBootCheck and GUIDPartitionTable bound.
public enum ImportBootCheck {
    public static func detect(size: UInt64, read: @escaping EFIBootCheck.Read, file: String?) throws(ImportProblem)
        -> ImportedBoot
    {
        do throws(DiskImageProblem) {
            return .windows(try EFIBootCheck.windowsBoot(size: size, read: read))
        } catch {
            if case .windowsForMachine(0x8664) = error { throw .x86System(.windows) }
        }
        if let mac = MacOSBootCheck.check(size: size, read: read) {
            return .macOS(mac)
        }
        return .linux(try linux(size: size, read: read, file: file))
    }

    // One system's check, as a converted ASIF disk whose settings named its system takes it.
    public static func check(
        _ system: GuestOperatingSystem, size: UInt64, read: @escaping EFIBootCheck.Read, file: String?
    ) throws(ImportProblem) -> ImportedBoot {
        switch system {
        case .windows:
            do throws(DiskImageProblem) {
                return .windows(try EFIBootCheck.windowsBoot(size: size, read: read))
            } catch {
                if case .windowsForMachine(0x8664) = error { throw .x86System(.windows) }
                throw .nothingStarts(file: file)
            }
        case .macOS:
            guard let mac = MacOSBootCheck.check(size: size, read: read) else { throw .nothingStarts(file: file) }
            return .macOS(mac)
        case .linux:
            return .linux(try linux(size: size, read: read, file: file))
        case .freeBSD:
            throw .nothingStarts(file: file)
        }
    }

    // ADR-0090 point 8's check, its refusals in the import's words.
    private static func linux(size: UInt64, read: @escaping EFIBootCheck.Read, file: String?) throws(ImportProblem)
        -> LinuxBoot
    {
        do {
            return try EFIBootCheck.check(size: size, read: read)
        } catch DiskImageProblem.bootEntryOnly {
            throw .linuxBootEntryOnly
        } catch DiskImageProblem.x86Only {
            throw .x86System(.linux)
        } catch {
            throw .nothingStarts(file: file)
        }
    }
}
