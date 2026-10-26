import Foundation
import OSMatesApplication
import OSMatesContracts
import XPC

// The wire format of ADR-0007: an XPC dictionary holding the contract version, a binary property list of a `Codable`
// body, and an optional XPC object that cannot be encoded as a value.
enum MessageEnvelope {
    static let versionKey = "version"
    static let bodyKey = "body"
    static let attachmentKey = "attachment"

    static func encode(_ body: some Encodable, attachment: xpc_object_t? = nil) throws -> XPCDictionary {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(body)

        var dictionary = XPCDictionary()
        dictionary[versionKey] = Int64(DaemonContract.version)
        dictionary[bodyKey] = data.withUnsafeBytes { buffer in xpc_data_create(buffer.baseAddress, buffer.count) }
        if let attachment {
            dictionary[attachmentKey] = attachment
        }
        return dictionary
    }

    static func decode<Body: Decodable>(
        _ type: Body.Type,
        from dictionary: XPCDictionary
    ) throws -> (body: Body, attachment: xpc_object_t?) {
        let version: Int64? = dictionary[versionKey]
        guard version == Int64(DaemonContract.version) else {
            throw XPCTransportError.incompatibleVersion(version.map(Int.init))
        }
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
