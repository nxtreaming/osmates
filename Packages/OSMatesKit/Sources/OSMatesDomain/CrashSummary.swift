import Foundation

// A crash of an OSMates process, from macOS's own report, as an allow-list (ADR-0126 points 3 and 4). Every kept field
// is a number, an enumeration, a version, a UUID, or a name Apple or OSMates gave; the rest of the report never goes.
public struct CrashSummary: Codable, Hashable, Sendable {
    public struct Exception: Codable, Hashable, Sendable {
        public var type: String?
        public var signal: String?
        // The first code only: the second is an address for a bad access or a breakpoint.
        public var code: Int?
        // Cut before " at 0x".
        public var subtype: String?

        public init(type: String?, signal: String?, code: Int?, subtype: String?) {
            self.type = type
            self.signal = signal
            self.code = code
            self.subtype = subtype
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(type, forKey: .type)
            try container.encode(signal, forKey: .signal)
            try container.encode(code, forKey: .code)
            try container.encode(subtype, forKey: .subtype)
        }
    }

    // Its indicator is left out: free text that another process can write, while the namespace and code say the same.
    public struct Termination: Codable, Hashable, Sendable {
        public var namespace: String?
        public var code: Int?

        public init(namespace: String?, code: Int?) {
            self.namespace = namespace
            self.code = code
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(namespace, forKey: .namespace)
            try container.encode(code, forKey: .code)
        }
    }

    // An index into `images`, the offset in that image, and its symbol only when the image keeps its name.
    public struct Frame: Codable, Hashable, Sendable {
        public var image: Int
        public var offset: Int
        public var symbol: String?

        public init(image: Int, offset: Int, symbol: String?) {
            self.image = image
            self.offset = offset
            self.symbol = symbol
        }

        public func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(image, forKey: .image)
            try container.encode(offset, forKey: .offset)
            try container.encode(symbol, forKey: .symbol)
        }
    }

    public enum Reduction {
        // The date is the report's, which the switch's date is compared with.
        case summary(CrashSummary, mac: ReportMac, date: Date)
        case notOurs
        case otherVersion
        case problem(String)
    }

    public var incident: String
    public var day: String
    public var process: ReportProcess
    public var version: String
    public var runTime: RunTime?
    public var exception: Exception
    public var termination: Termination?
    // The crashed thread's, then the last exception backtrace's.
    public var frames: [Frame]
    public var backtrace: [Frame]
    public var images: [ReportImage]

    public init(
        incident: String, day: String, process: ReportProcess, version: String, runTime: RunTime?,
        exception: Exception, termination: Termination?, frames: [Frame], backtrace: [Frame], images: [ReportImage]
    ) {
        self.incident = incident
        self.day = day
        self.process = process
        self.version = version
        self.runTime = runTime
        self.exception = exception
        self.termination = termination
        self.frames = frames
        self.backtrace = backtrace
        self.images = images
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(incident, forKey: .incident)
        try container.encode(day, forKey: .day)
        try container.encode(process, forKey: .process)
        try container.encode(version, forKey: .version)
        try container.encode(runTime, forKey: .runTime)
        try container.encode(exception, forKey: .exception)
        try container.encode(termination, forKey: .termination)
        try container.encode(frames, forKey: .frames)
        try container.encode(backtrace, forKey: .backtrace)
        try container.encode(images, forKey: .images)
    }

    // A crash report of bug type 309 (Apple's documented JSON) of an OSMates process at `appVersion`, or of a
    // Virtualization service in a worker's coalition at any version.
    public static func make(ips: String, appVersion: String) -> Reduction {
        let (header, parsed) = IPSReport.parse(ips)
        guard let header, let type = header["bug_type"] as? String else {
            return .problem("its header has no bug_type")
        }
        guard type == "309" else { return .notOurs }
        guard let body = parsed else { return .problem("its body does not parse") }
        let bundleInfo = body["bundleInfo"] as? [String: Any] ?? [:]
        guard
            let process = ReportProcess(
                processName: body["procName"] as? String ?? header["name"] as? String ?? "",
                bundle: bundleInfo["CFBundleIdentifier"] as? String ?? header["bundleID"] as? String ?? "",
                coalition: body["coalitionName"] as? String ?? "")
        else { return .notOurs }
        let version: String
        if process.isOurs {
            version = bundleInfo["CFBundleShortVersionString"] as? String ?? header["app_version"] as? String ?? ""
            guard version == appVersion else { return .otherVersion }
        } else {
            version = bundleInfo["CFBundleVersion"] as? String ?? header["build_version"] as? String ?? ""
        }
        guard (try? ReportCheck.version(version, "version")) != nil else { return .problem("its version is not one") }
        guard let date = DiagnosticReport.date(header["timestamp"]) else {
            return .problem("its header has no timestamp")
        }
        guard let incident = (header["incident_id"] as? String).flatMap(UUID.init(uuidString:)) else {
            return .problem("its header has no incident_id")
        }
        let system = body["osVersion"] as? [String: Any] ?? [:]
        var train = system["train"] as? String ?? ""
        if train.hasPrefix("macOS ") {
            train.removeFirst("macOS ".count)
        }
        // A security response's letter, as in 13.4.1 (c), is in the build already.
        if let release = train.wholeMatch(of: /(.+) \([a-z]\)/) {
            train = String(release.1)
        }
        let mac = ReportMac(
            model: body["modelCode"] as? String ?? "", macOS: train, macOSBuild: system["build"] as? String ?? "")
        guard (try? ReportCheck.pattern(mac.model, ReportCheck.model, "")) != nil,
            (try? ReportCheck.pattern(mac.macOS, ReportCheck.macOS, "")) != nil,
            (try? ReportCheck.pattern(mac.macOSBuild, ReportCheck.build, "")) != nil
        else { return .problem("its Mac's model or macOS is not of its form") }
        let launched = DiagnosticReport.date(body["procLaunch"])
        let captured = DiagnosticReport.date(body["captureTime"])
        var images = Images(used: body["usedImages"] as? [[String: Any]] ?? [])
        let threads = body["threads"] as? [[String: Any]] ?? []
        let crashed = (body["faultingThread"] as? Int).flatMap { threads.indices.contains($0) ? threads[$0] : nil }
        let frames = images.frames(crashed?["frames"] as? [[String: Any]] ?? [])
        let backtrace = images.frames(body["lastExceptionBacktrace"] as? [[String: Any]] ?? [])
        let summary = CrashSummary(
            incident: incident.uuidString, day: ReportDay.text(date), process: process, version: version,
            runTime: launched.flatMap { launched in
                captured.flatMap { RunTime(seconds: $0.timeIntervalSince(launched)) }
            },
            exception: exception(body["exception"] as? [String: Any] ?? [:]),
            termination: (body["termination"] as? [String: Any]).map { termination in
                Termination(
                    namespace: matching(termination["namespace"], ReportCheck.namespace),
                    code: code(termination["code"]))
            }, frames: frames, backtrace: backtrace, images: images.kept)
        return .summary(summary, mac: mac, date: date)
    }

    private static func exception(_ exception: [String: Any]) -> Exception {
        var subtype = exception["subtype"] as? String
        if let cut = subtype?.range(of: " at 0x") {
            subtype = subtype.map { String($0[..<cut.lowerBound]) }
        }
        return Exception(
            type: matching(exception["type"], ReportCheck.exceptionType),
            signal: matching(exception["signal"], ReportCheck.signal),
            code: code((exception["rawCodes"] as? [Any])?.first), subtype: ReportText.safe(subtype))
    }

    private static func matching(_ value: Any?, _ pattern: Regex<Substring>) -> String? {
        guard let text = value as? String, text.wholeMatch(of: pattern) != nil else { return nil }
        return text
    }

    // A code past 32 bits reads as an address.
    private static func code(_ value: Any?) -> Int? {
        guard let code = value as? Int, (0...ReportLimits.code).contains(code) else { return nil }
        return code
    }

    // The images the kept frames name, in the order they first name them.
    private struct Images {
        static let zero = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

        let used: [[String: Any]]
        var kept: [ReportImage] = []
        var indices: [Int: Int] = [:]

        init(used: [[String: Any]]) {
            self.used = used
        }

        // The absolute pseudo-image, whose offsets are the frames' addresses.
        static func isAbsolute(_ image: [String: Any]) -> Bool {
            image["source"] as? String == "A"
                || (image["base"] as? Int == 0 && (image["uuid"] as? String).flatMap(UUID.init(uuidString:)) == zero)
        }

        mutating func frames(_ frames: [[String: Any]]) -> [Frame] {
            frames.prefix(ReportLimits.frames).compactMap { frame in
                guard let index = frame["imageIndex"] as? Int, used.indices.contains(index),
                    !Self.isAbsolute(used[index]),
                    let offset = frame["imageOffset"] as? Int, (0...ReportLimits.offset).contains(offset)
                else { return nil }
                let image = indices[index] ?? add(index)
                return Frame(
                    image: image, offset: offset,
                    symbol: kept[image].keepsSymbols ? ReportText.safe(frame["symbol"] as? String) : nil)
            }
        }

        private mutating func add(_ index: Int) -> Int {
            let image = used[index]
            kept.append(
                ReportImage(
                    uuid: image["uuid"] as? String, name: image["name"] as? String, path: image["path"] as? String))
            indices[index] = kept.count - 1
            return kept.count - 1
        }
    }

    func check() throws(ReportProblem) {
        try ReportCheck.pattern(incident, ReportCheck.uuid, "crash.incident")
        try ReportCheck.day(day, "crash.day")
        try ReportCheck.version(version, "crash.version")
        try ReportCheck.optional(exception.type, ReportCheck.exceptionType, "crash.exception.type")
        try ReportCheck.optional(exception.signal, ReportCheck.signal, "crash.exception.signal")
        try ReportCheck.range(exception.code, 0...ReportLimits.code, "crash.exception.code")
        try ReportCheck.text(exception.subtype, "crash.exception.subtype")
        if let termination {
            try ReportCheck.optional(termination.namespace, ReportCheck.namespace, "crash.termination.namespace")
            try ReportCheck.range(termination.code, 0...ReportLimits.code, "crash.termination.code")
        }
        guard images.count <= ReportLimits.images else { throw .field("crash.images", "holds too many") }
        for (index, image) in images.enumerated() {
            try image.check("crash.images[\(index)]")
        }
        for (name, list) in [("crash.frames", frames), ("crash.backtrace", backtrace)] {
            guard list.count <= ReportLimits.frames else { throw .field(name, "holds too many") }
            for frame in list {
                guard images.indices.contains(frame.image) else { throw .field(name, "names no image") }
                try ReportCheck.range(frame.offset, 0...ReportLimits.offset, name + ".offset")
                try ReportCheck.text(frame.symbol, name + ".symbol")
                if frame.symbol != nil, images[frame.image].name == nil {
                    throw .field(name, "has a symbol of an image without a name")
                }
            }
        }
    }
}
