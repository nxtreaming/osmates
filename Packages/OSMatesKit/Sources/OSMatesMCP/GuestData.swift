import Foundation
import OSMatesApplication
import OSMatesDomain

// The JSON form of GuestMarkup (ADR-0102).
enum GuestData {
    // MCP's JSON: HostText is one string with inline marks, an explanation MCP's error object (ADR-0169).
    static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.userInfo[HostText.formKey] = HostText.Form.marked
        encoder.userInfo[Explanation.formKey] = MCPRecovery.Form()
        return encoder
    }

    static func value(_ text: String) -> JSONValue {
        [GuestMarkup.key: .string(GuestMarkup.value(text))]
    }

    static func payload(_ payload: GuestMarkup.Payload) -> JSONValue {
        var members: [String: JSONValue] = [
            GuestMarkup.key: .string(payload.value), "bytes": .number(Double(payload.bytes)),
            "shown": .number(Double(payload.shown)),
        ]
        members["encoding"] = payload.encoding.map(JSONValue.string)
        return .object(members)
    }

    static func listing(_ items: [JSONValue]) -> JSONValue {
        [GuestMarkup.key: .array(items)]
    }

    static func text(_ text: HostText) -> String {
        text.rendered(guest: GuestMarkup.inline)
    }

    static func text(_ text: HostText, budget: inout GuestMarkup.Budget) -> String {
        text.rendered { GuestMarkup.inline($0, budget: &budget) }
    }

    // An error's text with the guest's words marked, within what every client shows of an error whole.
    static func text(of error: any Error) -> String {
        if let error = error as? ToolError {
            return bounded(HostText(host: error.message), limit: GuestMarkup.errorLimit)
        }
        return bounded(ServiceError.text(of: error), limit: GuestMarkup.errorLimit)
    }

    // At most `limit` characters, cut between pieces or inside OSMates' words, never inside a mark.
    static func bounded(_ text: HostText, limit: Int) -> String {
        var result = ""
        for piece in text.pieces {
            let next =
                switch piece {
                case .host(let words): words
                case .guest(let words): GuestMarkup.inline(words)
                }
            if result.count + next.count <= limit {
                result += next
                continue
            }
            let room = limit - result.count - GuestMarkup.ellipsis.count
            if case .host(let words) = piece, room > 0 {
                result += words.prefix(room) + GuestMarkup.ellipsis
            } else if case .guest = piece, room >= 2 * GuestMarkup.tag.count + 5 {
                result += "<\(GuestMarkup.tag)>\(GuestMarkup.ellipsis)</\(GuestMarkup.tag)>"
            }
            break
        }
        return result
    }

    // A value as JSON, with the guest's fields wrapped and HostText marked inline.
    static func json(_ value: some Encodable, marking paths: [GuestPath]) throws -> JSONValue {
        try JSONDecoder().decode(JSONValue.self, from: encoder().encode(value)).markingGuestData(at: paths)
    }

    static func json(_ info: MachineInfo) throws -> JSONValue {
        try json(info, marking: GuestFields.machineInfo)
    }

    static func json(_ guest: GuestInfo) throws -> JSONValue {
        try json(guest, marking: GuestFields.guestInfo)
    }

    static func json(_ readiness: GuestReadiness) throws -> JSONValue {
        try json(readiness, marking: GuestFields.readiness)
    }

    static func json(_ event: VirtualMachineEvent) throws -> JSONValue {
        try json(event, marking: GuestFields.event)
    }

    // Charges each guest value and inline mark of a result's JSON, in key order; one past the budget shows as "…". Marks
    // are found by scalars: a guest's combining mark after `>`, or a prefix before `<`, joins the tag in one character.
    static func bounded(_ json: JSONValue, budget: inout GuestMarkup.Budget) -> JSONValue {
        switch json {
        case .object(var members):
            if case .string(let value)? = members[GuestMarkup.key] {
                let charged = budget.charge(text: value.utf8.count, json: GuestMarkup.jsonSize(of: value))
                members[GuestMarkup.key] = .string(charged ? value : GuestMarkup.ellipsis)
                return .object(members)
            }
            for key in members.keys.sorted() {
                members[key] = bounded(members[key] ?? .null, budget: &budget)
            }
            return .object(members)
        case .array(let items):
            return .array(items.map { bounded($0, budget: &budget) })
        case .string(let text) where text.range(of: "<\(GuestMarkup.tag)>", options: .literal) != nil:
            return .string(boundedMarks(in: text, budget: &budget))
        default:
            return json
        }
    }

    private static func boundedMarks(in text: String, budget: inout GuestMarkup.Budget) -> String {
        let open = "<\(GuestMarkup.tag)>"
        let close = "</\(GuestMarkup.tag)>"
        var result = ""
        var rest = Substring(text)
        while let start = rest.range(of: open, options: .literal),
            let end = rest[start.upperBound...].range(of: close, options: .literal)
        {
            let inside = String(rest[start.upperBound..<end.lowerBound])
            let charged = budget.charge(text: inside.utf8.count, json: GuestMarkup.jsonSize(of: inside))
            result += rest[..<start.upperBound] + (charged ? inside : GuestMarkup.ellipsis) + close
            rest = rest[end.upperBound...]
        }
        return result + rest
    }
}

extension JSONValue {
    // Each string at one of `paths` becomes {"guestData": ...}, escaped and cut as an inline mark shows it.
    func markingGuestData(at paths: [GuestPath], path: [String] = []) -> JSONValue {
        switch self {
        case .string(let text) where GuestFields.isGuest(path, in: paths):
            GuestData.value(text)
        case .object(let members):
            .object(
                Dictionary(
                    uniqueKeysWithValues: members.map { key, value in
                        (key, value.markingGuestData(at: paths, path: path + [key]))
                    }))
        case .array(let items):
            .array(items.enumerated().map { $1.markingGuestData(at: paths, path: path + [String($0)]) })
        default:
            self
        }
    }
}
