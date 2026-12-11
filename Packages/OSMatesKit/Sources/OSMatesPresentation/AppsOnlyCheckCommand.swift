#if DEBUG
    import Foundation
    import OSMatesDomain

    // A guest check's command to a Debug worker's apps-only view, from its `AppsOnlyCheck` default: a sequence, the
    // command and its arguments (ADR-0249 point 16). A path, a text or an app id is the rest of the line.
    public enum AppsOnlyCheckCommand: Equatable, Sendable {
        case open(results: String)
        case state
        case launch(app: String)
        case type(window: UInt64, text: String)
        // At the display's pixels.
        case click(window: UInt64, x: Int, y: Int)
        case minimise(UInt64)
        case restore(UInt64)
        case close(UInt64)
        case report
        // The agent's own answers, as the view gets them: windows/watch, apps/list, apps/icon, windows/act and
        // windows/arrange (point 5).
        case watch
        case apps
        case icon(app: String)
        case act(window: UInt64, GuestWindowAction)
        case arrange([UInt64])
        // Keys straight into the machine's keyboard, as the machine window hands them, for the latency baseline.
        case typeDesktop(text: String)
        // The times inputs went to the machine since the last marks, and clears them.
        case marks
        // What the view did since the worker started, each with its time: requests, the watch's failures and first
        // lists, the apps it opened and the agent's answers, and launchers' sessions.
        case events

        // Nil for a line without a sequence; else the command or what is wrong with it.
        public static func parse(_ line: String) -> (sequence: Int, command: Result<Self, AppsOnlyCheckRefusal>)? {
            let words = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true).map(String.init)
            guard words.count >= 2, let sequence = Int(words[0]) else { return nil }
            let rest = words.count > 2 ? words[2] : ""
            return (sequence, command(words[1], rest))
        }

        private static func command(_ name: String, _ rest: String) -> Result<Self, AppsOnlyCheckRefusal> {
            let arguments = rest.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            let handle = arguments.first.flatMap(UInt64.init)
            switch name {
            case "open":
                return rest.hasPrefix("/") ? .success(.open(results: rest)) : refused("open takes a results path")
            case "state" where arguments.isEmpty:
                return .success(.state)
            case "report" where arguments.isEmpty:
                return .success(.report)
            case "watch" where arguments.isEmpty:
                return .success(.watch)
            case "apps" where arguments.isEmpty:
                return .success(.apps)
            case "marks" where arguments.isEmpty:
                return .success(.marks)
            case "events" where arguments.isEmpty:
                return .success(.events)
            case "icon":
                return rest.isEmpty ? refused("icon takes an app id") : .success(.icon(app: rest))
            case "act":
                guard let handle, arguments.count >= 2, let action = action(arguments[1], Array(arguments.dropFirst(2)))
                else {
                    return refused(
                        "act takes a window and focus, place with four edges, minimize, restore, maximize or close")
                }
                return .success(.act(window: handle, action))
            case "arrange":
                let order = arguments.compactMap(UInt64.init)
                guard !order.isEmpty, order.count == arguments.count else { return refused("arrange takes windows") }
                return .success(.arrange(order))
            case "type-desktop":
                guard !rest.isEmpty, rest.allSatisfy({ typeable.contains($0) }) else {
                    return refused("type-desktop takes lowercase letters, digits and spaces")
                }
                return .success(.typeDesktop(text: rest))
            case "launch":
                return rest.isEmpty ? refused("launch takes an app id") : .success(.launch(app: rest))
            case "type":
                guard let handle, arguments.count >= 2 else { return refused("type takes a window and a text") }
                let text = String(rest.drop { $0 != " " }.dropFirst())
                guard text.allSatisfy({ typeable.contains($0) }) else {
                    return refused("type takes lowercase letters, digits and spaces")
                }
                return .success(.type(window: handle, text: text))
            case "click":
                guard let handle, arguments.count == 3, let x = Int(arguments[1]), let y = Int(arguments[2]) else {
                    return refused("click takes a window and the display's x and y")
                }
                return .success(.click(window: handle, x: x, y: y))
            case "minimise", "restore", "close":
                guard let handle, arguments.count == 1 else { return refused("\(name) takes a window") }
                return .success(
                    name == "minimise" ? .minimise(handle) : name == "restore" ? .restore(handle) : .close(handle))
            default:
                return refused("no command \(name) with \(arguments.count) arguments")
            }
        }

        static let typeable = Set("abcdefghijklmnopqrstuvwxyz0123456789 ")

        // `place` takes the outer frame's left, top, right and bottom.
        private static func action(_ name: String, _ edges: [String]) -> GuestWindowAction? {
            switch (name, edges.count) {
            case ("focus", 0): return .focus
            case ("minimize", 0): return .minimize
            case ("restore", 0): return .restore
            case ("maximize", 0): return .maximize
            case ("close", 0): return .close
            case ("place", 4):
                let values = edges.compactMap(Int.init)
                guard values.count == 4 else { return nil }
                return .place(
                    GuestWindowList.Frame(left: values[0], top: values[1], right: values[2], bottom: values[3]))
            default: return nil
            }
        }

        private static func refused(_ what: String) -> Result<Self, AppsOnlyCheckRefusal> {
            .failure(AppsOnlyCheckRefusal(what: what))
        }
    }

    public struct AppsOnlyCheckRefusal: Error, Equatable, Sendable, CustomStringConvertible {
        public var what: String

        public init(what: String) {
            self.what = what
        }

        public var description: String { what }
    }

    // What the check measures of the frames the hosts get (ADR-0249 point 16): a frame of a window that is black, and
    // how wide a window's pixels changed since an input, in BGRA pixels.
    public enum AppsOnlyCheckPixels {
        // An input shows once its window changed at least this wide, as a typed letter or an opened menu does.
        public static let changeWidth = 9

        // 90 % or more of a 16 by 16 grid of the rectangle with every colour under 24, as no app's window has.
        public static func isBlack(_ bytes: UnsafeRawBufferPointer, bytesPerRow: Int, in rect: DisplayRect) -> Bool {
            guard rect.width > 0, rect.height > 0, rect.x >= 0, rect.y >= 0,
                rect.maxY * bytesPerRow <= bytes.count, rect.maxX * 4 <= bytesPerRow
            else { return false }
            var dark = 0
            for row in 0..<16 {
                for column in 0..<16 {
                    let x = rect.x + (rect.width - 1) * column / 15
                    let y = rect.y + (rect.height - 1) * row / 15
                    let pixel = y * bytesPerRow + x * 4
                    if bytes[pixel] < 24, bytes[pixel + 1] < 24, bytes[pixel + 2] < 24 {
                        dark += 1
                    }
                }
            }
            return dark * 10 >= 256 * 9
        }

        // The rectangle's rows, one after another.
        public static func copy(_ bytes: UnsafeRawBufferPointer, bytesPerRow: Int, of rect: DisplayRect) -> Data? {
            guard rect.width > 0, rect.height > 0, rect.x >= 0, rect.y >= 0,
                rect.maxY * bytesPerRow <= bytes.count, rect.maxX * 4 <= bytesPerRow, let base = bytes.baseAddress
            else { return nil }
            var data = Data(count: rect.width * 4 * rect.height)
            data.withUnsafeMutableBytes { copy in
                guard let target = copy.baseAddress else { return }
                for row in 0..<rect.height {
                    memcpy(
                        target + row * rect.width * 4, base + (rect.y + row) * bytesPerRow + rect.x * 4, rect.width * 4)
                }
            }
            return data
        }

        // From the leftmost to the rightmost pixel that differs between the rectangle's copy from before and now; 0
        // when none does or the sizes differ.
        public static func changedWidth(
            from before: Data, to bytes: UnsafeRawBufferPointer, bytesPerRow: Int, in rect: DisplayRect
        ) -> Int {
            let row = rect.width * 4
            guard rect.width > 0, before.count == row * rect.height, rect.x >= 0, rect.y >= 0,
                rect.maxY * bytesPerRow <= bytes.count, rect.maxX * 4 <= bytesPerRow, let base = bytes.baseAddress
            else { return 0 }
            var left = Int.max
            var right = -1
            before.withUnsafeBytes { old in
                guard let oldBase = old.baseAddress else { return }
                for y in 0..<rect.height {
                    let was = oldBase + y * row
                    let now = base + (rect.y + y) * bytesPerRow + rect.x * 4
                    guard memcmp(was, now, row) != 0 else { continue }
                    let first = (0..<rect.width).first { memcmp(was + $0 * 4, now + $0 * 4, 4) != 0 } ?? 0
                    let last = (0..<rect.width).reversed().first { memcmp(was + $0 * 4, now + $0 * 4, 4) != 0 } ?? 0
                    left = min(left, first)
                    right = max(right, last)
                }
            }
            return right < 0 ? 0 : right - left + 1
        }

        // The nearest rank: the median is 50, p95 is 95.
        public static func percentile(_ percent: Int, of times: [Duration]) -> Duration? {
            let sorted = times.sorted()
            guard !sorted.isEmpty else { return nil }
            let rank = max(1, Int((Double(percent) / 100 * Double(sorted.count)).rounded(.up)))
            return sorted[min(rank, sorted.count) - 1]
        }
    }
#endif
