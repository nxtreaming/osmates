import Foundation

// What a Linux guest's kernel console says of its own faults, in Linux's own words (ADR-0073). The console is the
// guest's, so a marker counts only where the kernel puts it: right after the line's first printk timestamp, or at its
// start, and with the format the kernel prints after it. Text a process chooses, a path or a task name of 15
// characters at most, cannot make one.
public struct GuestKernelFault: Codable, Hashable, Sendable, CustomStringConvertible, HostTextConvertible {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case panic
        // The panic's end line, which the kernel prints only when it stays down.
        case panicHalted
        case oops
        // The guest's own I/O or file system error.
        case storage
    }

    public var kind: Kind
    // The panic's reason, or the line from its marker on: printable ASCII, at most `messageLimit` characters.
    public var message: String

    public init(kind: Kind, message: String) {
        self.kind = kind
        self.message = message
    }

    public static let messageLimit = 200

    public var text: HostText {
        switch kind {
        case .panic, .panicHalted: "the guest's kernel panicked: \(guest: message)"
        case .oops: "the guest's kernel reported: \(guest: message)"
        case .storage: "the guest saw a disk error: \(guest: message)"
        }
    }

    public var description: String {
        text.description
    }

    public static func faults(in text: some StringProtocol) -> [GuestKernelFault] {
        text.split(whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }).compactMap { fault(inLine: $0) }
    }

    private static func fault(inLine line: some StringProtocol) -> GuestKernelFault? {
        guard words.contains(where: { line.contains($0) }) else { return nil }
        let text = withoutEscapes(String(line))
        let anchored = text[anchor(in: text)...]
        for (kind, pattern) in markers {
            guard let match = anchored.prefixMatch(of: pattern) else { continue }
            let message =
                switch kind {
                case .panic, .panicHalted:
                    String(anchored[match.range.upperBound...]).replacing(#/ \]---\s*$/#, with: "")
                case .oops, .storage: String(anchored)
                }
            return GuestKernelFault(kind: kind, message: printable(message))
        }
        return nil
    }

    // Just after the first printk timestamp, '[' spaces digits '.' digits ']', and its caller id, '[' spaces T or C
    // digits ']'; the line's start when it has none.
    private static func anchor(in text: String) -> String.Index {
        guard let match = text.firstMatch(of: #/\[ *[0-9]+\.[0-9]+\](?:\[ *[TC][0-9]+\])? ?/#) else {
            return text.startIndex
        }
        return match.range.upperBound
    }

    // ANSI escape sequences, as systemd's status line on the console has, and other control characters but tabs.
    private static func withoutEscapes(_ text: String) -> String {
        text.replacing(#/\e\[[0-9;?]*[ -\/]*[@-~]/#, with: "").replacing(#/\e[@-_]?/#, with: "")
            .unicodeScalars.filter { $0.value >= 0x20 && $0.value != 0x7F || $0 == "\t" }
            .reduce(into: "") { $0.unicodeScalars.append($1) }
    }

    private static func printable(_ text: String) -> String {
        text.unicodeScalars.filter { (0x20...0x7E).contains($0.value) }.prefix(messageLimit)
            .reduce(into: "") { $0.unicodeScalars.append($1) }.trimmingCharacters(in: .whitespaces)
    }

    // A word of each marker: a line without one goes before the expressions, which take about 0.1 ms a line, on the
    // engine's vCPU thread.
    private static let words = [
        "Kernel panic", "Internal error: ", "Unable to handle kernel ", "kernel BUG at ", "BUG: Bad page ",
        " error, dev ",
        "Buffer I/O error on dev ", "EXT4-fs", "BTRFS",
    ]

    // Linux's strings, each with the format its kernel prints after it (ADR-0073 point 8).
    nonisolated(unsafe) private static let markers: [(Kind, Regex<Substring>)] = [
        (.panic, #/Kernel panic - not syncing: /#),
        (.panicHalted, #/---\[ end Kernel panic - not syncing: /#),
        (.oops, #/Internal error: .+?: [0-9a-f]{16} \[#[0-9]+\]/#),
        (.oops, #/Unable to handle kernel .+? at virtual address /#),
        (.oops, #/kernel BUG at [^ ]+:[0-9]+!/#),
        (.oops, #/BUG: Bad page state in process /#),
        (.oops, #/BUG: Bad page map in process /#),
        (.storage, #/[A-Za-z][A-Za-z \/]* error, dev [^ ,]+, sector [0-9]+/#),
        (.storage, #/Buffer I\/O error on dev /#),
        (.storage, #/EXT4-fs error \(device /#),
        (.storage, #/EXT4-fs \([^ )]+\): Remounting filesystem read-only/#),
        (.storage, #/BTRFS: error \(device /#),
        (.storage, #/BTRFS error \(device /#),
        (.storage, #/BTRFS critical \(device /#),
    ]

    // One fault of a kind every 10 seconds, and one panic and one end of a panic in a run, whatever the guest prints.
    public struct Watch: Sendable {
        public static let interval = Duration.seconds(10)
        private var last: [Kind: ContinuousClock.Instant] = [:]
        private var once: Set<Kind> = []

        public init() {}

        public mutating func take(_ fault: GuestKernelFault, at now: ContinuousClock.Instant) -> GuestKernelFault? {
            if fault.kind == .panic || fault.kind == .panicHalted {
                guard once.insert(fault.kind).inserted else { return nil }
            }
            if let previous = last[fault.kind], now - previous < Self.interval {
                return nil
            }
            last[fault.kind] = now
            return fault
        }

        // A line of the console, which may hold one fault.
        public mutating func take(line: some StringProtocol, at now: ContinuousClock.Instant) -> [GuestKernelFault] {
            faults(in: line).compactMap { take($0, at: now) }
        }

        // The engine's guest restarted after its panic: a new run of it.
        public mutating func guestRestarted() {
            once = []
        }
    }
}
