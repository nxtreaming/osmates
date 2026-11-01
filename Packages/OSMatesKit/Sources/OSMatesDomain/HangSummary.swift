import Foundation

// A hang as MetricKit's reader hands it over: the app's bundle and version, when it began, how long, and its stacks of
// binary UUIDs, offsets and sample counts. A binary's path is where the app's own process loads that UUID, if it does.
public struct HangReading: Hashable, Sendable {
    public struct Binary: Hashable, Sendable {
        public var uuid: UUID
        public var name: String
        public var path: String?

        public init(uuid: UUID, name: String, path: String?) {
            self.uuid = uuid
            self.name = name
            self.path = path
        }
    }

    public struct Node: Hashable, Sendable {
        public var binary: UUID?
        public var offset: UInt64?
        public var samples: Int?
        public var children: [Node]

        public init(binary: UUID?, offset: UInt64?, samples: Int?, children: [Node] = []) {
            self.binary = binary
            self.offset = offset
            self.samples = samples
            self.children = children
        }
    }

    public struct Thread: Hashable, Sendable {
        public var attributed: Bool
        public var roots: [Node]

        public init(attributed: Bool, roots: [Node]) {
            self.attributed = attributed
            self.roots = roots
        }
    }

    public var bundleIdentifier: String
    public var applicationVersion: String
    public var start: Date
    public var seconds: Double
    public var threads: [Thread]
    public var binaries: [Binary]

    public init(
        bundleIdentifier: String, applicationVersion: String, start: Date, seconds: Double, threads: [Thread],
        binaries: [Binary]
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.applicationVersion = applicationVersion
        self.start = start
        self.seconds = seconds
        self.threads = threads
        self.binaries = binaries
    }
}

// What a hang report keeps: its process, its length and its stacks, cut breadth-first so a cut keeps the roots
// (ADR-0126 point 5).
public struct HangSummary: Codable, Hashable, Sendable {
    public struct Frame: Codable, Hashable, Sendable {
        // An index into `binaries`.
        public var binary: Int?
        public var offset: Int?
        public var samples: Int
        public var children: [Frame]

        public init(binary: Int?, offset: Int?, samples: Int, children: [Frame] = []) {
            self.binary = binary
            self.offset = offset
            self.samples = samples
            self.children = children
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(binary, forKey: .binary)
            try container.encode(offset, forKey: .offset)
            try container.encode(samples, forKey: .samples)
            try container.encode(children, forKey: .children)
        }
    }

    public struct Thread: Codable, Hashable, Sendable {
        public var attributed: Bool
        public var frames: [Frame]

        public init(attributed: Bool, frames: [Frame]) {
            self.attributed = attributed
            self.frames = frames
        }
    }

    public var day: String
    public var process: ReportProcess
    public var version: String
    public var milliseconds: Int
    public var threads: [Thread]
    public var binaries: [ReportImage]

    public init(
        day: String, process: ReportProcess, version: String, milliseconds: Int, threads: [Thread],
        binaries: [ReportImage]
    ) {
        self.day = day
        self.process = process
        self.version = version
        self.milliseconds = milliseconds
        self.threads = threads
        self.binaries = binaries
    }

    // The app's hang, or a worker's that macOS handed to the app, at the app's version, begun once the switch was on.
    public static func make(_ reading: HangReading, appVersion: String, since: Date) -> HangSummary? {
        guard let process = ReportProcess(bundleIdentifier: reading.bundleIdentifier),
            reading.applicationVersion == appVersion, reading.start >= since, reading.seconds.isFinite,
            reading.seconds > 0
        else { return nil }
        let binaries = Dictionary(reading.binaries.map { ($0.uuid, $0) }) { first, _ in first }
        var kept: [ReportImage] = []
        var indices: [UUID: Int] = [:]
        func index(_ uuid: UUID?) -> Int? {
            guard let uuid else { return nil }
            if let index = indices[uuid] { return index }
            let binary = binaries[uuid]
            kept.append(ReportImage(uuid: uuid.uuidString, name: binary?.name, path: binary?.path))
            indices[uuid] = kept.count - 1
            return kept.count - 1
        }
        // Breadth-first over every thread's roots, then one level deeper, up to the bounds.
        var nodes: [(node: HangReading.Node, depth: Int, children: [Int])] = []
        var roots: [[Int]] = []
        var queue: [(node: HangReading.Node, depth: Int, parent: Int?, thread: Int)] = []
        let threads = Array(reading.threads.prefix(ReportLimits.threads))
        for (thread, value) in threads.enumerated() {
            roots.append([])
            queue += value.roots.map { ($0, 1, nil, thread) }
        }
        var next = 0
        while next < queue.count, nodes.count < ReportLimits.stackNodes {
            let (node, depth, parent, thread) = queue[next]
            next += 1
            nodes.append((node, depth, []))
            let added = nodes.count - 1
            if let parent {
                nodes[parent].children.append(added)
            } else {
                roots[thread].append(added)
            }
            if depth < ReportLimits.depth {
                queue += node.children.map { ($0, depth + 1, added, thread) }
            }
        }
        var frames: [Int: Frame] = [:]
        for position in nodes.indices {
            let node = nodes[position].node
            frames[position] = Frame(
                binary: index(node.binary),
                offset: node.offset.flatMap { $0 <= UInt64(ReportLimits.offset) ? Int(exactly: $0) : nil },
                samples: min(max(node.samples ?? 0, 0), ReportLimits.count))
        }
        func built(_ position: Int) -> Frame {
            var frame = frames[position] ?? Frame(binary: nil, offset: nil, samples: 0)
            frame.children = nodes[position].children.map(built)
            return frame
        }
        return HangSummary(
            day: ReportDay.text(reading.start), process: process, version: reading.applicationVersion,
            milliseconds: max(1, Int(min(reading.seconds * 1000, Double(ReportLimits.longestHang)).rounded())),
            threads: threads.indices.map { Thread(attributed: threads[$0].attributed, frames: roots[$0].map(built)) },
            binaries: kept)
    }

    func check() throws(ReportProblem) {
        try ReportCheck.day(day, "hang.day")
        try ReportCheck.version(version, "hang.version")
        guard process == .app || process == .worker else { throw .field("hang.process", "is not the app or a worker") }
        try ReportCheck.range(milliseconds, 1...ReportLimits.longestHang, "hang.milliseconds")
        guard threads.count <= ReportLimits.threads else { throw .field("hang.threads", "holds too many") }
        guard binaries.count <= ReportLimits.stackNodes else { throw .field("hang.binaries", "holds too many") }
        for (index, binary) in binaries.enumerated() {
            try binary.check("hang.binaries[\(index)]")
        }
        var count = 0
        var level = threads.flatMap(\.frames)
        var depth = 1
        while !level.isEmpty {
            guard depth <= ReportLimits.depth else { throw .field("hang.threads", "go too deep") }
            count += level.count
            guard count <= ReportLimits.stackNodes else { throw .field("hang.threads", "hold too many frames") }
            for frame in level {
                if let binary = frame.binary, !binaries.indices.contains(binary) {
                    throw .field("hang.threads", "name no binary")
                }
                try ReportCheck.range(frame.offset, 0...ReportLimits.offset, "hang.threads.offset")
                try ReportCheck.range(frame.samples, 0...ReportLimits.count, "hang.threads.samples")
            }
            level = level.flatMap(\.children)
            depth += 1
        }
    }
}
