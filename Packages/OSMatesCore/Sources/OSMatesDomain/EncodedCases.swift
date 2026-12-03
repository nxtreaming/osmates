import Foundation

// Case names as Codable writes them; an exhaustive switch makes each new case listed (ADR-0130).
public protocol EncodedCases {
    associatedtype EncodedCase: RawRepresentable, CaseIterable, Hashable, Sendable where EncodedCase.RawValue == String

    var encodedCase: EncodedCase { get }
}

// A key named at run time: a case's name, or a label of its values.
public struct CaseKey: CodingKey, Hashable, Sendable {
    public var stringValue: String
    public var intValue: Int? { nil }

    public init(_ name: String) {
        stringValue = name
    }

    public init?(stringValue: String) {
        self.stringValue = stringValue
    }

    public init?(intValue: Int) {
        nil
    }
}

// An enum that mixes cases with and without values, as the API writes it (ADR-0169): a case without values is its
// name, as a raw enum's case is; a case with values is an object whose one key, the name, holds them by label.
public struct CaseDecoder<Case: RawRepresentable & CaseIterable> where Case.RawValue == String {
    public let name: Case
    private let values: KeyedDecodingContainer<CaseKey>?
    private let codingPath: [any CodingKey]

    public init(_ decoder: any Decoder) throws {
        codingPath = decoder.codingPath
        if let container = try? decoder.container(keyedBy: CaseKey.self), let key = container.allKeys.first {
            guard container.allKeys.count == 1, let name = Case(rawValue: key.stringValue) else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(
                        codingPath: decoder.codingPath, debugDescription: "Expected one key, a case's name."))
            }
            self.name = name
            values = try container.nestedContainer(keyedBy: CaseKey.self, forKey: key)
            return
        }
        let text = try decoder.singleValueContainer().decode(String.self)
        guard let name = Case(rawValue: text) else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "\(text) names no case."))
        }
        self.name = name
        values = nil
    }

    // The case of a name alone has no values; a case with values never comes as its name alone.
    private func container() throws -> KeyedDecodingContainer<CaseKey> {
        guard let values else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: codingPath, debugDescription: "\(name.rawValue) has values, so it is an object."))
        }
        return values
    }

    public func value<T: Decodable>(_ label: String) throws -> T {
        try container().decode(T.self, forKey: CaseKey(label))
    }

    public func optional<T: Decodable>(_ label: String) throws -> T? {
        try container().decodeIfPresent(T.self, forKey: CaseKey(label))
    }
}

public enum CaseEncoder {
    public static func name(_ name: some RawRepresentable<String>, to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(name.rawValue)
    }

    public static func values(_ name: some RawRepresentable<String>, to encoder: any Encoder) -> Values {
        var container = encoder.container(keyedBy: CaseKey.self)
        return Values(container: container.nestedContainer(keyedBy: CaseKey.self, forKey: CaseKey(name.rawValue)))
    }

    public struct Values {
        var container: KeyedEncodingContainer<CaseKey>

        public mutating func encode(_ value: some Encodable, _ label: String) throws {
            try container.encode(value, forKey: CaseKey(label))
        }

        public mutating func encodeIfPresent(_ value: (some Encodable)?, _ label: String) throws {
            try container.encodeIfPresent(value, forKey: CaseKey(label))
        }
    }
}
