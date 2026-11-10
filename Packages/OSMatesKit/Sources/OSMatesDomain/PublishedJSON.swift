import Foundation

// What reads the API's JSON back into these types: HostText from its one string, an explanation from what both
// surfaces' error objects hold alike, its code, kind and message (ADR-0169).
public enum PublishedJSON {
    public static let readKey: CodingUserInfoKey = {
        guard let key = CodingUserInfoKey(rawValue: "com.osmates.publishedJSON") else {
            preconditionFailure("CodingUserInfoKey takes any string")
        }
        return key
    }()

    public static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        decoder.userInfo[readKey] = true
        return decoder
    }

    static func reads(_ decoder: any Decoder) -> Bool {
        decoder.userInfo[readKey] != nil
    }
}
