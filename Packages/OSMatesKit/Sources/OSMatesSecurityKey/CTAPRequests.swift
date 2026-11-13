import Foundation

// The members of the commands' parameters: a missing one is CTAP2_ERR_MISSING_PARAMETER and one of the wrong type
// CTAP2_ERR_CBOR_UNEXPECTED_TYPE (CTAP 2.1, 8); keys the key does not know are ignored.
enum CTAPRequest {
    static func required(_ value: CBOR?) throws(CTAPStatus) -> CBOR {
        guard let value else { throw .missingParameter }
        return value
    }

    static func bytes(_ value: CBOR?) throws(CTAPStatus) -> Data? {
        guard let value else { return nil }
        guard let bytes = value.bytes else { throw .cborUnexpectedType }
        return bytes
    }

    static func text(_ value: CBOR?) throws(CTAPStatus) -> String? {
        guard let value else { return nil }
        guard let text = value.text else { throw .cborUnexpectedType }
        return text
    }

    static func unsigned(_ value: CBOR?) throws(CTAPStatus) -> UInt64? {
        guard let value else { return nil }
        guard let number = value.unsigned else { throw .cborUnexpectedType }
        return number
    }

    static func map(_ value: CBOR?) throws(CTAPStatus) -> CBORMap? {
        guard let value else { return nil }
        guard let map = value.map else { throw .cborUnexpectedType }
        return map
    }

    static func array(_ value: CBOR?) throws(CTAPStatus) -> [CBOR]? {
        guard let value else { return nil }
        guard let array = value.array else { throw .cborUnexpectedType }
        return array
    }

    // clientDataHash, which WebAuthn makes with SHA-256.
    static func clientDataHash(_ value: CBOR?) throws(CTAPStatus) -> Data {
        guard let hash = try bytes(try required(value)) else { throw .missingParameter }
        guard hash.count == 32 else { throw .invalidLength }
        return hash
    }

    // An RP ID, which a site's domain is.
    static func site(_ value: CBOR?) throws(CTAPStatus) -> String {
        guard let site = try text(try required(value)) else { throw .missingParameter }
        guard !site.isEmpty, site.utf8.count <= SecurityKeyAuthenticator.largestSite else { throw .invalidLength }
        return site
    }

    struct Party {
        var id: String
        var name: String?
    }

    // PublicKeyCredentialRpEntity; its icon, which WebAuthn dropped, is ignored (6.1).
    static func party(_ value: CBOR?) throws(CTAPStatus) -> Party {
        guard let map = try map(try required(value)) else { throw .missingParameter }
        return Party(id: try site(map["id"]), name: try text(map["name"]).map(shortened))
    }

    struct User: Hashable {
        var id: Data
        var name: String?
        var displayName: String?
    }

    // PublicKeyCredentialUserEntity: an ID of 64 bytes at most, as WebAuthn's user handle.
    static func user(_ value: CBOR?) throws(CTAPStatus) -> User {
        guard let map = try map(try required(value)) else { throw .missingParameter }
        guard let id = try bytes(try required(map["id"])) else { throw .missingParameter }
        guard id.count <= SecurityKeyAuthenticator.largestUserID else { throw .invalidLength }
        return User(
            id: id, name: try text(map["name"]).map(shortened), displayName: try text(map["displayName"]).map(shortened)
        )
    }

    // PublicKeyCredentialDescriptors; only public-key ones can name a credential of the key.
    static func descriptors(_ value: CBOR?) throws(CTAPStatus) -> [Data]? {
        guard let items = try array(value) else { return nil }
        guard items.count <= SecurityKeyAuthenticator.listLimit else { throw .limitExceeded }
        var ids: [Data] = []
        for item in items {
            guard let descriptor = item.map else { throw .cborUnexpectedType }
            guard let type = descriptor["type"], let id = descriptor["id"] else { throw .missingParameter }
            guard let kind = type.text, let bytes = id.bytes else { throw .cborUnexpectedType }
            if let transports = descriptor["transports"], transports.array == nil { throw .cborUnexpectedType }
            if kind == "public-key" {
                ids.append(bytes)
            }
        }
        return ids
    }

    // pubKeyCredParams: every element is checked, and ES256 chosen if one names it (6.1.2 step 3).
    static func choosesES256(_ value: CBOR?) throws(CTAPStatus) -> Bool {
        guard let items = try array(try required(value)) else { throw .missingParameter }
        var chosen = false
        for item in items {
            guard let parameters = item.map else { throw .cborUnexpectedType }
            guard let type = parameters["type"], let algorithm = parameters["alg"] else { throw .invalidCBOR }
            guard let kind = type.text, let number = algorithm.integer else { throw .cborUnexpectedType }
            if kind == "public-key", number == COSE.es256 {
                chosen = true
            }
        }
        return chosen
    }

    struct Options {
        var rk: Bool?
        var up: Bool?
        var uv: Bool?
    }

    static func options(_ value: CBOR?) throws(CTAPStatus) -> Options {
        guard let map = try map(value) else { return Options() }
        func flag(_ key: String) throws(CTAPStatus) -> Bool? {
            guard let value = map[key] else { return nil }
            guard let flag = value.bool else { throw .cborUnexpectedType }
            return flag
        }
        return Options(rk: try flag("rk"), up: try flag("up"), uv: try flag("uv"))
    }

    // pinUvAuthProtocol, which a pinUvAuthParam needs (6.1.2 step 2).
    static func pinProtocol(_ value: CBOR?, for parameter: Data?) throws(CTAPStatus) -> PinUvAuthProtocol? {
        guard parameter != nil else { return nil }
        guard let number = try unsigned(value) else { throw .missingParameter }
        guard let kind = PinUvAuthProtocol(rawValue: Int(clamping: number)) else { throw .invalidParameter }
        return kind
    }

    // UTF-8 of `largestName` bytes at most, cut at a character.
    static func shortened(_ text: String) -> String {
        guard text.utf8.count > SecurityKeyAuthenticator.largestName else { return text }
        var result = ""
        for character in text {
            guard result.utf8.count + character.utf8.count <= SecurityKeyAuthenticator.largestName else { break }
            result.append(character)
        }
        return result
    }
}
