import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import Synchronization
import Testing

struct EndpointFailure: Error, CustomStringConvertible {
    let description: String
}

// What a client reads of an answer: a JSON answer's message, or a stream's events, each with the answer's fields.
enum ReplyReading {
    static func stream(_ reply: HTTPReply) throws -> HTTPReplyStream {
        guard case .stream(let stream) = reply else {
            throw EndpointFailure(description: "an answer, not a stream: \(reply)")
        }
        return stream
    }

    static func answer(_ reply: HTTPReply) -> HTTPAnswer? {
        if case .answer(let answer) = reply { answer } else { nil }
    }

    // The message of a JSON answer, or of each SSE event of a body part.
    static func messages(in part: HTTPReplyStream.Part) -> [JSONValue] {
        switch part {
        case .answer(let answer):
            return [(try? JSONDecoder().decode(JSONValue.self, from: answer.body))].compactMap { $0 }
        case .begin:
            return []
        case .body(let data):
            return String(decoding: data, as: UTF8.self).split(separator: "\n").filter { $0.hasPrefix("data: ") }
                .compactMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.dropFirst(6).utf8)) }
        }
    }

    // The first response, a message without a method, and the fields its answer carried.
    static func response(_ reply: HTTPReply) async throws -> (JSONValue, [HTTPField]) {
        var fields: [HTTPField] = []
        for await part in try stream(reply).parts {
            switch part {
            case .answer(let answer): fields = answer.fields
            case .begin(let begun): fields = begun
            case .body: break
            }
            if let response = messages(in: part).first(where: { $0["method"] == nil }) {
                return (response, fields)
            }
        }
        throw EndpointFailure(description: "the answer ended without a response")
    }

    // Every part until the answer ends, nil when it is still open after `limit`.
    static func ended(_ stream: HTTPReplyStream, within limit: Duration = .seconds(5)) async
        -> [HTTPReplyStream.Part]?
    {
        await withTaskGroup(of: [HTTPReplyStream.Part]?.self) { group in
            group.addTask {
                var parts: [HTTPReplyStream.Part] = []
                for await part in stream.parts {
                    parts.append(part)
                }
                return Task.isCancelled ? nil : parts
            }
            group.addTask {
                try? await Task.sleep(for: limit)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }
}

// A call that waits until it is cancelled.
final class Slow: Sendable {
    private let state = Mutex((started: 0, cancelled: 0))

    func begin() {
        state.withLock { $0.started += 1 }
    }

    func end() {
        state.withLock { $0.cancelled += 1 }
    }

    var cancelledCalls: Int { state.withLock { $0.cancelled } }

    func started(_ count: Int = 1) async throws {
        try await wait { $0.started >= count }
    }

    func cancelled() async throws {
        try await wait { $0.cancelled >= 1 }
    }

    private func wait(_ condition: @escaping @Sendable ((started: Int, cancelled: Int)) -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !state.withLock({ condition($0) }) {
            guard ContinuousClock.now < deadline else { throw EndpointFailure(description: "timed out") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }
}

// The changes of resources a test announces, to every stream a listen or a subscription opened.
final class ResourceChanges: Sendable {
    private let continuations = Mutex<[AsyncStream<String>.Continuation]>([])

    func stream() -> AsyncStream<String> {
        let (stream, continuation) = AsyncStream.makeStream(of: String.self)
        continuations.withLock { $0.append(continuation) }
        return stream
    }

    func change(_ uri: String) {
        for continuation in continuations.withLock({ $0 }) {
            continuation.yield(uri)
        }
    }

    var listeners: Int { continuations.withLock { $0.count } }
}

// The harness's tools, with a slow call, progress before each result, or the changes a test announces.
struct ScriptedToolbox: MCPToolbox {
    let base: any MCPToolbox
    var slow: Slow?
    var progress = false
    var changes: ResourceChanges?

    var tools: [MCPTool] { base.tools }
    var resourceTemplates: [MCPResourceTemplate] { base.resourceTemplates }

    func call(_ name: String, arguments: [String: JSONValue], context: MCPCallContext) async -> MCPToolOutcome {
        if let slow {
            slow.begin()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
            }
            slow.end()
        }
        if progress {
            await context.progress?(1, 2, "half")
            await context.progress?(2, 2, "done")
        }
        return await base.call(name, arguments: arguments, context: context)
    }

    func task(_ id: String) async -> MCPTask? { await base.task(id) }
    func cancelTask(_ id: String) async -> MCPTask? { await base.cancelTask(id) }
    func tasks() async -> [MCPTask] { await base.tasks() }
    func resources() async -> [MCPResource] { await base.resources() }
    func readResource(_ uri: String) async throws -> [MCPResourceContents] { try await base.readResource(uri) }

    func changes(of uris: [String]) -> AsyncStream<String> {
        changes?.stream() ?? base.changes(of: uris)
    }

    func cacheScope(of result: MCPCacheable) -> MCPCacheScope { base.cacheScope(of: result) }
}
