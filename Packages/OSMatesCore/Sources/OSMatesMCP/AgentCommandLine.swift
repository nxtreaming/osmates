import Darwin
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// What each `osmates agent` command sends: the arguments of its one MCP tool, which the toolbox then checks as it
// checks an MCP client's (ADR-0143). A flag is the tool argument's name with `-` for `_`; the commands that build one
// input action keep the person's words for it.
public enum AgentCommandLine {
    public struct Coordinates: Hashable, Sendable {
        public var space: String?
        public var screenshotWidth: Int?

        public init(space: String? = nil, screenshotWidth: Int? = nil) {
            self.space = space
            self.screenshotWidth = screenshotWidth
        }

        func add(to arguments: inout [String: JSONValue]) {
            arguments["coordinate_space"] = space.map(JSONValue.string)
            arguments["screenshot_width"] = screenshotWidth.map { .number(Double($0)) }
        }
    }

    public struct Image: Hashable, Sendable {
        public var maxLongEdge: Int?
        public var format: String?

        public init(maxLongEdge: Int? = nil, format: String? = nil) {
            self.maxLongEdge = maxLongEdge
            self.format = format
        }

        func add(to arguments: inout [String: JSONValue]) {
            arguments["max_long_edge"] = maxLongEdge.map { .number(Double($0)) }
            arguments["format"] = format.map(JSONValue.string)
        }
    }

    public struct Input: Hashable, Sendable {
        public var frameID: String?
        public var coordinates: Coordinates
        public var screenshotAfter: Bool
        public var image: Image
        // The display the points are on; nil is display 0 (ADR-0226).
        public var display: Int?

        public init(
            frameID: String? = nil, coordinates: Coordinates = Coordinates(), screenshotAfter: Bool = false,
            image: Image = Image(), display: Int? = nil
        ) {
            self.frameID = frameID
            self.coordinates = coordinates
            self.screenshotAfter = screenshotAfter
            self.image = image
            self.display = display
        }
    }

    // What the command line holds that no tool would take, found before anything runs.
    public struct Problem: Error, Hashable, Sendable, CustomStringConvertible {
        public var description: String

        init(_ description: String) {
            self.description = description
        }
    }

    public static func screenshot(
        _ vm: String, region: [Double], coordinates: Coordinates, image: Image, display: Int? = nil
    ) throws -> [String: JSONValue] {
        var arguments = machine(vm)
        arguments["display"] = display.map { .number(Double($0)) }
        arguments["region"] = try corners(region)
        coordinates.add(to: &arguments)
        image.add(to: &arguments)
        return arguments
    }

    // A screenshot nobody asked for costs a file, so it is the one default that differs from the tool's.
    public static func wait(
        _ vm: String, until: String?, sinceFrame: String?, quietMS: Int?, timeoutSeconds: Int?, screenshot: Bool,
        image: Image, display: Int? = nil
    ) -> [String: JSONValue] {
        var arguments = machine(vm)
        arguments["display"] = display.map { .number(Double($0)) }
        arguments["until"] = until.map(JSONValue.string)
        arguments["since_frame"] = sinceFrame.map(JSONValue.string)
        arguments["quiet_ms"] = quietMS.map { .number(Double($0)) }
        arguments["timeout_seconds"] = timeoutSeconds.map { .number(Double($0)) }
        arguments["screenshot"] = .bool(screenshot)
        if screenshot {
            image.add(to: &arguments)
        }
        return arguments
    }

    public static func text(
        _ vm: String, region: [Double], coordinates: Coordinates, minConfidence: Double?, display: Int? = nil
    ) throws -> [String: JSONValue] {
        var arguments = machine(vm)
        arguments["display"] = display.map { .number(Double($0)) }
        arguments["region"] = try corners(region)
        coordinates.add(to: &arguments)
        arguments["min_confidence"] = minConfidence.map(JSONValue.number)
        return arguments
    }

    public static func elements(
        _ vm: String, scope: String?, ref: String?, maxDepth: Int?, maxElements: Int?, includeOffscreen: Bool,
        mode: String?, since: String?, coordinates: Coordinates, timeoutSeconds: Int?
    ) -> [String: JSONValue] {
        var arguments = machine(vm)
        arguments["scope"] = scope.map(JSONValue.string)
        arguments["ref"] = ref.map(JSONValue.string)
        arguments["max_depth"] = maxDepth.map { .number(Double($0)) }
        arguments["max_elements"] = maxElements.map { .number(Double($0)) }
        arguments["include_offscreen"] = includeOffscreen ? true : nil
        arguments["mode"] = mode.map(JSONValue.string)
        arguments["since"] = since.map(JSONValue.string)
        coordinates.add(to: &arguments)
        arguments["timeout_seconds"] = timeoutSeconds.map { .number(Double($0)) }
        return arguments
    }

    public static func act(
        _ vm: String, ref: String, action: String, value: String?, coordinates: Coordinates, timeoutSeconds: Int?
    ) -> [String: JSONValue] {
        var arguments = machine(vm)
        arguments["ref"] = .string(ref)
        arguments["action"] = .string(action)
        arguments["value"] = value.map(JSONValue.string)
        coordinates.add(to: &arguments)
        arguments["timeout_seconds"] = timeoutSeconds.map { .number(Double($0)) }
        return arguments
    }

    // `count` 2 and 3 are the vocabularies' double and triple clicks.
    public static func click(
        _ vm: String, x: Int, y: Int, button: String?, count: Int, holding: String?, input: Input
    ) throws -> [String: JSONValue] {
        let kinds = [1: "click", 2: "double_click", 3: "triple_click"]
        guard let kind = kinds[count] else { throw Problem("--count is 1, 2 or 3.") }
        var action: [String: JSONValue] = ["action": .string(kind), "coordinate": point(x, y)]
        action["button"] = button.map(JSONValue.string)
        action["keys"] = modifiers(holding)
        return actions(vm, [.object(action)], input: input)
    }

    public static func move(_ vm: String, x: Int, y: Int, holding: String?, input: Input) -> [String: JSONValue] {
        var action: [String: JSONValue] = ["action": "mouse_move", "coordinate": point(x, y)]
        action["keys"] = modifiers(holding)
        return actions(vm, [.object(action)], input: input)
    }

    // `points` are x1 y1 x2 y2 and so on; with `toDisplay`, the points after the first are on that display.
    public static func drag(_ vm: String, points: [Int], holding: String?, toDisplay: Int? = nil, input: Input) throws
        -> [String: JSONValue]
    {
        guard points.count >= 4, points.count.isMultiple(of: 2) else {
            throw Problem("Give at least two points: x1 y1 x2 y2.")
        }
        let path = stride(from: 0, to: points.count, by: 2).map { index -> JSONValue in
            ["x": .number(Double(points[index])), "y": .number(Double(points[index + 1]))]
        }
        var action: [String: JSONValue] = ["action": "left_click_drag", "path": .array(path)]
        action["keys"] = modifiers(holding)
        action["to_display"] = toDisplay.map { .number(Double($0)) }
        return actions(vm, [.object(action)], input: input)
    }

    // `dx` and `dy` are wheel notches, as the person's command takes them; the tool takes 100 pixels a notch.
    public static func scroll(_ vm: String, x: Int, y: Int, dx: Double, dy: Double, holding: String?, input: Input)
        -> [String: JSONValue]
    {
        var action: [String: JSONValue] = [
            "action": "scroll", "coordinate": point(x, y), "scroll_x": .number(dx * InputAction.pixelsPerNotch),
            "scroll_y": .number(dy * InputAction.pixelsPerNotch),
        ]
        action["keys"] = modifiers(holding)
        return actions(vm, [.object(action)], input: input)
    }

    // Each key with its modifiers joined by +, pressed in order.
    public static func key(_ vm: String, keys: [String], repeating: Int, input: Input) throws -> [String: JSONValue] {
        guard !keys.isEmpty else { throw Problem("Name a key to press.") }
        var action: [String: JSONValue] = ["action": "key", "text": .string(keys.joined(separator: " "))]
        action["repeat"] = repeating == 1 ? nil : .number(Double(repeating))
        return actions(vm, [.object(action)], input: input)
    }

    public static func actions(_ vm: String, _ actions: [JSONValue], input: Input) -> [String: JSONValue] {
        var arguments = machine(vm)
        arguments["actions"] = .array(actions)
        arguments["frame_id"] = input.frameID.map(JSONValue.string)
        input.coordinates.add(to: &arguments)
        arguments["screenshot_after"] = input.screenshotAfter ? true : nil
        input.image.add(to: &arguments)
        arguments["display"] = input.display.map { .number(Double($0)) }
        return arguments
    }

    public static func type(_ vm: String, text: String, method: String?, submit: Bool) -> [String: JSONValue] {
        var arguments = machine(vm)
        arguments["text"] = .string(text)
        arguments["method"] = method.map(JSONValue.string)
        arguments["submit"] = submit ? true : nil
        return arguments
    }

    public static func readClipboard(_ vm: String, part: String?, image: Image) -> [String: JSONValue] {
        var arguments = machine(vm)
        arguments["part"] = part.map(JSONValue.string)
        image.add(to: &arguments)
        return arguments
    }

    // `image` is a PNG in base64, as the tool takes it: no typed command reads a file of the Mac.
    public static func writeClipboard(_ vm: String, text: String?, image: String?) throws -> [String: JSONValue] {
        guard text != nil || image != nil else { throw Problem("Give --text, --image or both.") }
        var arguments = machine(vm)
        arguments["text"] = text.map(JSONValue.string)
        arguments["image"] = image.map(JSONValue.string)
        return arguments
    }

    // `size` is WxH, as `vm resize` takes it.
    public static func resize(_ vm: String, size: String, scale: Int?) throws -> [String: JSONValue] {
        let parts = size.lowercased().split(separator: "x", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ $0.isASCIIDigits() }), let width = Int(parts[0]),
            let height = Int(parts[1])
        else {
            throw Problem("\"\(size)\" is not a size such as 1920x1080.")
        }
        var arguments = machine(vm)
        arguments["width"] = .number(Double(width))
        arguments["height"] = .number(Double(height))
        arguments["scale"] = scale.map { .number(Double($0)) }
        return arguments
    }

    public static func signIn(_ vm: String, locked: Bool) -> [String: JSONValue] {
        var arguments = machine(vm)
        arguments["locked"] = locked ? true : nil
        return arguments
    }

    // `call`'s arguments: one JSON object, as MCP's tools/call carries it.
    public static func object(_ text: String) throws -> [String: JSONValue] {
        guard case .object(let members) = try json(text) else {
            throw Problem("The arguments are one JSON object, such as {\"vm\": \"dev\"}.")
        }
        return members
    }

    // `actions`' list: a JSON array of input_actions' actions.
    public static func list(_ text: String) throws -> [JSONValue] {
        guard case .array(let items) = try json(text) else {
            throw Problem("The actions are one JSON array, such as [{\"action\": \"key\", \"text\": \"return\"}].")
        }
        return items
    }

    private static func json(_ text: String) throws -> JSONValue {
        do {
            return try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        } catch {
            throw Problem("It is not JSON: \(error.localizedDescription)")
        }
    }

    private static func machine(_ vm: String) -> [String: JSONValue] {
        ["vm": .string(vm)]
    }

    private static func point(_ x: Int, _ y: Int) -> JSONValue {
        .array([.number(Double(x)), .number(Double(y))])
    }

    private static func corners(_ region: [Double]) throws -> JSONValue? {
        guard !region.isEmpty else { return nil }
        guard region.count == 4, region.allSatisfy(\.isFinite) else {
            throw Problem("--region takes four numbers: x0 y0 x1 y1.")
        }
        return .array(region.map(JSONValue.number))
    }

    // shift+ctrl holds Shift and Control.
    private static func modifiers(_ holding: String?) -> JSONValue? {
        guard let holding, !holding.isEmpty else { return nil }
        return .array(holding.split(separator: "+").map { .string(String($0)) })
    }
}

// One tool call of an `osmates agent` command: the toolbox `osmates mcp` runs, in this process, as a client without
// tasks, progress or URL elicitation, under the call's name for the trail. What it prints is the result: the text, or
// with --json the structured content as one line; a failure ends standard error with MCP's error object (ADR-0143).
public struct AgentToolRun: Sendable {
    public enum Outcome: Hashable, Sendable {
        case succeeded
        // The error object's kind gives the status: 1, 65 or 75.
        case failed(ProblemKind)
        // The tool printed its result, whose check failed.
        case checkFailed
        // A signal cancelled the call; held keys went up.
        case interrupted
    }

    public struct Output: Sendable {
        public var standardOutput: String?
        public var standardError: [String]
        public var outcome: Outcome
    }

    let toolbox: any MCPToolbox
    // `<pid>@<start>` of the command, which no other call of the session has.
    let call: String
    // Writes an image, its data and extension, and returns its path.
    let saveImage: @Sendable (Data, String) throws -> String

    public init(
        toolbox: any MCPToolbox, call: String, saveImage: @escaping @Sendable (Data, String) throws -> String
    ) {
        self.toolbox = toolbox
        self.call = call
        self.saveImage = saveImage
    }

    public func run(_ tool: String, arguments: [String: JSONValue], json: Bool) async -> Output {
        let answer = await AuditContext.$tool.withValue(AuditToolCall(name: tool, call: call)) {
            await toolbox.call(tool, arguments: arguments, context: MCPCallContext())
        }
        let interrupted = Task.isCancelled
        guard case .result(let result) = answer else {
            // Tasks, URL elicitation and handovers are never asked for here.
            let failure = MCPToolResult.failure(
                Explanation(problem: "\(tool) answered in a way a command cannot print."))
            return Self.render(failure, json: json, interrupted: interrupted, saveImage: saveImage)
        }
        return Self.render(result, json: json, interrupted: interrupted, saveImage: saveImage)
    }

    // A failure before any tool ran, such as a command that started while OSMates was replaced, as MCP words it.
    public static func failure(_ explanation: Explanation, json: Bool) -> Output {
        // A failure holds no image.
        render(.failure(explanation), json: json, interrupted: false, saveImage: { _, _ in "" })
    }

    // A signal that came after the tool did what it was asked leaves its result as it is.
    static func render(
        _ result: MCPToolResult, json: Bool, interrupted: Bool, saveImage: (Data, String) throws -> String
    ) -> Output {
        var errors: [String] = []
        var unsaved: String?
        for case .image(let data, let mimeType) in result.content {
            do {
                errors.append("image: " + (try saveImage(data, mimeType == "image/png" ? "png" : "jpg")))
            } catch {
                let problem = "The image could not be saved: \(error)"
                errors.append("osmates: " + problem)
                unsaved = unsaved ?? problem
            }
        }
        let text = result.content.compactMap { content -> String? in
            if case .text(let text) = content { text } else { nil }
        }.joined(separator: "\n")
        var output = Output(standardOutput: nil, standardError: errors, outcome: .succeeded)
        let fields = result.structuredContent?.objectValue ?? [:]
        if !result.isError {
            output.standardOutput = json ? line(.object(fields)) : text
            if let unsaved {
                if json {
                    output.standardError.append(line(["error": MCPRecovery.error(Explanation(problem: unsaved))]))
                }
                output.outcome = .failed(.failed)
            }
        } else {
            let error = fields["error"] ?? MCPRecovery.error(Explanation(problem: text))
            let kind = error["kind"]?.stringValue.flatMap(ProblemKind.init(rawValue:)) ?? .failed
            // A failed check keeps the tool's own fields beside the error; a job's failure names the job.
            let own = fields.filter { !["error", "job", "state"].contains($0.key) }
            if !own.isEmpty {
                output.standardOutput = json ? line(.object(own)) : text
                output.standardError.append(
                    json ? line(["error": error]) : "osmates: \(error["message"]?.stringValue ?? text)")
                output.outcome = .checkFailed
            } else {
                var failure = fields
                failure["error"] = error
                output.standardError.append(json ? line(.object(failure)) : text)
                output.outcome = .failed(kind)
            }
            if interrupted {
                output.outcome = .interrupted
            }
        }
        return output
    }

    static func line(_ value: JSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(value)) ?? Data("{}".utf8)
        return String(decoding: GuestText.escapedJSON(data), as: UTF8.self)
    }
}

// Where `osmates agent` writes the images of its results. The command picks each name: nothing the model or the guest
// names becomes a path (ADR-0143).
public final class AgentImageFolder: Sendable {
    public static let lifetime: TimeInterval = 24 * 60 * 60
    static let relativePath = "Library/Caches/com.osmates.OSMates/agent"

    public enum Problem: Error, Hashable, Sendable, CustomStringConvertible {
        case link(String)
        case notOwned(String)
        case notAFolder(String)
        case system(String, Int32)

        public var description: String {
            switch self {
            case .link(let path): "\(path) is a link; OSMates writes images only into a folder of its own."
            case .notOwned(let path): "\(path) belongs to another user."
            case .notAFolder(let path): "\(path) is not a folder."
            case .system(let what, let code): "\(what): \(String(cString: strerror(code)))"
            }
        }
    }

    public let folder: URL
    // Without a trailing slash, through which a link would be followed.
    public let path: String
    private let home: String
    private let process: Int32
    private let user: uid_t
    private let now: @Sendable () -> Date
    private let next = Mutex(1)

    public static func folder(home: URL) -> URL {
        home.appending(path: relativePath, directoryHint: .isDirectory)
    }

    // `user` is whose folder it must be.
    public init(
        home: URL, process: Int32 = getpid(), user: uid_t = getuid(), now: @escaping @Sendable () -> Date = { .now }
    ) {
        folder = Self.folder(home: home)
        path = URL(filePath: folder.path(percentEncoded: false), directoryHint: .notDirectory).path(
            percentEncoded: false)
        self.home = URL(filePath: home.path(percentEncoded: false), directoryHint: .notDirectory).path(
            percentEncoded: false)
        self.process = process
        self.user = user
        self.now = now
    }

    public func write(_ data: Data, extension suffix: String) throws -> String {
        let directory = try openFolder()
        defer { close(directory) }
        removeOld(in: directory)
        while true {
            let number = next.withLock { number in
                defer { number += 1 }
                return number
            }
            let name = "\(process)-\(number).\(suffix)"
            let file = openat(directory, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            if file < 0, errno == EEXIST { continue }
            guard file >= 0 else { throw Problem.system("\(name) cannot be made", errno) }
            defer { close(file) }
            let written = data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let count = Darwin.write(file, bytes.baseAddress?.advanced(by: offset), bytes.count - offset)
                    guard count > 0 else { return false }
                    offset += count
                }
                return true
            }
            guard written else {
                let code = errno
                unlinkat(directory, name, 0)
                throw Problem.system("\(name) cannot be written", code)
            }
            return path + "/" + name
        }
    }

    private func openFolder() throws -> Int32 {
        var made = home
        for name in Self.relativePath.split(separator: "/").dropLast() {
            made += "/" + name
            if mkdir(made, 0o755) != 0, errno != EEXIST {
                throw Problem.system("\(made) cannot be made", errno)
            }
        }
        if mkdir(path, 0o700) != 0, errno != EEXIST {
            throw Problem.system("\(path) cannot be made", errno)
        }
        var status = stat()
        guard lstat(path, &status) == 0 else { throw Problem.system("\(path) cannot be read", errno) }
        switch status.st_mode & S_IFMT {
        case S_IFLNK: throw Problem.link(path)
        case S_IFDIR: break
        default: throw Problem.notAFolder(path)
        }
        let directory = Darwin.open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else {
            throw errno == ELOOP ? Problem.link(path) : Problem.system("\(path) cannot be opened", errno)
        }
        guard fstat(directory, &status) == 0 else {
            let code = errno
            close(directory)
            throw Problem.system("\(path) cannot be read", code)
        }
        guard status.st_uid == user else {
            close(directory)
            throw Problem.notOwned(path)
        }
        if status.st_mode & 0o777 != 0o700, fchmod(directory, 0o700) != 0 {
            let code = errno
            close(directory)
            throw Problem.system("\(path) cannot be made private", code)
        }
        return directory
    }

    // Regular files only: a link or a folder someone put there stays.
    private func removeOld(in directory: Int32) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: path)) ?? []
        let oldest = now().timeIntervalSince1970 - Self.lifetime
        for name in names {
            var status = stat()
            guard fstatat(directory, name, &status, AT_SYMLINK_NOFOLLOW) == 0, status.st_mode & S_IFMT == S_IFREG,
                Double(status.st_mtimespec.tv_sec) < oldest
            else { continue }
            unlinkat(directory, name, 0)
        }
    }
}
