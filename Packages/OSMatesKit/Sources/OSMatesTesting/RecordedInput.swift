import Foundation

// A line of the Windows suite's keyboard-wake recorder (ADR-0074 point 10).
public enum RecordedInput: Hashable, Sendable, CustomStringConvertible {
    case hook(String)
    case key(String)
    case move(x: Double, y: Double, width: Double, height: Double)

    public init?(_ line: String) {
        if line.hasPrefix("hook ") {
            self = .hook(line)
        } else if let key = line.wholeMatch(of: /key (\w+)/)?.output {
            self = .key(String(key.1))
        } else if let move = line.wholeMatch(of: /move (-?\d+) (-?\d+) of (\d+) (\d+)/)?.output {
            guard let x = Double(move.1), let y = Double(move.2), let width = Double(move.3),
                let height = Double(move.4)
            else { return nil }
            self = .move(x: x, y: y, width: width, height: height)
        } else {
            return nil
        }
    }

    public var hookLine: String? {
        if case .hook(let line) = self { line } else { nil }
    }

    public var isHookMove: Bool {
        hookLine?.hasPrefix("hook move ") == true
    }

    // Where a low-level hook saw the pointer go, on the display.
    public var hookMove: (x: Int, y: Int)? {
        guard let line = hookLine, let move = line.wholeMatch(of: /hook move (-?\d+) (-?\d+) [0-9A-F]+/)?.output,
            let x = Int(move.1), let y = Int(move.2)
        else { return nil }
        return (x, y)
    }

    public var isWindowMove: Bool {
        if case .move = self { true } else { false }
    }

    // WM_MOUSEWHEEL (020A) or WM_MOUSEHWHEEL (020E), the high word of mouseData signed, and the hook's flags, whose
    // bits 0 and 1 say the event was injected (ADR-0113).
    public struct Wheel: Hashable, Sendable, CustomStringConvertible {
        public var message: String
        public var isInjected: Bool

        public init(message: String, isInjected: Bool) {
            self.message = message
            self.isInjected = isInjected
        }

        public var description: String {
            message + (isInjected ? " injected" : "")
        }
    }

    // A Raw Input line: the device's name, usFlags, whose bit 0 is MOUSE_MOVE_ABSOLUTE, the motion, usButtonFlags, and
    // where GetCursorPos put the pointer on a screen of `width` by `height` (ADR-0113).
    public struct RawMouse: Sendable {
        public var device: String
        public var isRelative: Bool
        public var deltaX: Int
        public var deltaY: Int
        public var buttonFlags: Int
        public var cursor: (x: Int, y: Int, width: Int, height: Int)

        public init?(_ line: String) {
            guard
                let raw = line.wholeMatch(
                    of: /raw (\S+) ([0-9A-F]+) (-?\d+) (-?\d+) ([0-9A-F]+) cursor (-?\d+) (-?\d+) of (\d+) (\d+)/)?
                    .output,
                let flags = Int(raw.2, radix: 16), let deltaX = Int(raw.3), let deltaY = Int(raw.4),
                let buttons = Int(raw.5, radix: 16), let x = Int(raw.6), let y = Int(raw.7), let width = Int(raw.8),
                let height = Int(raw.9)
            else { return nil }
            device = String(raw.1)
            isRelative = flags & 1 == 0
            (self.deltaX, self.deltaY, buttonFlags) = (deltaX, deltaY, buttons)
            cursor = (x, y, width, height)
        }

        // The relative mouse's or the tablet's, by their USB IDs in the device's name.
        public func isFrom(product: String) -> Bool {
            device.uppercased().contains("VID_1209&PID_\(product)")
        }
    }

    public var wheel: Wheel? {
        guard let line = hookLine, let wheel = line.wholeMatch(of: /hook wheel (020[AE]) (-?\d+) ([0-9A-F]+)/)?.output,
            let flags = Int(wheel.3, radix: 16)
        else { return nil }
        return Wheel(message: "\(wheel.1) \(wheel.2)", isInjected: flags & 0x3 != 0)
    }

    public var description: String {
        switch self {
        case .hook(let line): line
        case .key(let name): "key \(name)"
        case .move(let x, let y, let width, let height):
            "move \(Int(x)) \(Int(y)) of \(Int(width)) \(Int(height))"
        }
    }

    // PowerShell's DPI virtualization scales the window's screen from the display: 2 pixels for both roundings.
    static func windowPoint(
        of point: (x: Int, y: Int), on display: (width: Double, height: Double), width: Double, height: Double
    ) -> (x: Double, y: Double) {
        ((Double(point.x) + 0.5) / display.width * width, (Double(point.y) + 0.5) / display.height * height)
    }

    func isWindowMove(to point: (x: Int, y: Int), on display: (width: Double, height: Double)) -> Bool {
        guard case .move(let x, let y, let width, let height) = self else { return false }
        let target = Self.windowPoint(of: point, on: display, width: width, height: height)
        return abs(x - target.x) <= 2 && abs(y - target.y) <= 2
    }

    // Windows makes WM_MOUSEMOVE when the window retrieves its messages, so its move may come before, between or after
    // the keys. `pointer` is where the pointer was before the input.
    public static func faults(
        in lines: [RecordedInput], keys: [String], point: (x: Int, y: Int), pointer: (x: Int, y: Int),
        display: (width: Double, height: Double)
    ) -> [String] {
        var faults: [String] = []
        let windowKeys = lines.compactMap { if case .key(let name) = $0 { name } else { nil } }
        if windowKeys != keys {
            faults.append("the window got the keys \(windowKeys), not \(keys)")
        }
        // A report taken twice lands where the pointer already is, for which Windows makes no second WM_MOUSEMOVE.
        let hookMoves = lines.filter(\.isHookMove).count
        if hookMoves != 1 {
            faults.append("the hooks saw \(hookMoves) moves, not one")
        }
        var moves = lines.filter(\.isWindowMove)
        let hooked = lines.compactMap(\.hookMove)
        // Waking the display has Windows send the window one move where the pointer stands, which no hook sees.
        let wake = moves.firstIndex { move in
            move.isWindowMove(to: pointer, on: display) && !move.isWindowMove(to: point, on: display)
                && !hooked.contains { move.isWindowMove(to: $0, on: display) }
        }
        if let wake {
            moves.remove(at: wake)
        }
        if moves.count != 1 {
            faults.append("the window got \(moves.count) moves, not one")
        }
        if let last = moves.last, case .move(let x, let y, let width, let height) = last,
            !last.isWindowMove(to: point, on: display)
        {
            let target = windowPoint(of: point, on: display, width: width, height: height)
            faults.append("the window's move to \(Int(x)) \(Int(y)) is not at \(target.x) \(target.y)")
        }
        return faults
    }
}
