import Foundation

// Hand-written Codable the probe cannot read: its schema, and a value to stand in where it is decoded (ADR-0130).
public protocol SchemaDescribed: Decodable {
    static func schema(in types: TypeSchema) throws -> JSONSchema
    static var schemaPlaceholder: Self { get }
}
