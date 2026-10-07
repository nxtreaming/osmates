import Foundation
import os

/// A tool an MCP server offers.
public struct MCPTool: Sendable {
    public var name: String
    public var title: String
    public var description: String
    public var inputSchema: JSONValue
    public var outputSchema: JSONValue?
    /// `readOnlyHint`, `destructiveHint`, `idempotentHint` and `openWorldHint`.
    public var annotations: JSONValue

    public init(
        name: String,
        title: String,
        description: String,
        inputSchema: JSONValue,
        outputSchema: JSONValue? = nil,
        annotations: JSONValue
    ) {
        self.name = name
        self.title = title
        self.description = description
        self.inputSchema = inputSchema
        self.outputSchema = outputSchema
        self.annotations = annotations
    }

    var json: JSONValue {
        var members: [String: JSONValue] = [
            "name": .string(name), "title": .string(title), "description": .string(description),
            "inputSchema": inputSchema, "annotations": annotations,
        ]
        if let outputSchema {
            members["outputSchema"] = outputSchema
        }
        return .object(members)
    }
}

/// What a tool call produced. Failures the model can act on are results with `isError`, not protocol errors.
public struct MCPToolResult: Sendable {
    public enum Content: Sendable {
        case text(String)
        case image(Data, mimeType: String)
    }

    public var content: [Content]
    public var structuredContent: JSONValue?
    public var isError: Bool

    public init(content: [Content], structuredContent: JSONValue? = nil, isError: Bool = false) {
        self.content = content
        self.structuredContent = structuredContent
        self.isError = isError
    }

    public static func failure(_ message: String) -> MCPToolResult {
        MCPToolResult(content: [.text(message)], isError: true)
    }

    var json: JSONValue {
        var members: [String: JSONValue] = [
            "content": .array(
                content.map { content in
                    switch content {
                    case .text(let text):
                        ["type": "text", "text": .string(text)]
                    case .image(let data, let mimeType):
                        ["type": "image", "data": .string(data.base64EncodedString()), "mimeType": .string(mimeType)]
                    }
                })
        ]
        if let structuredContent {
            members["structuredContent"] = structuredContent
        }
        if isError {
            members["isError"] = true
        }
        return .object(members)
    }
}

/// The tools an MCP server serves, and what they do.
public protocol MCPToolbox: Sendable {
    var tools: [MCPTool] { get }
    /// Runs a tool. Called only with the name of a tool in `tools`.
    func call(_ name: String, arguments: [String: JSONValue]) async -> MCPToolResult
}

/// An MCP server that speaks both protocol eras (spike S5):
///
/// - modern (2026-07-28): every request names its version in `_meta`; the server answers `server/discover` and
///   keeps no session;
/// - legacy (2025-11-25 and earlier): an `initialize` handshake selects a version for the rest of the connection.
///
/// It serves tools only. Requests are handled concurrently, and `notifications/cancelled` cancels one.
public actor MCPServer {
    public static let modernVersions = ["2026-07-28"]
    public static let legacyVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    static let protocolVersionKey = "io.modelcontextprotocol/protocolVersion"
    static let clientCapabilitiesKey = "io.modelcontextprotocol/clientCapabilities"
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "mcp")
    static let serverInfoKey = "io.modelcontextprotocol/serverInfo"

    private let toolbox: any MCPToolbox
    private let serverInfo: JSONValue
    private let instructions: String
    private let send: @Sendable (JSONValue) async -> Void
    /// The version an `initialize` handshake chose for legacy requests on this connection.
    private var legacyVersion: String?
    private var running: [JSONValue: Task<Void, Never>] = [:]

    /// - Parameter send: writes one message to the client; the transport keeps the messages whole and in order.
    public init(
        toolbox: any MCPToolbox,
        name: String,
        version: String,
        instructions: String,
        send: @escaping @Sendable (JSONValue) async -> Void
    ) {
        self.toolbox = toolbox
        serverInfo = ["name": .string(name), "version": .string(version)]
        self.instructions = instructions
        self.send = send
    }

    /// Handles one message from the client. Requests run in their own task, so a slow tool call does not hold up
    /// the next message.
    public func receive(_ data: Data) async {
        let message: JSONRPCMessage
        do {
            message = try JSONRPCMessage(parsing: data)
        } catch {
            await send(JSONRPCMessage.error(error, id: nil))
            return
        }
        guard let method = message.method else { return }  // Clients do not answer requests; ignore responses.
        guard let id = message.id else {
            notify(method, params: message.params)
            return
        }
        running[id] = Task {
            let response: JSONValue
            do {
                response = JSONRPCMessage.result(try await self.respond(to: method, params: message.params), id: id)
            } catch let error as JSONRPCError {
                response = JSONRPCMessage.error(error, id: id)
            } catch {
                response = JSONRPCMessage.error(
                    JSONRPCError(code: JSONRPCError.internalError, message: String(describing: error)), id: id)
            }
            // A cancelled request gets no response.
            if !Task.isCancelled {
                await self.send(response)
            }
            self.finished(id)
        }
    }

    private func finished(_ id: JSONValue) {
        running[id] = nil
    }

    /// Waits for the requests still running, so that a client that closes its end after its last request still
    /// gets every response.
    public func finish() async {
        while let task = running.values.first {
            await task.value
        }
    }

    private func notify(_ method: String, params: JSONValue?) {
        if method == "notifications/cancelled", let id = params?["requestId"] {
            running.removeValue(forKey: id)?.cancel()
        }
        // notifications/initialized and others need no action.
    }

    private func respond(to method: String, params: JSONValue?) async throws -> JSONValue {
        if method == "initialize" {
            return initialize(params)
        }
        let version: String
        let meta = params?["_meta"]
        if meta?[Self.protocolVersionKey] != nil || meta?[Self.clientCapabilitiesKey] != nil {
            // A modern request: both fields are required, and their absence makes it malformed.
            guard let requested = meta?[Self.protocolVersionKey]?.stringValue,
                meta?[Self.clientCapabilitiesKey]?.objectValue != nil
            else {
                throw JSONRPCError(
                    code: JSONRPCError.invalidParams,
                    message: "_meta needs \(Self.protocolVersionKey) and \(Self.clientCapabilitiesKey).")
            }
            guard Self.modernVersions.contains(requested) || Self.legacyVersions.contains(requested) else {
                throw JSONRPCError(
                    code: JSONRPCError.unsupportedProtocolVersion,
                    message: "Unsupported protocol version",
                    data: [
                        "supported": .array((Self.modernVersions + Self.legacyVersions).map(JSONValue.string)),
                        "requested": .string(requested),
                    ]
                )
            }
            version = requested
        } else if let legacyVersion {
            version = legacyVersion
        } else if method == "server/discover" {
            version = Self.modernVersions[0]
        } else {
            throw JSONRPCError(
                code: JSONRPCError.invalidParams,
                message:
                    "The request names no protocol version. Send \(Self.protocolVersionKey) in _meta (2026-07-28), "
                    + "or initialize first (\(Self.legacyVersions.joined(separator: ", ")))."
            )
        }
        let isModern = Self.modernVersions.contains(version)
        Self.logger.info("\(method, privacy: .public) (\(version, privacy: .public))")

        var result: JSONValue
        switch method {
        case "server/discover":
            result = [
                "supportedVersions": .array((Self.modernVersions + Self.legacyVersions).map(JSONValue.string)),
                "capabilities": ["tools": ["listChanged": false]],
                "instructions": .string(instructions),
                "ttlMs": 0, "cacheScope": "public",
            ]
        case "ping" where !isModern:
            result = [:]
        case "tools/list":
            result = ["tools": .array(toolbox.tools.map(\.json))]
            if isModern {
                result = result.merging(["ttlMs": 0, "cacheScope": "public"])
            }
        case "tools/call":
            guard let name = params?["name"]?.stringValue, toolbox.tools.contains(where: { $0.name == name }) else {
                throw JSONRPCError(
                    code: JSONRPCError.invalidParams,
                    message: "Unknown tool \(params?["name"]?.stringValue ?? "(none)").")
            }
            result = await toolbox.call(name, arguments: params?["arguments"]?.objectValue ?? [:]).json
        default:
            throw JSONRPCError(code: JSONRPCError.methodNotFound, message: "\(method) is not supported.")
        }
        // Modern results say what kind of result they are; all of these are final.
        return isModern
            ? result.merging(["resultType": "complete", "_meta": [Self.serverInfoKey: serverInfo]]) : result
    }

    /// Answers a legacy client's handshake with the version it asked for, or the newest legacy version.
    private func initialize(_ params: JSONValue?) -> JSONValue {
        let requested = params?["protocolVersion"]?.stringValue ?? ""
        let version = Self.legacyVersions.contains(requested) ? requested : Self.legacyVersions[0]
        legacyVersion = version
        let client = params?["clientInfo"]?["name"]?.stringValue ?? "unknown"
        Self.logger.info(
            "initialize from \(client, privacy: .public): asked \(requested, privacy: .public), using \(version, privacy: .public)"
        )
        return [
            "protocolVersion": .string(version),
            "capabilities": ["tools": ["listChanged": false]],
            "serverInfo": serverInfo,
            "instructions": .string(instructions),
        ]
    }
}

extension JSONValue {
    /// The object with `other`'s members added.
    func merging(_ other: JSONValue) -> JSONValue {
        guard case .object(var members) = self, case .object(let added) = other else { return self }
        members.merge(added) { _, new in new }
        return .object(members)
    }
}
