import Foundation

// A machine's display drawn by the app's virgl GPU in place of its engine's 2D one: a Linux machine's once the person
// turns it on, a Windows machine's unless the person turns it off (ADR-0157, ADR-0193).
public enum AcceleratedGraphics {
    // Why a Linux run with the GPU saves no memory, for a suspend's and a snapshot's refusal.
    public static let memoryNotSaved =
        "3D acceleration is on, and the GPU's state is not saved; turn 3D acceleration off to save its memory"
    // A Windows run saves its memory once its agent stopped the GPU (ADR-0248); these follow "cannot be saved:" and
    // "because".
    public static let gpuInUse = "the guest's 3D driver still uses the GPU, whose state is not saved"
    public static let automaticWithoutGPUStop =
        "saving the memory of a machine with 3D acceleration stops its GPU, which an automatic snapshot leaves running"
    // After the refusal on a Mac older than macOS 27, for a desktop someone put on Apple Virtualization (ADR-0223).
    public static let desktopsOnTheEngine = "Desktops made on the OSMates engine have it."
}

extension ConfiguredMachine {
    // Its memory saves only with its GPU stopped, which programs on it notice (ADR-0248).
    public var savesMemoryWithGPUStopped: Bool {
        operatingSystem == .windows && hasAcceleratedGraphics
    }
}

extension GuestOperatingSystem {
    // What a machine without the setting in its configuration has.
    public var acceleratedGraphicsByDefault: Bool {
        self == .windows
    }
}

public enum AcceleratedGraphicsError: Error, Equatable, Sendable, CustomStringConvertible {
    case notOnThisMachine
    // Apple Virtualization's needs macOS 27 on the Mac (ADR-0221).
    case needsMacOS
    // A Windows guest's on a Mac whose GPU would skew its surfaces (ADR-0193, amendment of 2026-11-15).
    case windowsSurfaceRows(LinearTextureAlignment)

    public static func windowsSurfaces(_ alignments: [LinearTextureAlignment]) -> AcceleratedGraphicsError? {
        LinearTextureAlignment.notMatchingWindowsSurfaces(alignments).map(windowsSurfaceRows)
    }

    public var description: String {
        switch self {
        case .notOnThisMachine:
            "3D acceleration is for Linux and Windows machines with a display."
        case .needsMacOS:
            HostMacOS.unavailable(.linuxGraphicsOnVirtualization)
        case .windowsSurfaceRows(let alignment):
            "This Mac's GPU aligns the rows of a linear \(alignment.format) texture to \(alignment.bytes) bytes, and "
                + "the Windows 3D driver aligns its surfaces' rows to \(LinearTextureAlignment.windowsSurfaceRows), "
                + "so every Direct3D process that opened one would read it skewed."
        }
    }
}
