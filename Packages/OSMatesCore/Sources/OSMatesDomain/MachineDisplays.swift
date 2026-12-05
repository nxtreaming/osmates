import Foundation

// A running machine's displays as `vm info` lists them: each port's connection and size, its place on the guest's
// desktop, and where the guest's cursor points on it (ADR-0226).
public struct MachineDisplays: Codable, Hashable, Sendable {
    public struct Entry: Codable, Hashable, Sendable {
        public var display: Int
        public var connected: Bool
        // What the guest set it up at; nil before it did.
        public var width: Int?
        public var height: Int?
        public var scale: Int
        // Its place in the layout, in the layout's units.
        public var place: Place?
        // Where the guest's cursor points on it, in its pixels, while the guest shows it there.
        public var guestCursor: DisplayPoint?
        // Whether the person's and agents' pointer reaches it now.
        public var takesPointer: Bool

        public init(
            display: Int, connected: Bool, width: Int? = nil, height: Int? = nil, scale: Int = 1, place: Place? = nil,
            guestCursor: DisplayPoint? = nil, takesPointer: Bool = false
        ) {
            self.display = display
            self.connected = connected
            self.width = width
            self.height = height
            self.scale = scale
            self.place = place
            self.guestCursor = guestCursor
            self.takesPointer = takesPointer
        }
    }

    public struct Place: Codable, Hashable, Sendable {
        public var x: Int
        public var y: Int
        public var width: Int
        public var height: Int
        public var scale: Double
        public var primary: Bool
        public var connector: String

        public init(_ display: DesktopLayout.Display) {
            x = display.x
            y = display.y
            width = display.width
            height = display.height
            scale = display.scale
            primary = display.primary
            connector = display.connector
        }
    }

    public var displays: [Entry]
    public var source: DesktopLayoutSource
    // The layout's units and desktop, while there is one.
    public var units: DesktopLayout.Units?
    public var desktop: String?

    public init(
        displays: [Entry], source: DesktopLayoutSource, units: DesktopLayout.Units? = nil, desktop: String? = nil
    ) {
        self.displays = displays
        self.source = source
        self.units = units
        self.desktop = desktop
    }

    public var connected: [Int] {
        displays.filter(\.connected).map(\.display)
    }
}

// Whether a machine may have more than one display, and why not (ADR-0226).
public enum DisplayCountAvailability: Hashable, Sendable {
    case offered
    case oneDisplay(OneDisplayReason)

    public var isOffered: Bool {
        self == .offered
    }

    public var reason: OneDisplayReason? {
        if case .oneDisplay(let reason) = self { reason } else { nil }
    }
}

public enum OneDisplayReason: String, Codable, Hashable, Sendable, CaseIterable, CustomStringConvertible {
    case macOS
    case linuxWithout3D
    case linux3DNeedsMacOS
    case windows
    case freeBSD
    case otherSystem
    case noDisplay

    public var description: String {
        switch self {
        case .macOS: "Apple Virtualization gives a macOS machine one display."
        case .linuxWithout3D:
            "Apple Virtualization shows one display for Linux without 3D acceleration. With 3D acceleration on, it "
                + "shows up to 4."
        case .linux3DNeedsMacOS:
            "Apple Virtualization shows one display for Linux without 3D acceleration, which needs "
                + "\(HostMacOS.needs(.linuxGraphicsOnVirtualization)). The OSMates engine shows up to 4."
        case .windows: "Windows' display driver draws one display."
        case .freeBSD: "FreeBSD's display driver draws one display."
        case .otherSystem: "The guest's display driver draws one display."
        case .noDisplay: "The machine has no display."
        }
    }
}

extension DisplayCountAvailability {
    // Linux on the engine has a display for each port, and so does Linux with 3D acceleration on Apple Virtualization,
    // whose GPU is OSMates' own and needs macOS 27; the framework's own GPU has one scanout, and a macOS machine one
    // display. Windows' and FreeBSD's display drivers draw one.
    public static func of(
        engine: VirtualMachineEngineKind, system: GuestOperatingSystem?, hasDisplay: Bool, accelerated: Bool,
        macOS: HostMacOS
    ) -> DisplayCountAvailability {
        guard hasDisplay else { return .oneDisplay(.noDisplay) }
        switch (engine, system) {
        case (_, .macOS): return .oneDisplay(.macOS)
        case (_, .windows): return .oneDisplay(.windows)
        case (_, .freeBSD): return .oneDisplay(.freeBSD)
        case (.hypervisor, .linux): return .offered
        case (.hypervisor, nil): return .oneDisplay(.otherSystem)
        case (.virtualization, .linux), (.virtualization, nil):
            guard macOS.has(.linuxGraphicsOnVirtualization) else { return .oneDisplay(.linux3DNeedsMacOS) }
            return accelerated ? .offered : .oneDisplay(.linuxWithout3D)
        }
    }
}
