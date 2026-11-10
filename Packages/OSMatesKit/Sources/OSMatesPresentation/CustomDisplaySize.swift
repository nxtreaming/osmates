import Foundation
import OSMatesDomain

// Display > Size > Custom…: a width and a height in the machine's pixels at its scale, within what its engine and system
// take (ADR-0044), as `osmates vm resize` takes them.
public struct CustomDisplaySize: Hashable, Sendable {
    public enum Problem: Hashable, Sendable {
        // A field that is not a whole number.
        case notANumber
        case outsideLimits(DisplaySpec.Limits)
    }

    public var width: String
    public var height: String
    public let scale: Int
    public let limits: DisplaySpec.Limits
    private let current: DisplaySpec

    public init(_ current: DisplaySpec, engine: VirtualMachineEngineKind, system: GuestOperatingSystem?) {
        self.current = current
        width = String(current.width)
        height = String(current.height)
        scale = current.scale
        limits = DisplaySpec.limits(engine: engine, system: system, scale: current.scale)
    }

    // The size the fields give, with the display's scale and density; nil while a field is not a whole number.
    public var display: DisplaySpec? {
        guard let width = Self.number(width), let height = Self.number(height) else { return nil }
        var display = current
        display.width = width
        display.height = height
        return display
    }

    // Nothing to say while the fields hold a size the machine takes.
    public var problem: Problem? {
        guard let display else { return .notANumber }
        return limits.contains(width: display.width, height: display.height) ? nil : .outsideLimits(limits)
    }

    // Change sends only a size the machine takes and does not have.
    public var canChange: Bool {
        guard problem == nil, let display else { return false }
        return !display.sameSize(as: current)
    }

    // Digits alone, as a person types pixels.
    private static func number(_ text: String) -> Int? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) }) else { return nil }
        return Int(trimmed)
    }
}
