import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain

extension VirtualMachineToolbox {
    static let defaultCommandTimeout = 600

    func process(_ arguments: [String: JSONValue], background: Bool) throws -> GuestProcessRequest {
        guard let argv = arguments["argv"]?.arrayValue?.compactMap(\.stringValue), !argv.isEmpty else {
            throw ToolError("argv must be a non-empty array of strings.")
        }
        let seconds = arguments["timeout_seconds"]?.intValue
        guard seconds.map({ (1...3600).contains($0) }) ?? true else {
            throw ToolError("timeout_seconds must be between 1 and 3600.")
        }
        let timeout = seconds ?? (background ? nil : Self.defaultCommandTimeout)
        var architecture: GuestArchitecture?
        if let name = arguments["architecture"]?.stringValue {
            guard let named = GuestArchitecture(rawValue: name) else {
                throw ToolError("architecture must be arm64 or x64.")
            }
            architecture = named
        }
        let request = GuestProcessRequest(
            argv, environment: try Self.environment(arguments), workingDirectory: arguments["cwd"]?.stringValue,
            user: arguments["user"]?.stringValue, takesInput: arguments["stdin"] != nil,
            timeout: timeout.map { .seconds($0) }, runsOnDesktop: arguments["desktop"]?.boolValue ?? false,
            architecture: architecture)
        try request.validate()
        return request
    }

    func execute(_ arguments: [String: JSONValue], _ context: MCPCallContext) async throws -> MCPToolOutcome {
        let machine = try await machine(named: arguments)
        let background = arguments["background"]?.boolValue ?? false
        let request = JobRequest.execute(
            machine: machine.name, process: try process(arguments, background: background),
            input: arguments["stdin"]?.stringValue.map { Data($0.utf8) })
        guard background else { return try await runJob(request, arguments, context) }
        _ = try Self.waitSeconds(arguments)
        let status = try await jobs.startJob(request)
        return .result(
            MCPToolResult(
                content: [
                    .text(
                        "Started \(status.summary) in the background as job \(status.id). Read its output with "
                            + "job_output {\"job\": \"\(status.id)\"}, check it with job_status and stop it with "
                            + "job_cancel.")
                ],
                structuredContent: ["job": .string(status.id.description), "state": .string(status.state.rawValue)]))
    }

    // A page of the file from `offset`: whole characters, as bytes when they are not text, and where the next page
    // starts (ADR-0102).
    func readFile(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let machine = try await machine(named: arguments)
        let path = try Self.string(arguments, "path")
        try GuestFile.validate(path: path)
        let limit = arguments["max_bytes"]?.intValue ?? Self.defaultFileLimit
        guard (1...Self.maximumFileLimit).contains(limit) else {
            throw ToolError("max_bytes must be between 1 and \(Self.maximumFileLimit); use vm_pull for larger files.")
        }
        let offset = arguments["offset"] == nil ? 0 : arguments["offset"]?.intValue ?? -1
        guard offset >= 0 else { throw ToolError("offset must be a whole number of bytes from 0.") }
        var contents = Data()
        let reachedEnd = try await service.readFile(path, in: machine.id, from: UInt64(offset), limit: UInt64(limit)) {
            contents.append($0)
        }
        var budget = GuestMarkup.Budget()
        let page = GuestMarkup.payload(contents, source: .file, isEnd: reachedEnd, budget: &budget)
        let next = offset + page.shown
        let complete = reachedEnd && page.shown == contents.count
        let ending =
            complete
            ? "That is the end of the file." : "It continues: read on from offset \(next), or copy it all with vm_pull."
        return MCPToolResult(
            content: [
                .text(
                    "\(path), bytes \(offset) to \(next) of the file. \(ending)"
                        + (page.text.isEmpty ? "" : "\n" + page.text))
            ],
            structuredContent: [
                "path": .string(path), "offset": .number(Double(offset)), "next_offset": .number(Double(next)),
                "complete": .bool(complete), "content": GuestData.payload(page),
            ])
    }

    func writeFile(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let machine = try await machine(named: arguments)
        let path = try Self.string(arguments, "path")
        guard let content = arguments["content"]?.stringValue else { throw ToolError("content is required.") }
        let data: Data
        switch arguments["encoding"]?.stringValue ?? "utf-8" {
        case "utf-8": data = Data(content.utf8)
        case "base64":
            guard let decoded = Data(base64Encoded: content) else { throw ToolError("content is not base64.") }
            data = decoded
        default: throw ToolError("encoding must be utf-8 or base64.")
        }
        guard data.count <= Self.maximumWrite else {
            throw ToolError("content can be at most \(Self.maximumWrite) bytes; use vm_push for larger files.")
        }
        var mode: UInt16?
        if let text = arguments["mode"]?.stringValue {
            guard text.isASCIIDigits(radix: 8), let value = UInt16(text, radix: 8), value <= 0o7777 else {
                throw ToolError("mode must be octal permissions, such as 0644.")
            }
            mode = value
        }
        let owner = arguments["owner"]?.stringValue
        // The first chunk osmatesd sends, which carries the path, mode and owner.
        try GuestFileWrite(path: path, offset: 0, data: Data(), truncates: true, mode: mode, owner: owner).validate()
        var remaining: Data? = data
        try await service.writeFile(path, mode: mode, owner: owner, in: machine.id) {
            defer { remaining = nil }
            return remaining
        }
        let digest = try await service.fileDigest(path, in: machine.id)
        let written = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let verification =
            digest.sha256 == written
            ? Verification(.verified, "The guest agent reads back \(digest.size) bytes with the same SHA-256.")
            : Verification(.failed, "The guest agent reads back \(digest.size) bytes with another SHA-256.")
        return MCPRecovery.checked(
            MCPToolResult(
                content: [.text("Wrote \(data.count) bytes to \(path) in \(machine.name). \(verification)")],
                structuredContent: [
                    "path": .string(path), "bytes": .number(Double(data.count)),
                    "verification": try JSONValue(encoding: verification),
                ]),
            verification)
    }

    // MARK: - Clipboard (ADR-0045)

    static let clipboardText = 32 << 10

    // Text and paths as marked blocks within a result's budget; with an image the result keeps no structured content,
    // which some clients would show their model instead of the image (ADR-0036 point 3).
    func readClipboard(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let machine = try await machine(named: arguments)
        var parts = ClipboardPart.allCases
        if let name = arguments["part"]?.stringValue {
            guard let part = ClipboardPart(rawValue: name) else {
                throw ToolError("part must be text, image or files.")
            }
            parts = [part]
        }
        let options = try ScreenshotOptions(arguments, format: .png)
        let clipboard = ServiceGuestClipboard(service: service, machine: machine.id)
        let state = try await clipboard.state()
        var structured: [String: JSONValue] = [
            "sequence": .number(Double(state.sequence)), "origin": .string(state.origin.rawValue),
            "parts": .array(state.parts.map { .string($0.rawValue) }),
        ]
        if let reason = state.withholding {
            structured["withheld"] = true
            return MCPToolResult(
                content: [.text("\(machine.name)'s clipboard holds \(reason), which OSMates does not read to agents.")],
                structuredContent: .object(structured))
        }
        let (fitting, leftOut) = state.fitting()
        var budget = GuestMarkup.Budget()
        var images: [MCPToolResult.Content] = []
        var lines: [String] = []
        for part in parts where state.parts.contains(part) {
            guard fitting.contains(part) else {
                lines += leftOut.filter { $0.part == part }.map(\.reason)
                continue
            }
            switch part {
            case .text:
                let text = try await clipboard.read(.text, of: state, limit: Self.clipboardText).text ?? ""
                let total = Int(state.text?.bytes ?? 0)
                let page = GuestMarkup.payload(
                    Data(text.utf8), source: .clipboardText, totalBytes: total, isEnd: true, budget: &budget)
                lines.append("Text of \(total) bytes:\n" + page.text)
                structured["text"] = GuestData.payload(page)
            case .image:
                guard let image = try await clipboard.read(.image, of: state).image else { continue }
                let encoded = try ScreenshotEncoding.encode(
                    Screenshot(png: image.png, width: image.width, height: image.height),
                    maxLongEdge: options.maxLongEdge, format: options.format)
                images.append(.image(encoded.data, mimeType: options.format.mimeType))
                lines.append(
                    "An image of \(image.width) x \(image.height) pixels, shown at \(encoded.width) x \(encoded.height)."
                )
                structured["image"] = [
                    "width": .number(Double(image.width)), "height": .number(Double(image.height)),
                    "shown_width": .number(Double(encoded.width)), "shown_height": .number(Double(encoded.height)),
                    "format": .string(options.format.rawValue),
                ]
            case .files:
                let files = try await clipboard.read(.files, of: state).files ?? []
                let items = files.map { JSONValue.string(GuestMarkup.value($0)) }
                let listing = GuestMarkup.listing(
                    files, jsonSizes: items.map(Self.jsonSize), source: .clipboardFiles, budget: &budget)
                lines.append(
                    "\(files.count) file\(files.count == 1 ? "" : "s"):\n" + listing.block
                        + (listing.shown < files.count
                            ? "\n\(listing.shown) of them shown; read them with part: files." : ""))
                structured["files"] = GuestData.listing(Array(items.prefix(listing.shown)))
            }
        }
        let text = lines.isEmpty ? "\(machine.name)'s clipboard holds nothing to read." : lines.joined(separator: "\n")
        return MCPToolResult(content: [.text(text)] + images, structuredContent: .object(structured))
    }

    func writeClipboard(_ arguments: [String: JSONValue]) async throws -> MCPToolResult {
        let machine = try await machine(named: arguments)
        var content = ClipboardContent(text: arguments["text"]?.stringValue)
        if let encoded = arguments["image"]?.stringValue {
            guard let png = Data(base64Encoded: encoded), let image = try? ClipboardImage(png: png) else {
                throw ToolError("image must be a PNG in base64.")
            }
            try image.validate()
            content.image = image
        }
        guard !content.isEmpty else { throw ToolError("Give text, an image or both.") }
        // The set osmatesd makes of the content once it is staged.
        try ClipboardSet(
            stage: 0, text: content.text.map { ClipboardRange(offset: 0, length: UInt64($0.utf8.count)) },
            png: content.image.map { ClipboardRange(offset: 0, length: UInt64($0.png.count)) }
        ).validate()
        let clipboard = ServiceGuestClipboard(service: service, machine: machine.id)
        let sequence = try await clipboard.set(content, origin: .host, concealed: false)
        let verification: Verification
        do {
            let state = try await clipboard.state()
            verification =
                state.sequence == sequence && state.origin == .host
                ? Verification(.verified, "The guest agent reports the clipboard as set by the host.")
                : Verification(.unverified, "The guest's clipboard changed again since it was set.")
        } catch ServiceError.guestFeatureUnavailable {
            // macOS's agent sets text but cannot read the clipboard back; evidence never quotes the guest
            // (ADR-0102).
            verification = Verification(.unverified, "The guest cannot read its clipboard back.")
        }
        let what = [
            content.text.map { "\($0.count) characters of text" },
            content.image.map { "a \($0.width) x \($0.height) image" },
        ].compactMap(\.self).joined(separator: " and ")
        return MCPToolResult(
            content: [.text("Put \(what) on \(machine.name)'s clipboard. \(verification)")],
            structuredContent: [
                "sequence": .number(Double(sequence)), "verification": try JSONValue(encoding: verification),
            ])
    }

    func transfer(_ tool: String, _ arguments: [String: JSONValue]) throws -> JobRequest {
        let paths = FileCopy(
            host: try Self.string(arguments, "host_path"), guest: try Self.string(arguments, "guest_path"))
        guard paths.host.hasPrefix("/") else { throw ToolError("host_path must be an absolute path on this Mac.") }
        let owner = arguments["owner"]?.stringValue
        // The guest path and owner as a push's first chunk carries them.
        try GuestFileWrite(path: paths.guest, offset: 0, data: Data(), truncates: true, owner: owner).validate()
        return .transfer(
            FileTransfer(
                machine: try Self.string(arguments, "vm"), direction: tool == "vm_push" ? .push : .pull, paths: paths,
                owner: owner))
    }

    func runRequest(_ arguments: [String: JSONValue]) throws -> RunRequest {
        func copies(_ key: String) throws -> [FileCopy] {
            try (arguments[key]?.arrayValue ?? []).map { copy in
                guard let host = copy["host_path"]?.stringValue, host.hasPrefix("/"),
                    let guest = copy["guest_path"]?.stringValue
                else { throw ToolError("\(key) entries need an absolute host_path and a guest_path.") }
                try GuestFile.validate(path: guest)
                return FileCopy(host: host, guest: guest)
            }
        }
        var workspace: WorkspaceRequest?
        var diffOutput: String?
        if let given = arguments["workspace"] {
            guard let folder = given["host_path"]?.stringValue, folder.hasPrefix("/") else {
                throw ToolError("workspace needs an absolute host_path.")
            }
            workspace = WorkspaceRequest(folder: folder, guestPath: given["guest_path"]?.stringValue)
            try WorkspaceRequest.validate(guestPath: workspace?.guestPath)
            diffOutput = try given["diff_path"]?.stringValue.map(Self.absoluteHostPath)
        }
        let source = arguments["source"]?.stringValue
        guard source != nil || arguments["snapshot"] == nil else { throw ToolError("snapshot goes with a source.") }
        return RunRequest(
            source: source, snapshot: arguments["snapshot"]?.stringValue,
            process: try process(arguments, background: false), copiesIn: try copies("copy_in"),
            copiesOut: try copies("copy_out"), workspace: workspace, diffOutput: diffOutput,
            queue: arguments["queue"]?.boolValue ?? true)
    }

    // MARK: - Workspaces (ADR-0082)

    // The folder is checked once osmatesd has resolved it on the Mac.
    func workspacePush(_ arguments: [String: JSONValue]) throws -> JobRequest {
        let guestPath = arguments["guest_path"]?.stringValue
        try WorkspaceRequest.validate(guestPath: guestPath)
        return .workspacePush(
            machine: try Self.string(arguments, "vm"),
            request: WorkspaceRequest(
                folder: try Self.absoluteHostPath(try Self.string(arguments, "host_path")), guestPath: guestPath),
            replace: arguments["replace"]?.boolValue ?? false)
    }

    func workspaceDiff(_ arguments: [String: JSONValue]) throws -> JobRequest {
        .workspaceDiff(
            machine: try Self.string(arguments, "vm"),
            output: try arguments["output_path"]?.stringValue.map(Self.absoluteHostPath))
    }

    static func absoluteHostPath(_ path: String) throws -> String {
        guard path.hasPrefix("/") else { throw ToolError("\(path) is not an absolute path on this Mac.") }
        return path
    }
}
