import Foundation

// Linux's virtio_gpu drives every scanout of the engine's virtio GPU. The signed viogpudo the app ships for Windows
// drives scanout 0 alone, and with more it reads no EDID for it (ADR-0188).
extension GuestOperatingSystem {
    public var displayDriverDrawsEveryScanout: Bool {
        self == .linux
    }

    // Whether the guest's display driver scans out a 16-bit floating-point picture, which HDR needs: viogpudo is a
    // display-only driver, to which Windows hands no HDR, and Linux's virtio_gpu offers 8-bit planes only (ADR-0206).
    public var displayDriverDrawsHighDynamicRange: Bool {
        false
    }
}

// A virtual machine's display, measured in guest pixels, and how many of them a point of its window shows.
public struct DisplaySpec: Codable, Hashable, Sendable {
    public var width: Int
    public var height: Int
    // Guest pixels per point of the window, and the scale Windows draws at: 1 for 100%, 2 for 200% (ADR-0044). A Mac
    // display at 2 is drawn by macOS in a HiDPI mode on a Retina screen (ADR-0048), and a Linux display at 2, on either
    // engine, by a desktop that picks its scale from the display's size (ADR-0157).
    public var scale: Int
    // A Mac display's density, which macOS picks its modes by; nil is 80 per point of the scale.
    public var pixelsPerInch: Int?

    public init(width: Int, height: Int, scale: Int = 1, pixelsPerInch: Int? = nil) {
        self.width = width
        self.height = height
        self.scale = scale
        self.pixelsPerInch = pixelsPerInch
    }

    public static let scales = 1...2
    // The displays a machine on the engine may have, each a scanout of its virtio GPU (ADR-0188).
    public static let counts = 1...4
    // Their indices, from 0.
    public static let indices = 0..<counts.upperBound
    public static let pixelsPerInchRange = 50...500

    // The density a Mac display is made with.
    public var macPixelsPerInch: Int {
        pixelsPerInch ?? 80 * scale
    }

    // The points an inch of a Linux display's size: a MacBook Pro's 254 pixels an inch at scale 2, so that Hyprland,
    // which takes 2 above 200 pixels an inch, and GNOME, a scale for each 135, pick the display's (ADR-0157).
    public static let linuxPointsPerInch = 127

    // A Linux display's size in millimetres, which its EDID gives.
    public var linuxPhysicalSize: (width: Int, height: Int) {
        let pixelsPerMillimetre = Double(Self.linuxPointsPerInch * scale) / 25.4
        return (
            Int((Double(width) / pixelsPerMillimetre).rounded()), Int((Double(height) / pixelsPerMillimetre).rounded())
        )
    }

    // The points an inch of a Windows display's size: 218 pixels an inch at scale 2, the density of Apple's 5K and 6K
    // displays, which Windows' default scale formula takes to 200% at a desktop's and a laptop's viewing distance, and
    // 109 at scale 1, which it takes to 100% (ADR-0206).
    public static let windowsPointsPerInch = 109

    // A Windows display's size in millimetres, which its EDID gives.
    public var windowsPhysicalSize: (width: Int, height: Int) {
        let pixelsPerMillimetre = Double(Self.windowsPointsPerInch * scale) / 25.4
        return (
            Int((Double(width) / pixelsPerMillimetre).rounded()), Int((Double(height) / pixelsPerMillimetre).rounded())
        )
    }

    // The same pixels at the same scale, whatever the density.
    public func sameSize(as other: DisplaySpec) -> Bool {
        width == other.width && height == other.height && scale == other.scale
    }

    // The sizes a display may have on an engine for a system.
    public struct Limits: Codable, Hashable, Sendable, CustomStringConvertible {
        public var widths: ClosedRange<Int>
        public var heights: ClosedRange<Int>
        // Widths are multiples of it.
        public var step: Int
        // Heights are multiples of it.
        public var heightStep = 1
        // The most pixels a display has, nil for no more than its sides allow.
        public var pixels: Int?

        public init(
            widths: ClosedRange<Int>, heights: ClosedRange<Int>, step: Int, heightStep: Int = 1, pixels: Int? = nil
        ) {
            self.widths = widths
            self.heights = heights
            self.step = step
            self.heightStep = heightStep
            self.pixels = pixels
        }

        public func contains(width: Int, height: Int) -> Bool {
            widths.contains(width) && heights.contains(height) && width % step == 0 && height % heightStep == 0
                && pixels.map { width * height <= $0 } ?? true
        }

        public var description: String {
            let widths =
                step == 1
                ? "\(self.widths.lowerBound) to \(self.widths.upperBound) pixels wide"
                : "\(self.widths.lowerBound) to \(self.widths.upperBound) pixels wide in steps of \(step)"
            let heights =
                heightStep == 1
                ? "\(self.heights.lowerBound) to \(self.heights.upperBound) high"
                : "\(self.heights.lowerBound) to \(self.heights.upperBound) high in steps of \(heightStep)"
            guard let pixels else { return "\(widths), and \(heights)" }
            return "\(widths), \(heights), and \(pixels) pixels at most"
        }
    }

    // viogpudo backs its framebuffers with as much memory as the GPU's BAR 0 has, 64 MiB, at each start, and refuses a
    // later mode that needs more: 4 bytes a pixel (ADR-0044, ADR-0206).
    public static let engineFramebufferPixels = 64 << 20 / 4
    // A Windows display on the engine larger than a detailed timing holds gives the half of it in the EDID's base
    // block, which holds 12 bits a side (ADR-0206).
    public static let windowsLargestSide = 8184

    // What the engine reads and reports of a scanout; the runner holds it to the system's own rule (ADR-0193).
    public static let engineLargest = Limits(
        widths: 640...windowsLargestSide, heights: 480...windowsLargestSide, step: 8, pixels: engineFramebufferPixels)

    // The engine's EDID gives each side 12 bits, and VESA CVT counts widths in cells of 8 pixels. Windows apps expect
    // at least 720 effective lines (Microsoft); the 1024 effective columns are OSMates' own floor.
    public static func limits(engine: VirtualMachineEngineKind, system: GuestOperatingSystem?, scale: Int = 1)
        -> Limits
    {
        var limits =
            switch (engine, system) {
            // Hyprland draws at scale 2 only on whole points (ADR-0157).
            case (.hypervisor, .linux): Limits(widths: 640...4088, heights: 480...4095, step: 8, heightStep: scale)
            // A Retina screen's whole size, a 5K display's 5120 x 2880 among them, within viogpudo's framebuffer.
            case (.hypervisor, .windows):
                Limits(
                    widths: 640...windowsLargestSide, heights: 480...windowsLargestSide, step: 8,
                    pixels: engineFramebufferPixels)
            case (.hypervisor, _): Limits(widths: 640...4088, heights: 480...4095, step: 8)
            // Virtualization.framework's virtio GPU gives no EDID, so Linux takes the CVT mode of the size, whose
            // width the kernel rounds down to a multiple of 8 (ADR-0136). The accelerated GPU's EDID holds 12 bits a
            // side, and Hyprland draws at scale 2 only on whole points (ADR-0157).
            case (.virtualization, .linux):
                Limits(widths: 320...4088, heights: 320...4095, step: 8, heightStep: scale)
            case (.virtualization, _): Limits(widths: 320...8192, heights: 320...8192, step: 1)
            }
        if system == .windows {
            limits.widths = max(limits.widths.lowerBound, 1024 * scale)...limits.widths.upperBound
            limits.heights = max(limits.heights.lowerBound, 720 * scale)...limits.heights.upperBound
        }
        return limits
    }

    public func validate(engine: VirtualMachineEngineKind, system: GuestOperatingSystem?) throws {
        guard Self.scales.contains(scale) else { throw DisplayError.unsupportedScale(scale) }
        guard scale == 1 || system != nil else { throw DisplayError.scaleUnavailable(scale) }
        if let pixelsPerInch {
            guard system == .macOS else { throw DisplayError.densityNeedsMacOS }
            guard Self.pixelsPerInchRange.contains(pixelsPerInch) else {
                throw DisplayError.unsupportedDensity(pixelsPerInch)
            }
        }
        let limits = Self.limits(engine: engine, system: system, scale: scale)
        guard limits.contains(width: width, height: height) else {
            throw DisplayError.unsupportedSize(width: width, height: height, limits: limits)
        }
    }

    // The size within the limits nearest to `width` by `height` with the same aspect ratio, as far as the limits
    // allow: what a window of that many pixels asks for.
    public static func fitted(
        width: Int, height: Int, scale: Int, engine: VirtualMachineEngineKind, system: GuestOperatingSystem?
    ) -> DisplaySpec {
        let limits = limits(engine: engine, system: system, scale: scale)
        var exact = (width: Double(max(width, 1)), height: Double(max(height, 1)))
        let grow = max(
            Double(limits.widths.lowerBound) / exact.width, Double(limits.heights.lowerBound) / exact.height, 1)
        exact = (exact.width * grow, exact.height * grow)
        let shrink = min(
            Double(limits.widths.upperBound) / exact.width, Double(limits.heights.upperBound) / exact.height,
            limits.pixels.map { (Double($0) / (exact.width * exact.height)).squareRoot() } ?? 1, 1)
        exact = (exact.width * shrink, exact.height * shrink)
        let width = Int(exact.width.rounded(.down)) / limits.step * limits.step
        let height = Int(exact.height.rounded(.down)) / limits.heightStep * limits.heightStep
        return DisplaySpec(
            width: min(max(width, limits.widths.lowerBound), limits.widths.upperBound),
            height: min(max(height, limits.heights.lowerBound), limits.heights.upperBound), scale: scale)
    }
}

// A point on one of a virtual machine's displays, in that display's guest pixels from its top-left corner. Displays
// count from 0; a point without one is display 0's, which is how it is encoded too (ADR-0226).
public struct DisplayPoint: Codable, Hashable, Sendable, CustomStringConvertible {
    public var x: Int
    public var y: Int
    public var display: Int

    public init(x: Int, y: Int, display: Int = 0) {
        self.x = x
        self.y = y
        self.display = display
    }

    public var description: String {
        display == 0 ? "(\(x), \(y))" : "(\(x), \(y)) on display \(display)"
    }

    public func on(_ display: Int) -> DisplayPoint {
        DisplayPoint(x: x, y: y, display: display)
    }

    private enum CodingKeys: String, CodingKey {
        case x, y, display
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        x = try container.decode(Int.self, forKey: .x)
        y = try container.decode(Int.self, forKey: .y)
        display = try container.decodeIfPresent(Int.self, forKey: .display) ?? 0
        guard DisplaySpec.indices.contains(display) else {
            throw DecodingError.dataCorruptedError(
                forKey: .display, in: container, debugDescription: "Displays count from 0 to 3.")
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(x, forKey: .x)
        try container.encode(y, forKey: .y)
        if display != 0 {
            try container.encode(display, forKey: .display)
        }
    }
}

// A display shows one size within one worker's run for as long as it is in one epoch (ADR-0108).
public struct DisplayEpoch: RawRepresentable, Codable, Hashable, Sendable {
    public var rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static func random() -> DisplayEpoch {
        var generator = SystemRandomNumberGenerator()
        return DisplayEpoch(rawValue: UInt32.random(in: .min ... .max, using: &generator))
    }

    public func next() -> DisplayEpoch {
        DisplayEpoch(rawValue: rawValue &+ 1)
    }
}

// A frame of a display: its epoch and its number in it, `<8 hexadecimal digits>-<number>` as text, such as
// 5e0c9b21-1287, which is how it is encoded too (ADR-0108).
public struct FrameID: Codable, Hashable, Sendable, LosslessStringConvertible {
    public var epoch: DisplayEpoch
    public var number: UInt64

    public init(epoch: DisplayEpoch, number: UInt64) {
        self.epoch = epoch
        self.number = number
    }

    public init?(_ text: String) {
        let parts = text.utf8.split(separator: UInt8(ascii: "-"), omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count == 8, parts[0].allSatisfy(Self.isHexDigit),
            (1...20).contains(parts[1].count), parts[1].allSatisfy(Self.isDigit),
            let epoch = UInt32(String(decoding: parts[0], as: UTF8.self), radix: 16),
            let number = UInt64(String(decoding: parts[1], as: UTF8.self))
        else { return nil }
        self.init(epoch: DisplayEpoch(rawValue: epoch), number: number)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        guard let frame = FrameID(try container.decode(String.self)) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not a frame id.")
        }
        self = frame
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(description)
    }

    public var description: String {
        let hex = String(epoch.rawValue, radix: 16)
        return String(repeating: "0", count: 8 - hex.count) + hex + "-" + String(number)
    }

    public func changed(since earlier: FrameID) -> Bool {
        epoch != earlier.epoch || number > earlier.number
    }

    private static func isHexDigit(_ byte: UInt8) -> Bool {
        isDigit(byte) || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte | 0x20)
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }
}

// An image of a virtual machine's display, with one image pixel per guest pixel.
public struct Screenshot: Codable, Hashable, Sendable {
    // The image in PNG format.
    public var png: Data
    public var width: Int
    public var height: Int
    // The display's frame when the image was taken; nil for a thumbnail (ADR-0047).
    public var frame: FrameID?
    // Which display, counted from 0; nil is display 0 (ADR-0188).
    public var display: Int?

    public init(png: Data, width: Int, height: Int, frame: FrameID? = nil, display: Int? = nil) {
        self.png = png
        self.width = width
        self.height = height
        self.frame = frame
        self.display = display == 0 ? nil : display
    }
}

// Frames count every change of what the display shows, the pointer and an epoch's start included (ADR-0108).
public struct DisplayState: Codable, Hashable, Sendable {
    public var frame: FrameID
    public var width: Int
    public var height: Int
    // Where input last put the pointer, or where the guest last drew it.
    public var pointer: DisplayPoint?
    // Why the display's frames cannot be seen now, as while macOS draws no window; nil while they can (ADR-0071).
    public var undrawn: String?
    // Between two sizes, while no frame is good for pointer input (ADR-0108).
    public var isResizing: Bool
    // Which framebuffer shows on the engine; nil on Virtualization.framework (ADR-0114).
    public var source: DisplaySource?

    public init(
        frame: FrameID, width: Int, height: Int, pointer: DisplayPoint? = nil, undrawn: String? = nil,
        isResizing: Bool = false, source: DisplaySource? = nil
    ) {
        self.frame = frame
        self.width = width
        self.height = height
        self.pointer = pointer
        self.undrawn = undrawn
        self.isResizing = isResizing
        self.source = source
    }
}

// The engine's two framebuffers: the firmware's ramfb, which Windows' basic display draws on, and the virtio GPU's
// scanout (ADR-0030, ADR-0114).
public enum DisplaySource: String, Codable, Hashable, Sendable, CaseIterable {
    case firmware
    case gpu
}

extension DisplayState {
    // Points from the frame land as read while the display is in its epoch and not between two sizes (ADR-0108).
    public func check(pointerFrom frame: FrameID) throws {
        guard frame.epoch != self.frame.epoch || isResizing else { return }
        throw InputError.frameOutdated(frame, width: width, height: height, isResizing: isResizing)
    }
}

public enum DisplayCondition: Codable, Hashable, Sendable {
    // A frame after this one, or one of another epoch.
    case changed(since: FrameID)
    // No new frame for this long.
    case stable(quiet: Duration)
}

// Whether a frame's pixels differ from the frame before, and the newest pixels. The first frame is the baseline.
// Every byte is compared, with memcmp and memcpy at memory speed, so that no change is missed.
public struct FrameChange: Sendable {
    public private(set) var pixels: Data?

    public init() {}

    public mutating func update(_ frame: UnsafeRawBufferPointer) -> Bool {
        guard let base = frame.baseAddress else { return false }
        guard pixels?.count == frame.count else {
            let isBaseline = pixels == nil
            pixels = Data(bytes: base, count: frame.count)
            return !isBaseline
        }
        let same = pixels?.withUnsafeBytes { memcmp($0.baseAddress, base, frame.count) == 0 } ?? false
        if !same {
            pixels?.withUnsafeMutableBytes { $0.copyMemory(from: frame) }
        }
        return !same
    }
}

public struct DisplayWait: Codable, Hashable, Sendable {
    public var state: DisplayState
    // False when the time ran out first.
    public var isSatisfied: Bool

    public init(state: DisplayState, isSatisfied: Bool) {
        self.state = state
        self.isSatisfied = isSatisfied
    }
}

public enum DisplayError: Error, Codable, Hashable, Sendable {
    case unsupportedSize(width: Int, height: Int, limits: DisplaySpec.Limits)
    case unsupportedScale(Int)
    case scaleUnavailable(Int)
    case densityNeedsMacOS
    case unsupportedDensity(Int)
    case unsupportedCount(Int)
    // The machine shows one display, for this reason (ADR-0226).
    case countUnavailable(OneDisplayReason)
    case highDynamicRangeUnavailable
    // Displays are counted from 0.
    case noSuchDisplay(index: Int, count: Int)
    // A port of a machine with ports that has no monitor now (ADR-0226).
    case notConnected(index: Int, connected: Set<Int>)
}

extension DisplayError: CustomStringConvertible {
    public var description: String {
        switch self {
        case .unsupportedSize(let width, let height, let limits):
            "A \(width) x \(height) display is not supported here: it must be \(limits)."
        case .unsupportedScale(let scale):
            "A scale of \(scale) is not supported; use 1 or 2."
        case .scaleUnavailable(let scale):
            "A scale of \(scale) is for Windows, macOS, and Linux machines; other machines use 1."
        case .densityNeedsMacOS:
            "Only a macOS machine's display has a density."
        case .unsupportedDensity(let density):
            "A density of \(density) pixels per inch is not supported; use \(DisplaySpec.pixelsPerInchRange.lowerBound) to "
                + "\(DisplaySpec.pixelsPerInchRange.upperBound)."
        case .unsupportedCount(let count):
            "\(count) displays are not supported; use \(DisplaySpec.counts.lowerBound) to "
                + "\(DisplaySpec.counts.upperBound)."
        case .countUnavailable(let reason):
            reason.description
        case .highDynamicRangeUnavailable:
            "Only a machine on the OSMates engine with a display, or a Linux machine with 3D acceleration, has HDR."
        case .noSuchDisplay(let index, let count):
            count == 1
                ? "The machine has one display, display 0; there is no display \(index)."
                : "The machine has \(count) displays, 0 to \(count - 1); there is no display \(index)."
        case .notConnected(let index, let connected):
            "Display \(index) isn't connected now; the machine shows \(Self.listed(connected))."
        }
    }

    private static func listed(_ displays: Set<Int>) -> String {
        let names = displays.sorted().map(String.init)
        guard let last = names.last else { return "no display" }
        return names.count == 1 ? "display \(last)" : "displays \(names.dropLast().joined(separator: ", ")) and \(last)"
    }
}

// What Windows shows after the guest agent's display/set: its mode, the DPI of the user's session, and the scale the
// user's settings ask for, which applies when the user signs in (ADR-0044).
public struct GuestDisplayState: Codable, Hashable, Sendable, CustomStringConvertible {
    public var width: Int
    public var height: Int
    // The system DPI the user's session draws at: 96 is 100%.
    public var dpi: Int
    public var scale: Int

    public static let dpis = 96...480

    public init(width: Int, height: Int, dpi: Int, scale: Int) {
        self.width = width
        self.height = height
        self.dpi = dpi
        self.scale = scale
    }

    public var isScaleInEffect: Bool {
        dpi == 96 * scale
    }

    public var percent: Int {
        dpi * 100 / 96
    }

    // The guest is untrusted: an answer is the display it was asked for, at a DPI Windows can have.
    public func answers(_ display: DisplaySpec) -> Bool {
        width == display.width && height == display.height && scale == display.scale && Self.dpis.contains(dpi)
    }

    // A Linux desktop answers with the mode it shows, which may be another, and the scale it draws at (ADR-0136,
    // ADR-0157).
    public var isLinuxMode: Bool {
        Self.linuxSides.contains(width) && Self.linuxSides.contains(height) && DisplaySpec.scales.contains(scale)
            && dpi == 96 * scale
    }

    static let linuxSides = 320...8192

    public var description: String {
        guard !isScaleInEffect else { return "Windows draws at \(percent)%." }
        return "Windows draws at \(percent)%; \(scale * 100)% applies when the user signs in next."
    }
}

// What came of a request for a machine's display size and scale.
public struct DisplayResizeResult: Codable, Hashable, Sendable, CustomStringConvertible {
    public enum Outcome: Codable, Hashable, Sendable {
        // The display shows the size, drawn by the guest.
        case shown
        case pending(reason: DisplayResizePending)
        case failed(reason: String)
    }

    public var display: DisplaySpec
    public var outcome: Outcome
    // What Windows reported when its mode and scale were set.
    public var guest: GuestDisplayState?

    public init(display: DisplaySpec, outcome: Outcome, guest: GuestDisplayState? = nil) {
        self.display = display
        self.outcome = outcome
        self.guest = guest
    }

    // What Windows reported is of an earlier change until this one shows.
    public var verification: Verification {
        let size = "\(display.width) x \(display.height)"
        switch outcome {
        case .shown:
            return Verification(.verified, "The display shows \(size).\(guest.map { " \($0)" } ?? "")")
        case .pending(let reason):
            return Verification(.unverified, "The display is to show \(size): \(reason)")
        case .failed(let reason):
            return Verification(.failed, "The display could not change to \(size): \(reason)")
        }
    }

    public var description: String {
        verification.description
    }
}

// Windows takes a new scale on a user's desktop, with the mode, and draws at it from the next sign-in on (ADR-0044).
public enum DisplayResizePending: Codable, Hashable, Sendable, CustomStringConvertible {
    // No display driver took the size, with what the device saw; the driver takes it when it starts next.
    case noDriver(reason: String)
    case noAgent
    // Nobody's desktop is on the screen: the login screen, or a secure desktop such as the elevation prompt.
    case noDesktop
    case machineStopped

    public var description: String {
        switch self {
        case .noDriver(let reason):
            "no display driver took the size (\(reason)); the guest gets it when its driver starts next."
        case .noAgent:
            "the guest agent is not connected; Windows changes its mode once the agent answers, and draws at a new "
                + "scale from the sign-in after that."
        case .noDesktop:
            "no user's desktop is on the screen (the login screen, or a secure desktop such as the elevation "
                + "prompt); Windows changes its mode once one is back, and draws at a new scale from the sign-in "
                + "after that."
        case .machineStopped:
            "the machine is stopped, and starts with this display; Windows takes a new scale at the first sign-in "
                + "and draws at it from the second."
        }
    }
}

// A line of text on the screen, as text recognition found it, with its box in the image's pixels from the top-left
// corner.
public struct ScreenText: Codable, Hashable, Sendable {
    public var text: String
    // From 0 to 1.
    public var confidence: Double
    public var x: Int
    public var y: Int
    public var width: Int
    public var height: Int

    public init(text: String, confidence: Double, x: Int, y: Int, width: Int, height: Int) {
        self.text = text
        self.confidence = confidence
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

// A display a new machine can be given; nil is none, which a Linux machine from a cloud image starts with.
public struct DisplayPreset: Hashable, Sendable {
    public var display: DisplaySpec?

    public init(_ display: DisplaySpec?) {
        self.display = display
    }

    // The presets of a template that its system's rule takes, the template's own display first (ADR-0044). A desktop
    // needs its display (ADR-0136), a machine from another app keeps one, as it had there (ADR-0147), and Linux from
    // an ISO is installed in its window (ADR-0204).
    public static func presets(for template: MachineTemplate) -> [DisplayPreset] {
        var sizes: [DisplaySpec?] =
            switch template.system {
            case .linux where template.isDesktop || [.otherApp, .installerDisc].contains(template.source):
                [DisplaySpec(width: 1280, height: 800), DisplaySpec(width: 1920, height: 1200)]
            case .linux: [nil, DisplaySpec(width: 1280, height: 800), DisplaySpec(width: 1920, height: 1200)]
            // Its console is the way in besides ssh, so it has a display unless the person leaves it out (ADR-0207).
            case .freeBSD: [DisplaySpec(width: 1280, height: 800), DisplaySpec(width: 1920, height: 1200), nil]
            case .macOS: [DisplaySpec(width: 2880, height: 1800, scale: 2), DisplaySpec(width: 1920, height: 1200)]
            case .windows: [DisplaySpec(width: 2880, height: 1800, scale: 2), DisplaySpec(width: 1920, height: 1200)]
            }
        if let own = template.display, !sizes.contains(own) {
            sizes.insert(own, at: 0)
        }
        return sizes.filter { size in
            size.map { (try? $0.validate(engine: template.engine, system: template.system)) != nil } ?? true
        }
        .map(DisplayPreset.init)
    }

    // A Linux desktop draws at its template's scale at most, since one that keeps its own scale would turn small
    // (ADR-0157). Nil when the rule takes no such size.
    public static func screen(
        width: Int, height: Int, backingScale: Int, for template: MachineTemplate
    ) -> DisplayPreset? {
        var scale = min(max(backingScale, 1), DisplaySpec.scales.upperBound)
        if template.system == .linux {
            scale = min(scale, template.display?.scale ?? 1)
        }
        let display = DisplaySpec.fitted(
            width: width * scale, height: height * scale, scale: scale, engine: template.engine,
            system: template.system)
        guard (try? display.validate(engine: template.engine, system: template.system)) != nil else { return nil }
        return DisplayPreset(display)
    }
}

// A small picture of a machine's screen for the library, at most `maximumPixelSize` on its long side.
public struct MachineThumbnail: Codable, Hashable, Sendable {
    public static let maximumPixelSize = 960

    public var png: Data
    public var takenAt: Date

    public init(png: Data, takenAt: Date) {
        self.png = png
        self.takenAt = takenAt
    }

    // The size a picture of `width` by `height` pixels is scaled to: its aspect ratio stays, and a picture already
    // small enough keeps its size.
    public static func fitted(width: Int, height: Int, maxPixelSize: Int = maximumPixelSize) -> (
        width: Int, height: Int
    ) {
        let longSide = max(width, height)
        guard maxPixelSize > 0, longSide > maxPixelSize else { return (width, height) }
        let scale = Double(maxPixelSize) / Double(longSide)
        return (max(1, Int((Double(width) * scale).rounded())), max(1, Int((Double(height) * scale).rounded())))
    }
}

extension DisplayPreset {
    // Common 16:10 and 16:9 sizes the engine's rule takes for the system at `scale`, which fit a screen of `width` by
    // `height` points, for a machine's settings (ADR-0079).
    public static func sizes(
        engine: VirtualMachineEngineKind, system: GuestOperatingSystem, scale: Int, fittingPoints width: Int,
        height: Int
    ) -> [DisplaySpec] {
        let points = [
            (1280, 800), (1440, 900), (1680, 1050), (1920, 1200), (2560, 1600),
            (1280, 720), (1600, 900), (1920, 1080), (2560, 1440),
        ]
        return points.filter { $0.0 <= width && $0.1 <= height }
            .map { DisplaySpec(width: $0.0 * scale, height: $0.1 * scale, scale: scale) }
            .filter { (try? $0.validate(engine: engine, system: system)) != nil }
    }
}

extension DisplayResizePending: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case noDriver, noAgent, noDesktop, machineStopped
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .noDriver: .noDriver
        case .noAgent: .noAgent
        case .noDesktop: .noDesktop
        case .machineStopped: .machineStopped
        }
    }
}

extension DisplayResizePending {
    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .noDriver: self = .noDriver(reason: try coded.value("reason"))
        case .noAgent: self = .noAgent
        case .noDesktop: self = .noDesktop
        case .machineStopped: self = .machineStopped
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .noAgent, .noDesktop, .machineStopped: try CaseEncoder.name(encodedCase, to: encoder)
        case .noDriver(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        }
    }
}

extension DisplayResizeResult.Outcome: EncodedCases {
    public enum EncodedCase: String, CaseIterable, Hashable, Sendable {
        case shown, pending, failed
    }

    public var encodedCase: EncodedCase {
        switch self {
        case .shown: .shown
        case .pending: .pending
        case .failed: .failed
        }
    }
}

extension DisplayResizeResult.Outcome {
    public init(from decoder: any Decoder) throws {
        let coded = try CaseDecoder<EncodedCase>(decoder)
        switch coded.name {
        case .shown: self = .shown
        case .pending: self = .pending(reason: try coded.value("reason"))
        case .failed: self = .failed(reason: try coded.value("reason"))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        switch self {
        case .shown: try CaseEncoder.name(encodedCase, to: encoder)
        case .pending(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        case .failed(let reason):
            var values = CaseEncoder.values(encodedCase, to: encoder)
            try values.encode(reason, "reason")
        }
    }
}
