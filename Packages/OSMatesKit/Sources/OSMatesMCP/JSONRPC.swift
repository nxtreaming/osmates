import Foundation

// A JSON-RPC 2.0 message as MCP uses it: one object per message, never a batch.
struct JSONRPCMessage: Sendable {
    // Present on requests and responses; absent on notifications.
    var id: JSONValue?
    // Present on requests and notifications.
    var method: String?
    var params: JSONValue?

    init(parsing data: Data) throws(JSONRPCError) {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            throw JSONRPCError(code: JSONRPCError.parseError, message: "The message is not valid JSON.")
        }
        guard let members = value.objectValue, members["jsonrpc"] == "2.0" else {
            throw JSONRPCError(code: JSONRPCError.invalidRequest, message: "Expected one JSON-RPC 2.0 object.")
        }
        id = members["id"]
        if let id, id.stringValue == nil, id.intValue == nil {
            throw JSONRPCError(
                code: JSONRPCError.invalidRequest, message: "A request id must be a string or an integer.")
        }
        method = members["method"]?.stringValue
        params = members["params"]
    }

    var isNotification: Bool { id == nil && method != nil }

    static func result(_ result: JSONValue, id: JSONValue) -> JSONValue {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    static func error(_ error: JSONRPCError, id: JSONValue?) -> JSONValue {
        var body: [String: JSONValue] = ["code": .number(Double(error.code)), "message": .string(error.message)]
        if let data = error.data {
            body["data"] = data
        }
        return ["jsonrpc": "2.0", "id": id ?? .null, "error": .object(body)]
    }
}

// A JSON-RPC error response, with the codes JSON-RPC and MCP define.
struct JSONRPCError: Error, Sendable {
    static let parseError = -32700
    static let invalidRequest = -32600
    static let methodNotFound = -32601
    static let invalidParams = -32602
    static let internalError = -32603
    // MCP 2026-07-28: the request needs a capability the client did not declare, such as the tasks extension.
    static let missingCapability = -32021
    // MCP 2026-07-28: the request's protocol version is not supported.
    static let unsupportedProtocolVersion = -32022
    // MCP 2025-11-25: the request waits for a URL the person opens.
    static let urlElicitationRequired = -32042

    var code: Int
    var message: String
    var data: JSONValue?
}
