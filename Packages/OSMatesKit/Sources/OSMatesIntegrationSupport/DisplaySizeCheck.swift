import Foundation
import OSMatesDomain

// The release soak's check of each display's size by numbers: the machine's window, in points, times the pixels a point
// its display has, against the size the worker, osmatesd and the guest each say the display has. It compares no image
// (ADR-0245).
public enum DisplaySizeCheck {
    // The machines it runs, one at a time, each with its window on the Mac's screen.
    public enum Machine: String, Codable, Hashable, Sendable, CaseIterable, CustomStringConvertible {
        case windowsEngine = "windows-engine"
        case linuxEngine = "linux-engine"
        case linuxVirtualization = "linux-virtualization"

        public init?(engine: VirtualMachineEngineKind, system: GuestOperatingSystem?) {
            switch (engine, system) {
            case (.hypervisor, .windows): self = .windowsEngine
            case (.hypervisor, .linux): self = .linuxEngine
            case (.virtualization, .linux): self = .linuxVirtualization
            default: return nil
            }
        }

        public var engine: VirtualMachineEngineKind {
            self == .linuxVirtualization ? .virtualization : .hypervisor
        }

        public var system: GuestOperatingSystem {
            self == .windowsEngine ? .windows : .linux
        }

        // Linux lists its connector's modes, the first of which its EDID prefers; Windows' viogpudo reads no EDID
        // after a change (ADR-0044).
        public var sources: [Source] {
            self == .windowsEngine ? [.worker, .info, .configuration, .guest] : Source.allCases
        }

        public var description: String { rawValue }
    }

    public enum Step: String, Codable, Hashable, Sendable, CaseIterable, CustomStringConvertible {
        // `vm resize` to a size off the standard list.
        case resize
        // The display gone and back: the machine stopped and started again with its window, which opens at its frame.
        case displayChange = "display-change"

        public var description: String {
            switch self {
            case .resize: "after vm resize"
            case .displayChange: "after a display change"
            }
        }
    }

    public struct Size: Codable, Hashable, Sendable, CustomStringConvertible {
        public var width: Int
        public var height: Int

        public init(width: Int, height: Int) {
            self.width = width
            self.height = height
        }

        public init(_ display: DisplaySpec) {
            self.init(width: display.width, height: display.height)
        }

        public var description: String { "\(width) x \(height)" }
    }

    public enum Source: String, Codable, Hashable, Sendable, CaseIterable, CustomStringConvertible {
        // The display the worker's window says it shows.
        case worker
        // `vm info`'s display: what osmatesd shows now.
        case info
        // `vm info`'s configuration: the size the machine keeps.
        case configuration
        // The guest's mode: Windows' video controller, X11's screen.
        case guest
        // The first mode of the guest's connector, its EDID's preferred timing where the display has an EDID.
        case preferredMode = "preferred-mode"

        public var description: String {
            switch self {
            case .worker: "the worker's window shows"
            case .info: "vm info shows"
            case .configuration: "the machine keeps"
            case .guest: "the guest uses"
            case .preferredMode: "the guest's connector prefers"
            }
        }
    }

    public struct Window: Codable, Hashable, Sendable {
        public var width: Double
        public var height: Double
        public var screenScale: Int

        public init(width: Double, height: Double, screenScale: Int) {
            self.width = width
            self.height = height
            self.screenScale = screenScale
        }
    }

    // What one step read: the window's last line in the worker's log, and each source's size, absent when unread.
    public struct Reading: Hashable, Sendable {
        public var machine: Machine
        public var step: Step
        public var scale: Int
        public var asked: Size
        public var window: DisplayWindowReading?
        public var sizes: [Source: Size]

        public init(
            machine: Machine, step: Step, scale: Int, asked: Size, window: DisplayWindowReading?,
            sizes: [Source: Size] = [:]
        ) {
            self.machine = machine
            self.step = step
            self.scale = scale
            self.asked = asked
            self.window = window
            self.sizes = sizes
        }
    }

    // One source's size beside the window's times the scale, as the record keeps it.
    public struct Pair: Codable, Hashable, Sendable {
        public var machine: Machine
        public var step: Step
        public var scale: Int
        public var source: Source
        public var asked: Size
        public var window: Window?
        // The window's content times the scale, in whole pixels.
        public var expected: Size?
        public var actual: Size?
        public var matches: Bool

        public init(
            machine: Machine, step: Step, scale: Int, source: Source, asked: Size, window: Window?, expected: Size?,
            actual: Size?, matches: Bool
        ) {
            self.machine = machine
            self.step = step
            self.scale = scale
            self.source = source
            self.asked = asked
            self.window = window
            self.expected = expected
            self.actual = actual
            self.matches = matches
        }
    }

    public struct Judgement: Hashable, Sendable {
        public var pairs: [Pair] = []
        public var findings: [ReleaseSoakPlan.Finding] = []
    }

    // Each source must be the window's content times the scale, to under half a point, as window sizes are whole points
    // of the backing store; so must the size asked for. A size the window does not make is named a standard
    // resolution when it is one, which is what a guest or a host that rounds lands on.
    public static func judge(_ reading: Reading) -> Judgement {
        var judgement = Judgement()
        let at = "\(reading.machine) at scale \(reading.scale) \(reading.step)"
        func fail(_ detail: String) {
            judgement.findings.append(ReleaseSoakPlan.Finding(.displaySize, "\(at): \(detail)"))
        }
        let window = reading.window.map {
            Window(width: $0.width, height: $0.height, screenScale: $0.screenScale)
        }
        let expected = window.map {
            Size(
                width: Int(($0.width * Double(reading.scale)).rounded()),
                height: Int(($0.height * Double(reading.scale)).rounded()))
        }
        let made = window.map {
            "the window of \(points($0.width)) x \(points($0.height)) points makes \(expected?.description ?? "")"
        }
        if let shown = reading.window?.shown, shown.scale != reading.scale {
            fail("the window shows its display at scale \(shown.scale)")
        }
        if let window, let made {
            if !matches(reading.asked, window: window, scale: reading.scale) {
                fail("\(made) where \(reading.asked) was asked")
            }
        } else {
            fail("the worker logged no window for the display")
        }
        for source in reading.machine.sources {
            let actual = source == .worker ? reading.window.map { Size($0.shown) } : reading.sizes[source]
            let matched = actual.flatMap { actual in window.map { matches(actual, window: $0, scale: reading.scale) } }
            judgement.pairs.append(
                Pair(
                    machine: reading.machine, step: reading.step, scale: reading.scale, source: source,
                    asked: reading.asked, window: window, expected: expected, actual: actual,
                    matches: matched ?? false))
            guard let actual else {
                if source != .worker {
                    fail("\(source.rawValue) could not be read")
                }
                continue
            }
            guard let made, matched == false else { continue }
            let standard = isStandard(actual) ? ", a standard resolution," : ""
            fail("\(source) \(actual)\(standard) where \(made)")
        }
        return judgement
    }

    public static func matches(_ size: Size, window: Window, scale: Int) -> Bool {
        abs(Double(size.width) / Double(scale) - window.width) < 0.5
            && abs(Double(size.height) / Double(scale) - window.height) < 0.5
    }

    // The common sizes of monitors and laptops' screens, which a guest or a host that rounds a size lands on.
    public static let standardSizes: Set<Size> = [
        Size(width: 640, height: 480), Size(width: 800, height: 600), Size(width: 1024, height: 768),
        Size(width: 1152, height: 864), Size(width: 1280, height: 720), Size(width: 1280, height: 768),
        Size(width: 1280, height: 800), Size(width: 1280, height: 960), Size(width: 1280, height: 1024),
        Size(width: 1360, height: 768), Size(width: 1366, height: 768), Size(width: 1400, height: 1050),
        Size(width: 1440, height: 900), Size(width: 1536, height: 864), Size(width: 1600, height: 900),
        Size(width: 1600, height: 1200), Size(width: 1680, height: 1050), Size(width: 1920, height: 1080),
        Size(width: 1920, height: 1200), Size(width: 2048, height: 1152), Size(width: 2048, height: 1536),
        Size(width: 2560, height: 1080), Size(width: 2560, height: 1440), Size(width: 2560, height: 1600),
        Size(width: 2880, height: 1800), Size(width: 3024, height: 1964), Size(width: 3200, height: 1800),
        Size(width: 3440, height: 1440), Size(width: 3456, height: 2234), Size(width: 3840, height: 1600),
        Size(width: 3840, height: 2160), Size(width: 3840, height: 2400), Size(width: 4096, height: 2160),
    ]

    public static func isStandard(_ size: Size) -> Bool {
        standardSizes.contains(size)
    }

    // The share of the smallest screen, in points, a step's window takes at each scale: room for the title bar, the
    // toolbar, the menu bar and the Dock, under the 80% a new window opens fitted to (ADR-0044), and another window size
    // at each scale, so that each resize moves the window too.
    public static func screenShare(scale: Int) -> Double {
        scale == 1 ? 0.7 : 0.6
    }

    // The size a step asks for at `scale`: the share of the screen in points, times the scale, within the engine's rule
    // for the system and off the standard list, so that a guest or a host that rounds shows.
    public static func size(scale: Int, screen: (width: Double, height: Double), machine: Machine) -> Size {
        let share = screenShare(scale: scale) * Double(scale)
        let fitted = DisplaySpec.fitted(
            width: Int((screen.width * share).rounded()), height: Int((screen.height * share).rounded()),
            scale: scale, engine: machine.engine, system: machine.system)
        let limits = DisplaySpec.limits(engine: machine.engine, system: machine.system, scale: scale)
        var size = Size(fitted)
        while isStandard(size) {
            let narrower = Size(width: size.width - limits.step, height: size.height)
            guard limits.contains(width: narrower.width, height: narrower.height) else { break }
            size = narrower
        }
        return size
    }

    private static func points(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)
    }
}
