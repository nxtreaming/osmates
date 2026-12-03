import Foundation

// One complete UTC day of usage statistics: the Mac's memory, machines, starts and failed starts per system and Linux
// image, and crashes per process. No name of a machine, a file or the person (ADR-0126 point 7).
public struct UsageDay: Codable, Hashable, Sendable {
    public enum System: String, Codable, Hashable, Sendable, CaseIterable {
        case linux, macOS, windows, freeBSD, unknown
    }

    public static let otherImage = "other"
    public static var linuxImages: [String] {
        GuestImage.catalog.filter { $0.system == .linux }.map(\.id) + [otherImage]
    }

    public struct Machines: Codable, Hashable, Sendable {
        public var system: System
        // The catalog's image of a Linux machine, or `other`; nil for any other system.
        public var image: String?
        // In the library when the day was made.
        public var machines: Int
        // Starting, then running.
        public var starts: Int
        // Starting, then failed.
        public var failedStarts: Int

        public init(system: System, image: String?, machines: Int, starts: Int, failedStarts: Int) {
            self.system = system
            self.image = image
            self.machines = machines
            self.starts = starts
            self.failedStarts = failedStarts
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(system, forKey: .system)
            try container.encode(image, forKey: .image)
            try container.encode(machines, forKey: .machines)
            try container.encode(starts, forKey: .starts)
            try container.encode(failedStarts, forKey: .failedStarts)
        }
    }

    public struct Crashes: Codable, Hashable, Sendable {
        public var app = 0
        public var daemon = 0
        public var cli = 0
        public var worker = 0
        public var virtualization = 0

        public init() {}

        public init(_ processes: [ReportProcess]) {
            for process in processes {
                switch process {
                case .app: app += 1
                case .daemon: daemon += 1
                case .cli: cli += 1
                case .worker: worker += 1
                case .virtualization: virtualization += 1
                }
            }
        }

        var all: [Int] { [app, daemon, cli, worker, virtualization] }
    }

    public var day: String
    public var memoryGiB: Int
    public var systems: [Machines]
    public var crashes: Crashes
    // The day had more trail records than a summary reads.
    public var truncated: Bool

    public init(day: String, memoryGiB: Int, systems: [Machines], crashes: Crashes, truncated: Bool) {
        self.day = day
        self.memoryGiB = memoryGiB
        self.systems = systems
        self.crashes = crashes
        self.truncated = truncated
    }

    private struct Key: Hashable, Comparable {
        var system: System
        var image: String?

        static func < (lhs: Key, rhs: Key) -> Bool {
            let order = System.allCases
            return (order.firstIndex(of: lhs.system) ?? 0, lhs.image ?? "")
                < (order.firstIndex(of: rhs.system) ?? 0, rhs.image ?? "")
        }

        init(system: System, image: String?) {
            self.system = system
            self.image = image
        }

        init(_ configuration: MachineDetails?) {
            guard let configuration else {
                self.init(system: .unknown, image: nil)
                return
            }
            switch configuration.operatingSystem {
            case .linux:
                let image = configuration.source?.image
                let catalog = GuestImage.catalog.contains { $0.id == image }
                self.init(system: .linux, image: catalog ? image : UsageDay.otherImage)
            case .macOS: self.init(system: .macOS, image: nil)
            case .windows: self.init(system: .windows, image: nil)
            case .freeBSD: self.init(system: .freeBSD, image: nil)
            }
        }
    }

    // The day's state records of the trail, at most `ReportLimits.trailRecords` of them. `clonedFrom` is the trail's
    // origin of each machine it knows, `<name>` or `<name>@<snapshot>`: a machine the library no longer has takes the
    // system of the machine it was cloned from, when the library still has that one.
    public static func make(
        day: String, host: HostDescription, listing: LibraryListing, clonedFrom: [VirtualMachineID: String],
        records: [AuditRecord], crashes: [ReportProcess]
    ) -> UsageDay {
        var keys: [VirtualMachineID: Key] = [:]
        var named: [String: Key] = [:]
        var counts: [Key: (machines: Int, starts: Int, failed: Int)] = [:]
        for machine in listing.machines {
            let key = Key(machine.configuration)
            keys[machine.id] = key
            named[machine.configuration?.name ?? machine.status.name] = key
            counts[key, default: (0, 0, 0)].machines += 1
        }
        for (id, origin) in clonedFrom where keys[id] == nil {
            let source = origin.split(separator: "@").first.map(String.init)
            keys[id] = source.flatMap { named[$0] } ?? Key(system: .unknown, image: nil)
        }
        let interval = ReportDay.interval(day)
        var last: [VirtualMachineID: String] = [:]
        for record in records.prefix(ReportLimits.trailRecords) {
            guard record.type == .event, record.op == "state", let id = record.machine?.id,
                let state = record.detail["state"]?.string,
                let date = record.date, interval?.contains(date) ?? false
            else { continue }
            let key = keys[id] ?? Key(system: .unknown, image: nil)
            if last[id] == VirtualMachineState.starting.rawValue {
                if state == VirtualMachineState.running.rawValue {
                    counts[key, default: (0, 0, 0)].starts += 1
                } else if state == VirtualMachineState.failed.rawValue {
                    counts[key, default: (0, 0, 0)].failed += 1
                }
            }
            last[id] = state
        }
        let gibibytes = (Double(host.memory) / Double(1 << 30)).rounded()
        return UsageDay(
            day: day, memoryGiB: gibibytes.isFinite ? Int(gibibytes) : 0,
            systems: counts.keys.sorted().compactMap { key in
                guard let count = counts[key], count.machines + count.starts + count.failed > 0 else { return nil }
                return Machines(
                    system: key.system, image: key.image, machines: count.machines, starts: count.starts,
                    failedStarts: count.failed)
            }, crashes: Crashes(crashes), truncated: records.count > ReportLimits.trailRecords)
    }

    // The crashes of a day, from the bodies of the reports summaries were made of: OSMates' processes at the app's
    // version, and Virtualization services by their worker's coalition. An incident counts once, though macOS can
    // move its report to Retired while the folders are listed.
    public static func crashes(_ summaries: [CrashSummary], on day: String) -> [ReportProcess] {
        var incidents: Set<String> = []
        return summaries.filter { $0.day == day && incidents.insert($0.incident).inserted }.map(\.process)
    }

    // The complete UTC days after the switch's day and after the last one made, the latest seven.
    public static func days(since: Date, made: String?, now: Date) -> [String] {
        guard let first = ReportDay.interval(ReportDay.text(since))?.end,
            let today = ReportDay.interval(ReportDay.text(now))?.start
        else { return [] }
        var day = max(first, today.addingTimeInterval(-Double(ReportLimits.usageDays) * 86400))
        var days: [String] = []
        while day < today {
            let text = ReportDay.text(day)
            if made.map({ text > $0 }) ?? true {
                days.append(text)
            }
            day.addTimeInterval(86400)
        }
        return Array(days.suffix(ReportLimits.usageDays))
    }

    func check() throws(ReportProblem) {
        try ReportCheck.day(day, "usage.day")
        try ReportCheck.range(memoryGiB, 1...65536, "usage.memoryGiB")
        guard systems.count <= System.allCases.count + Self.linuxImages.count else {
            throw .field("usage.systems", "holds too many")
        }
        for entry in systems {
            if entry.system == .linux {
                guard let image = entry.image, Self.linuxImages.contains(image) else {
                    throw .field("usage.systems.image", "is not a catalog image")
                }
            } else if entry.image != nil {
                throw .field("usage.systems.image", "is not for this system")
            }
            for count in [entry.machines, entry.starts, entry.failedStarts] {
                try ReportCheck.range(count, 0...ReportLimits.count, "usage.systems")
            }
        }
        for count in crashes.all {
            try ReportCheck.range(count, 0...ReportLimits.count, "usage.crashes")
        }
    }
}
