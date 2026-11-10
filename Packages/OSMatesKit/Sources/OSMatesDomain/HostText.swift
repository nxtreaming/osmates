import Foundation

// OSMates' words with the guest's kept apart, so each surface marks them its way (ADR-0102).
public struct HostText: Hashable, Sendable, CustomStringConvertible, ExpressibleByStringInterpolation {
    public enum Piece: Hashable, Sendable {
        case host(String)
        case guest(String)
    }

    public private(set) var pieces: [Piece] = []

    public init() {}

    public init(host text: String) {
        append(.host(text))
    }

    public init(guest text: String) {
        append(.guest(text))
    }

    public init(stringLiteral value: String) {
        self.init(host: value)
    }

    public init(stringInterpolation: StringInterpolation) {
        self = stringInterpolation.text
    }

    public var quotesGuest: Bool {
        pieces.contains { if case .guest = $0 { true } else { false } }
    }

    public var isEmpty: Bool {
        pieces.isEmpty
    }

    public mutating func append(_ piece: Piece) {
        switch (pieces.last, piece) {
        case (_, .host("")):
            break
        case (.host(let last)?, .host(let next)):
            pieces[pieces.count - 1] = .host(last + next)
        case (.guest(let last)?, .guest(let next)):
            pieces[pieces.count - 1] = .guest(last + next)
        default:
            pieces.append(piece)
        }
    }

    public mutating func append(_ other: HostText) {
        for piece in other.pieces {
            append(piece)
        }
    }

    public static func + (lhs: HostText, rhs: HostText) -> HostText {
        var text = lhs
        text.append(rhs)
        return text
    }

    public static func += (lhs: inout HostText, rhs: HostText) {
        lhs.append(rhs)
    }

    public func rendered(guest: (String) -> String) -> String {
        pieces.map { piece in
            switch piece {
            case .host(let text): text
            case .guest(let text): guest(text)
            }
        }.joined()
    }

    public var description: String {
        rendered(guest: GuestText.inlineEscaped)
    }

    public struct StringInterpolation: StringInterpolationProtocol {
        var text = HostText()

        public init(literalCapacity: Int, interpolationCount: Int) {}

        public mutating func appendLiteral(_ literal: String) {
            text.append(.host(literal))
        }

        public mutating func appendInterpolation(host value: String) {
            text.append(.host(value))
        }

        public mutating func appendInterpolation(guest value: String) {
            text.append(.guest(value))
        }

        public mutating func appendInterpolation<T: HostTextConvertible>(_ value: T) {
            text.append(value.text)
        }

        public mutating func appendInterpolation<T: BinaryInteger>(_ value: T) {
            text.append(.host(String(value)))
        }

        // Every string says whose words it holds.
        @available(*, unavailable, message: "say \\(host:) or \\(guest:)")
        public mutating func appendInterpolation(_ value: String) {}

        @available(*, unavailable, message: "say \\(host:) or \\(guest:)")
        public mutating func appendInterpolation(_ value: Substring) {}

        @available(*, unavailable, message: "say \\(host:) or \\(guest:)")
        public mutating func appendInterpolation(_ value: String?) {}
    }
}

// A value whose text may hold the guest's words, which it keeps as guest pieces.
public protocol HostTextConvertible {
    var text: HostText { get }
}

extension HostText: HostTextConvertible {
    public var text: HostText { self }
}

extension Sequence where Element == HostText {
    public func joined(separator: String) -> HostText {
        var result = HostText()
        for (index, text) in enumerated() {
            if index > 0 { result.append(.host(separator)) }
            result.append(text)
        }
        return result
    }
}

// An array of one-key objects, {"host": ...} or {"guest": ...}, as osmatesd sends it; in the API's JSON, one string with
// the guest's words marked for agents or escaped for the command line (ADR-0102, ADR-0169).
extension HostText: Codable {
    public enum Form: Sendable {
        case marked, escaped
    }

    public static let formKey: CodingUserInfoKey = {
        guard let key = CodingUserInfoKey(rawValue: "com.osmates.hostText") else {
            preconditionFailure("CodingUserInfoKey takes any string")
        }
        return key
    }()

    private enum Side: String, CodingKey {
        case host, guest
    }

    // The API's one string reads back as OSMates' words, the guest's already escaped or marked in it.
    public init(from decoder: any Decoder) throws {
        if PublishedJSON.reads(decoder) {
            self.init(host: try decoder.singleValueContainer().decode(String.self))
            return
        }
        var text = HostText()
        var list = try decoder.unkeyedContainer()
        while !list.isAtEnd {
            let piece = try list.nestedContainer(keyedBy: Side.self)
            if let host = try piece.decodeIfPresent(String.self, forKey: .host) {
                text.append(.host(host))
            } else {
                text.append(.guest(try piece.decode(String.self, forKey: .guest)))
            }
        }
        self = text
    }

    public func encode(to encoder: any Encoder) throws {
        if let form = encoder.userInfo[Self.formKey] as? Form {
            var single = encoder.singleValueContainer()
            switch form {
            case .marked: try single.encode(rendered(guest: { GuestMarkup.inline($0) }))
            case .escaped: try single.encode(description)
            }
            return
        }
        var list = encoder.unkeyedContainer()
        for piece in pieces {
            var side = list.nestedContainer(keyedBy: Side.self)
            switch piece {
            case .host(let text): try side.encode(text, forKey: .host)
            case .guest(let text): try side.encode(text, forKey: .guest)
            }
        }
    }
}

// Host-made values a sentence names as they are.
extension VirtualMachineID: HostTextConvertible {
    public var text: HostText { HostText(host: description) }
}

extension JobID: HostTextConvertible {
    public var text: HostText { HostText(host: description) }
}

// Errors OSMates makes when it checks what the person or an agent asked for: its own words, never the guest's.
public protocol HostError: Error, CustomStringConvertible, HostTextConvertible {}

extension HostError {
    public var text: HostText { HostText(host: description) }
}

extension InputError: HostError {}
extension GuestRequestError: HostError {}
extension SnapshotError: HostError {}
extension PortForwardError: HostError {}
extension SharedFolderError: HostError {}
extension DisplayError: HostError {}
extension MachineConfigurationError: HostError {}
extension NetworkSpecError: HostError {}
extension ProcessorModelError: HostError {}
extension ResourceLimitsError: HostError {}
extension ShortcutProfileError: HostError {}
extension SnapshotPolicyError: HostError {}
extension LeaseError: HostError {}
extension AgentAccessError: HostError {}
extension AgentOperationError: HostError {}
extension VirtualMachineSpecError: HostError {}
// The one guest value a clipboard error quotes, the staging folder, reaches an agent only in a protocol violation,
// which is marked whole.
extension ClipboardError: HostError {}
