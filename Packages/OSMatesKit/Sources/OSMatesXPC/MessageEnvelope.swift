import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import XPC

// The wire format of ADR-0007 and ADR-0093; two builds share only the bootstrap, so a message is peeked at first.
enum MessageEnvelope {
    static let bodyKey = "body"
    static let attachmentKey = "attachment"
    // The sender's process, and inside an agent's MCP request the tool or method and the request's id, which osmatesd
    // records as reported (ADR-0098 point 13).
    static let processKey = "process"
    static let toolKey = "tool"
    // Where in the app the request came from, which osmatesd takes from the app alone (ADR-0180).
    static let originKey = "origin"
    // The trail seq of the request osmatesd serves while it asks a worker; trajectory inputs name it.
    static let seqKey = "seq"

    enum Kind: Equatable {
        // Read whatever its build, as BootstrapMessages has it.
        case bootstrap(String)
        // Of another build, named; its body is not read.
        case otherBuild(String)
        case ours
    }

    static func encode(
        _ body: some Encodable, attachment: xpc_object_t? = nil, build: String, process: Int32? = nil,
        tool: AuditToolCall? = nil, origin: AuditOrigin? = nil, seq: UInt64? = nil
    ) throws -> XPCDictionary {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(body)

        var dictionary = XPCDictionary()
        dictionary[UpdateBootstrap.buildKey] = build
        dictionary[bodyKey] = data.withUnsafeBytes { buffer in xpc_data_create(buffer.baseAddress, buffer.count) }
        if let attachment {
            dictionary[attachmentKey] = attachment
        }
        if let process {
            dictionary[processKey] = Int64(process)
        }
        if let tool {
            dictionary[toolKey] = tool.name + "#" + tool.call
        }
        if let origin {
            dictionary[originKey] = origin.rawValue
        }
        if let seq = seq.flatMap({ Int64(exactly: $0) }) {
            dictionary[seqKey] = seq
        }
        return dictionary
    }

    // A request names its process, an agent's MCP tool call and the app's App Intent origin.
    static func request(_ body: some Encodable, attachment: xpc_object_t? = nil, build: String) throws
        -> XPCDictionary
    {
        try encode(
            body, attachment: attachment, build: build, process: getpid(), tool: AuditContext.tool,
            origin: AuditContext.origin, seq: AuditContext.ticket?.seq)
    }

    static func seq(of dictionary: XPCDictionary) -> UInt64? {
        let seq: Int64? = dictionary[seqKey]
        return seq.flatMap { UInt64(exactly: $0) }
    }

    // A value this build does not know is dropped.
    static func origin(of dictionary: XPCDictionary) -> AuditOrigin? {
        let text: String? = dictionary[originKey]
        return text.flatMap(AuditOrigin.init(rawValue:))
    }

    // A name never holds `#`; a value out of bounds is dropped.
    static func tool(of dictionary: XPCDictionary) -> AuditToolCall? {
        guard let text: String = dictionary[toolKey], text.utf8.count <= 2 * AuditToolCall.maximumLength + 1,
            let mark = text.firstIndex(of: "#")
        else { return nil }
        return AuditToolCall(name: String(text[..<mark]), call: String(text[text.index(after: mark)...]))
    }

    static func process(of dictionary: XPCDictionary) -> Int32? {
        let process: Int64? = dictionary[processKey]
        return process.flatMap { Int32(exactly: $0) }.flatMap { $0 > 0 ? $0 : nil }
    }

    static func peek(_ dictionary: XPCDictionary, build: String) -> Kind {
        if let name = BootstrapMessages.name(of: dictionary) {
            return .bootstrap(name)
        }
        let sender: String? = dictionary[UpdateBootstrap.buildKey]
        // Two processes replaced before they read their build are no one build.
        guard let sender, sender == build, sender != AppBuild.replacedSignature else {
            return .otherBuild(sender ?? "")
        }
        return .ours
    }

    static func decode<Body: Decodable>(
        _ type: Body.Type,
        from dictionary: XPCDictionary
    ) throws -> (body: Body, attachment: xpc_object_t?) {
        guard let object: xpc_object_t = dictionary[bodyKey], xpc_get_type(object) == XPC_TYPE_DATA else {
            throw XPCTransportError.malformedMessage("the message has no body")
        }
        let data = xpc_data_get_bytes_ptr(object).map { Data(bytes: $0, count: xpc_data_get_length(object)) } ?? Data()
        do {
            return (try PropertyListDecoder().decode(Body.self, from: data), dictionary[attachmentKey])
        } catch {
            throw XPCTransportError.malformedMessage("cannot decode \(Body.self): \(error)")
        }
    }

    // A handed file travels as a file descriptor, which XPC duplicates for the receiver as dup(2) would (ADR-0047).
    static func attachment(for file: HandedFile) throws -> xpc_object_t {
        guard let descriptor = xpc_fd_create(file.handle.fileDescriptor) else {
            throw XPCTransportError.malformedMessage("\(file.name) cannot be handed over")
        }
        return descriptor
    }

    // A stream to a guest travels in a reply as its socket's descriptor, which XPC duplicates (ADR-0084).
    static func attachment(for socket: FileHandle) throws -> xpc_object_t {
        guard let descriptor = xpc_fd_create(socket.fileDescriptor) else {
            throw XPCTransportError.malformedMessage("the stream's socket cannot be handed over")
        }
        return descriptor
    }

    static func socket(from attachment: xpc_object_t?) throws -> FileHandle {
        guard let attachment, xpc_get_type(attachment) == XPC_TYPE_FD else {
            throw XPCTransportError.malformedMessage("the reply carries no socket")
        }
        let descriptor = xpc_fd_dup(attachment)
        guard descriptor >= 0 else {
            throw XPCTransportError.malformedMessage("the reply's socket cannot be duplicated")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var status = stat()
        guard fstat(descriptor, &status) == 0, status.st_mode & S_IFMT == S_IFSOCK else {
            throw XPCTransportError.malformedMessage("the reply's descriptor is not a socket")
        }
        return handle
    }

    // Handed files travel as an array of descriptors in their entries' order (ADR-0117).
    static func attachment(for source: HandedSource) throws -> xpc_object_t {
        let array = xpc_array_create_empty()
        for file in source.files {
            xpc_array_append_value(array, try attachment(for: file))
        }
        return array
    }

    // An array of exactly the shape's descriptors, within the bounds both ends check.
    static func handedSource(from attachment: xpc_object_t?, shape: HandedSourceShape) throws -> HandedSource {
        guard shape.files.count <= ImportProblem.maximumFiles, shape.entries.count <= ImportProblem.maximumEntries
        else { throw XPCTransportError.malformedMessage("the request hands more files than osmatesd takes") }
        guard let attachment, xpc_get_type(attachment) == XPC_TYPE_ARRAY,
            xpc_array_get_count(attachment) == shape.files.count
        else { throw XPCTransportError.malformedMessage("the request's attachment is not its handed files") }
        var files: [HandedFile] = []
        for (index, name) in shape.files.enumerated() {
            guard let object = xpc_array_get_value(attachment, index) as xpc_object_t?,
                xpc_get_type(object) == XPC_TYPE_FD
            else { throw XPCTransportError.malformedMessage("the request's attachment is not its handed files") }
            files.append(try handedFile(from: object, name: name))
        }
        return HandedSource(folder: shape.folder, chosen: shape.chosen, entries: shape.entries, files: files)
    }

    // Any attachment but a file descriptor is refused.
    static func handedFile(from attachment: xpc_object_t?, name: String) throws -> HandedFile {
        guard let attachment else {
            throw XPCTransportError.malformedMessage("the request names \(name) but carries no file")
        }
        guard xpc_get_type(attachment) == XPC_TYPE_FD else {
            throw XPCTransportError.malformedMessage("the request's attachment is not a file descriptor")
        }
        let descriptor = xpc_fd_dup(attachment)
        guard descriptor >= 0 else {
            throw XPCTransportError.malformedMessage("the file descriptor of \(name) cannot be duplicated")
        }
        return HandedFile(handle: FileHandle(fileDescriptor: descriptor, closeOnDealloc: true), name: name)
    }
}
