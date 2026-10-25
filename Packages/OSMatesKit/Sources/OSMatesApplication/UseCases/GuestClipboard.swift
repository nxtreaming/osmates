import Foundation
import OSMatesDomain

// The agent in a worker, or a few hops away through osmatesd (ADR-0045). Text has the Mac's line ends here.
public protocol GuestClipboard: Sendable {
    func state() async throws -> GuestClipboardState
    // A whole part of the sequence `state` names.
    func read(_ part: ClipboardPart, of state: GuestClipboardState) async throws -> ClipboardContent
    // Returns the clipboard's new sequence.
    func set(_ content: ClipboardContent, origin: ClipboardOrigin, concealed: Bool) async throws -> UInt64
    // A program as the user at the screen, as the agent's archive for the clipboard's files runs.
    func startOnDesktop(_ arguments: [String], takesInput: Bool) async throws -> any GuestProcessChannel
}

// In a worker, over its connection to the guest's agent, which gets text with the guest's line ends.
public struct AgentGuestClipboard: GuestClipboard {
    public let agent: any GuestAgent
    public let system: GuestOperatingSystem?

    public init(agent: any GuestAgent, system: GuestOperatingSystem?) {
        self.agent = agent
        self.system = system
    }

    public func watch(after sequence: UInt64?, waiting wait: Duration) async throws -> GuestClipboardState {
        try await agent.watchClipboard(after: sequence, waiting: wait)
    }

    public func state() async throws -> GuestClipboardState {
        try await watch(after: nil, waiting: .zero)
    }

    public func read(_ part: ClipboardPart, of state: GuestClipboardState) async throws -> ClipboardContent {
        var content = try await agent.readClipboard(part, of: state)
        content.text = content.text.map { ClipboardText.forMac($0, system: system) }
        return content
    }

    public func set(_ content: ClipboardContent, origin: ClipboardOrigin, concealed: Bool) async throws -> UInt64 {
        var content = content
        content.text = content.text.map { ClipboardText.forGuest($0, system: system) }
        return try await agent.setClipboard(content, origin: origin, concealed: concealed)
    }

    public func startOnDesktop(_ arguments: [String], takesInput: Bool) async throws -> any GuestProcessChannel {
        let started = try await agent.startProcess(
            GuestProcessRequest(arguments, takesInput: takesInput, runsOnDesktop: true),
            id: GuestProcessID.makeProcess(), again: false)
        return AgentProcessChannel(agent: agent, process: started.process)
    }
}

// In osmatesd and its clients, through the machine's worker, which withholds what came from the Mac or is concealed.
public struct ServiceGuestClipboard: GuestClipboard {
    public let service: any VirtualMachineService
    public let machine: VirtualMachineID
    // For messages.
    public let name: String

    public init(service: any VirtualMachineService, machine: VirtualMachineID, name: String? = nil) {
        self.service = service
        self.machine = machine
        self.name = name ?? machine.description
    }

    public func state() async throws -> GuestClipboardState {
        try await service.clipboardState(in: machine)
    }

    public func read(_ part: ClipboardPart, of state: GuestClipboardState) async throws -> ClipboardContent {
        try await read(part, of: state, limit: .max)
    }

    // At most `limit` bytes of the part, which for text is its start, up to the character the limit cut.
    public func read(_ part: ClipboardPart, of state: GuestClipboardState, limit: Int) async throws
        -> ClipboardContent
    {
        var data = try await service.readClipboard(part, of: state, in: machine, limit: limit)
        if part == .text, data.count == limit {
            data = ClipboardEncoding.wholeCharacters(of: data)
        }
        return try ClipboardEncoding.content(of: part, from: data)
    }

    public func set(_ content: ClipboardContent, origin: ClipboardOrigin, concealed: Bool) async throws -> UInt64 {
        try await service.setClipboard(content, origin: origin, concealed: concealed, in: machine)
    }

    // The archive helper is followed through a silent agent (ADR-0071).
    public func startOnDesktop(_ arguments: [String], takesInput: Bool) async throws -> any GuestProcessChannel {
        try await service.startFollowing(
            GuestProcessRequest(arguments, takesInput: takesInput, runsOnDesktop: true), in: machine, machine: name)
    }
}

// A part as osmatesd moves it: UTF-8 text, a PNG, or paths one a line.
public enum ClipboardEncoding {
    public static func data(of part: ClipboardPart, in content: ClipboardContent) -> Data? {
        switch part {
        case .text: content.text.map { Data($0.utf8) }
        case .image: content.image?.png
        case .files: content.files.map { Data($0.joined(separator: "\n").utf8) }
        }
    }

    // Without the start of a character at the end of UTF-8 that was cut.
    public static func wholeCharacters(of data: Data) -> Data {
        for back in stride(from: 1, through: min(3, data.count), by: 1) {
            let byte = data[data.endIndex - back]
            guard byte & 0xC0 == 0x80 else {
                let length = byte >= 0xF0 ? 4 : byte >= 0xE0 ? 3 : byte >= 0xC0 ? 2 : 1
                return length > back ? data.prefix(data.count - back) : data
            }
        }
        return data
    }

    public static func content(of part: ClipboardPart, from data: Data) throws -> ClipboardContent {
        switch part {
        case .text:
            guard let text = String(data: data, encoding: .utf8) else { throw ClipboardError.malformed("not UTF-8") }
            return ClipboardContent(text: text)
        case .image:
            return ClipboardContent(image: try ClipboardImage(png: data))
        case .files:
            guard let list = String(data: data, encoding: .utf8) else { throw ClipboardError.malformed("not UTF-8") }
            return ClipboardContent(
                files: list.split(separator: "\n", omittingEmptySubsequences: true).map(String.init))
        }
    }
}
