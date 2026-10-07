import Foundation
import OSMatesContracts
import XPC

/// The wire format of ADR-0007: an XPC dictionary holding the contract version, a binary property list of a
/// `Codable` body, and an optional XPC object that cannot be encoded as a value.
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
}
