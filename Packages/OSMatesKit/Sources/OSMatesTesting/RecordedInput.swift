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

    public var isWindowMove: Bool {
        if case .move = self { true } else { false }
    }

    public var description: String {
        switch self {
        case .hook(let line): line
        case .key(let name): "key \(name)"
        case .move(let x, let y, let width, let height):
            "move \(Int(x)) \(Int(y)) of \(Int(width)) \(Int(height))"
        }
    }

    // Windows makes WM_MOUSEMOVE when the window retrieves its messages, so its move may come before, between or after
    // the keys.
    public static func faults(
        in lines: [RecordedInput], keys: [String], point: (x: Int, y: Int), display: (width: Double, height: Double)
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
        let moves = lines.filter(\.isWindowMove)
        if moves.count != 1 {
            faults.append("the window got \(moves.count) moves, not one")
        }
        if case .move(let x, let y, let width, let height)? = moves.last {
            // PowerShell's DPI virtualization scales the window's screen from the display, so 2 pixels and the
            // rounding of both.
            let target = (
                x: (Double(point.x) + 0.5) / display.width * width, y: (Double(point.y) + 0.5) / display.height * height
            )
            if abs(x - target.x) > 2 || abs(y - target.y) > 2 {
                faults.append("the window's move to \(Int(x)) \(Int(y)) is not at \(target.x) \(target.y)")
            }
        }
        return faults
    }
}
