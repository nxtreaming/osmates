import Foundation
import OSMatesDomain

// DNS messages on the wire (RFC 1035 4.1), with compression pointers that must point back and names within 255
// octets, EDNS's OPT (RFC 6891) and Extended DNS Errors (RFC 8914). Names are written compressed (RFC 1035 4.1.4), as
// the proxy writes them, so that an answer edited here is no longer than the one it replaces.
struct DNSMessage: Hashable, Sendable {
    enum RecordType {
        static let a: UInt16 = 1
        static let ns: UInt16 = 2
        static let cname: UInt16 = 5
        static let soa: UInt16 = 6
        static let ptr: UInt16 = 12
        static let mx: UInt16 = 15
        static let aaaa: UInt16 = 28
        static let opt: UInt16 = 41
        static let svcb: UInt16 = 64
        static let https: UInt16 = 65
    }

    enum ResponseCode {
        static let noError: UInt8 = 0
        static let formatError: UInt8 = 1
        static let serverFailure: UInt8 = 2
        static let nameError: UInt8 = 3
        static let notImplemented: UInt8 = 4
    }

    // RFC 8914's codes this forwarder gives.
    enum ExtendedError {
        static let forged: UInt16 = 4
        static let blocked: UInt16 = 15
    }

    struct Question: Hashable, Sendable {
        var name: String
        var type: UInt16
        var recordClass: UInt16
    }

    struct Record: Hashable, Sendable {
        enum Piece: Hashable, Sendable {
            case name(String)
            case bytes([UInt8])
        }

        var name: String
        var type: UInt16
        var recordClass: UInt16
        var ttl: UInt32
        // The RDATA of the types that hold no names, as it came.
        var data: [UInt8]
        // The RDATA of RFC 1035's types that hold names (NS, CNAME, SOA, PTR, MX), read whole so that no pointer into
        // the message it came in outlives it, and written again from these (RFC 3597 4).
        var pieces: [Piece]?

        init(
            name: String, type: UInt16, recordClass: UInt16, ttl: UInt32, data: [UInt8] = [], target: String? = nil
        ) {
            self.name = name
            self.type = type
            self.recordClass = recordClass
            self.ttl = ttl
            self.data = data
            pieces = target.map { [.name($0)] }
        }

        // A CNAME's target.
        var target: String? {
            get {
                guard type == RecordType.cname, case .name(let target)? = pieces?.first else { return nil }
                return target
            }
            set { pieces = newValue.map { [.name($0)] } }
        }
    }

    // The OPT pseudo-record's payload size, version, DO bit and options (RFC 6891 6.1).
    struct EDNS: Hashable, Sendable {
        var payloadSize: UInt16
        // The extended RCODE's upper 8 bits.
        var extendedCode: UInt8 = 0
        var version: UInt8
        var dnssecOK: Bool
        var options: [(code: UInt16, data: [UInt8])]

        static func == (lhs: EDNS, rhs: EDNS) -> Bool {
            lhs.payloadSize == rhs.payloadSize && lhs.extendedCode == rhs.extendedCode && lhs.version == rhs.version
                && lhs.dnssecOK == rhs.dnssecOK
                && lhs.options.map(\.code) == rhs.options.map(\.code)
                && lhs.options.map(\.data) == rhs.options.map(\.data)
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(payloadSize)
            hasher.combine(version)
        }
    }

    static let maximumUDP = 1232
    static let classicUDP = 512

    var id: UInt16
    var flags: UInt16
    var questions: [Question]
    var answers: [Record]
    var authority: [Record]
    var additional: [Record]
    var edns: EDNS?

    var isResponse: Bool { flags & 0x8000 != 0 }
    var opcode: UInt8 { UInt8(flags >> 11 & 0x0F) }
    var responseCode: UInt8 { UInt8(flags & 0x000F) }
    var isTruncated: Bool { flags & 0x0200 != 0 }

    enum ParseError: Error, Hashable, Sendable {
        case short, badName, pointerLoop, countPastEnd, badOPT
    }

    // The header alone, for a message too broken to read further, so that its answer keeps its id.
    static func id(of bytes: some Collection<UInt8>) -> UInt16? {
        guard bytes.count >= 2 else { return nil }
        let start = bytes.startIndex
        return UInt16(bytes[start]) << 8 | UInt16(bytes[bytes.index(after: start)])
    }

    static func parse(_ bytes: [UInt8]) throws(ParseError) -> DNSMessage {
        var reader = Reader(bytes: bytes)
        let id = try reader.u16()
        let flags = try reader.u16()
        let counts = (try reader.u16(), try reader.u16(), try reader.u16(), try reader.u16())
        // Each question takes 5 octets at least, each record 11.
        guard Int(counts.0) * 5 + (Int(counts.1) + Int(counts.2) + Int(counts.3)) * 11 <= bytes.count - 12 else {
            throw .countPastEnd
        }
        var message = DNSMessage(
            id: id, flags: flags, questions: [], answers: [], authority: [], additional: [], edns: nil)
        for _ in 0..<counts.0 {
            let name = try reader.name()
            message.questions.append(Question(name: name, type: try reader.u16(), recordClass: try reader.u16()))
        }
        for _ in 0..<counts.1 {
            message.answers.append(try reader.record())
        }
        for _ in 0..<counts.2 {
            message.authority.append(try reader.record())
        }
        for _ in 0..<counts.3 {
            let record = try reader.record()
            if record.type == RecordType.opt {
                guard message.edns == nil, record.name.isEmpty else { throw .badOPT }
                message.edns = try EDNS(record)
            } else {
                message.additional.append(record)
            }
        }
        return message
    }

    // The message written whole; cut to `limit` with TC set when it does not fit
    // (RFC 6891 7, RFC 1035 4.1.1): the records that fit stay, the rest go.
    func encoded(limit: Int = .max) -> [UInt8] {
        var writer = Writer()
        let sections = [answers, authority, additional]
        var kept = sections.map(\.count)
        var flags = self.flags
        func write() -> [UInt8] {
            writer = Writer()
            writer.u16(id)
            writer.u16(flags)
            writer.u16(UInt16(questions.count))
            writer.u16(UInt16(kept[0]))
            writer.u16(UInt16(kept[1]))
            writer.u16(UInt16(kept[2] + (edns == nil ? 0 : 1)))
            for question in questions {
                writer.name(question.name)
                writer.u16(question.type)
                writer.u16(question.recordClass)
            }
            for (section, count) in zip(sections, kept) {
                for record in section.prefix(count) { writer.record(record) }
            }
            if let edns { writer.opt(edns) }
            return writer.bytes
        }
        var bytes = write()
        while bytes.count > limit, kept.contains(where: { $0 > 0 }) {
            flags |= 0x0200
            if let last = kept.lastIndex(where: { $0 > 0 }) { kept[last] -= 1 }
            bytes = write()
        }
        return bytes
    }

    // An answer to `query` from the forwarder itself: no SOA in a negative answer (RFC 2308 5), an OPT only when the
    // query had one, with its version, and EDE only then (RFC 6891 7, RFC 8914).
    static func answer(
        to query: DNSMessage, code: UInt8, records: [Record] = [], extendedError: UInt16? = nil
    ) -> DNSMessage {
        let recursionDesired = query.flags & 0x0100
        var answer = DNSMessage(
            id: query.id, flags: 0x8000 | UInt16(query.opcode) << 11 | recursionDesired | 0x0080 | UInt16(code),
            questions: query.questions, answers: records, authority: [], additional: [], edns: nil)
        if let edns = query.edns {
            answer.edns = EDNS(
                payloadSize: UInt16(maximumUDP), version: 0, dnssecOK: false,
                options: extendedError.map { [(code: 15, data: [UInt8($0 >> 8), UInt8($0 & 0xFF)])] } ?? [])
            // BADVERS, 16, whose upper bits go in the OPT (RFC 6891 6.1.3).
            if edns.version > 0 {
                answer.flags &= ~0x000F
                answer.answers = []
                answer.edns?.options = []
                answer.edns?.extendedCode = 1
            }
        }
        return answer
    }

    // A query's answer when nothing of it can be read but its id.
    static func failure(id: UInt16, code: UInt8) -> [UInt8] {
        [UInt8(id >> 8), UInt8(id & 0xFF), 0x80, code, 0, 0, 0, 0, 0, 0, 0, 0]
    }

    // The question's name as a DomainName, when it is one.
    var questionName: DomainName? {
        questions.first.flatMap { try? DomainName($0.name.isEmpty ? "." : $0.name) }
    }

    struct Reader {
        let bytes: [UInt8]
        var position = 0

        mutating func u8() throws(ParseError) -> UInt8 {
            guard position < bytes.count else { throw .short }
            defer { position += 1 }
            return bytes[position]
        }

        mutating func u16() throws(ParseError) -> UInt16 {
            UInt16(try u8()) << 8 | UInt16(try u8())
        }

        mutating func u32() throws(ParseError) -> UInt32 {
            UInt32(try u16()) << 16 | UInt32(try u16())
        }

        mutating func take(_ count: Int) throws(ParseError) -> [UInt8] {
            guard count >= 0, position + count <= bytes.count else { throw .short }
            defer { position += count }
            return Array(bytes[position..<position + count])
        }

        // Pointers go only backwards from where they are, so a name cannot loop (RFC 1035 4.1.4); at most 255 octets.
        mutating func name() throws(ParseError) -> String {
            var labels: [String] = []
            var cursor = position
            var jumped = false
            var length = 1
            var limit = position
            while true {
                guard cursor < bytes.count else { throw .short }
                let byte = bytes[cursor]
                switch byte & 0xC0 {
                case 0xC0:
                    guard cursor + 1 < bytes.count else { throw .short }
                    let target = Int(byte & 0x3F) << 8 | Int(bytes[cursor + 1])
                    guard target < limit else { throw .pointerLoop }
                    if !jumped { position = cursor + 2 }
                    jumped = true
                    limit = target
                    cursor = target
                case 0x00:
                    if byte == 0 {
                        if !jumped { position = cursor + 1 }
                        return labels.joined(separator: ".")
                    }
                    let end = cursor + 1 + Int(byte)
                    guard end <= bytes.count else { throw .short }
                    length += Int(byte) + 1
                    guard length <= 255 else { throw .badName }
                    labels.append(Self.label(bytes[(cursor + 1)..<end]))
                    cursor = end
                default:
                    throw .badName
                }
            }
        }

        // Printable ASCII but the dot and the backslash, which RFC 4343's escapes keep apart.
        static func label(_ bytes: ArraySlice<UInt8>) -> String {
            var text = ""
            for byte in bytes {
                if byte > 0x20, byte < 0x7F, byte != UInt8(ascii: "."), byte != UInt8(ascii: "\\") {
                    text.unicodeScalars.append(Unicode.Scalar(byte))
                } else {
                    text += String(format: "\\%03d", byte)
                }
            }
            return text
        }

        mutating func record() throws(ParseError) -> Record {
            let name = try name()
            let type = try u16()
            let recordClass = try u16()
            let ttl = try u32()
            let length = Int(try u16())
            let end = position + length
            guard end <= bytes.count else { throw .short }
            var record = Record(name: name, type: type, recordClass: recordClass, ttl: ttl)
            // NS, CNAME and PTR hold a name, MX a preference and a name, SOA two names and five numbers.
            let layout: [Bool]
            switch type {
            case RecordType.ns, RecordType.cname, RecordType.ptr: layout = [true]
            case RecordType.mx: layout = [false, true]
            case RecordType.soa: layout = [true, true, false]
            default:
                record.data = try take(length)
                return record
            }
            let fixed = type == RecordType.mx ? 2 : 20
            var pieces: [Record.Piece] = []
            for isName in layout {
                pieces.append(isName ? .name(try self.name()) : .bytes(try take(fixed)))
                guard position <= end else { throw .short }
            }
            if position < end { pieces.append(.bytes(try take(end - position))) }
            record.pieces = pieces
            return record
        }
    }

    struct Writer {
        var bytes: [UInt8] = []
        // Where each name's suffix was written, which a later name with the same bytes points to: matching without case
        // would change a name's case, which a resolver's 0x20 check reads.
        private var written: [[UInt8]: Int] = [:]

        mutating func u16(_ value: UInt16) {
            bytes += [UInt8(value >> 8), UInt8(value & 0xFF)]
        }

        mutating func u32(_ value: UInt32) {
            u16(UInt16(value >> 16))
            u16(UInt16(value & 0xFFFF))
        }

        static func encodedName(_ name: String) -> [UInt8] {
            var writer = Writer()
            writer.name(name)
            return writer.bytes
        }

        mutating func name(_ name: String) {
            let labels = name.split(separator: ".").filter { !$0.isEmpty }.map { Array(Self.unescaped($0).prefix(63)) }
            for index in labels.indices {
                let suffix = Self.key(labels[index...])
                if let offset = written[suffix] {
                    u16(0xC000 | UInt16(offset))
                    return
                }
                // A pointer holds 14 bits.
                if bytes.count < 0x4000 { written[suffix] = bytes.count }
                bytes.append(UInt8(labels[index].count))
                bytes += labels[index]
            }
            bytes.append(0)
        }

        private static func key(_ labels: ArraySlice<[UInt8]>) -> [UInt8] {
            var key: [UInt8] = []
            for label in labels {
                key.append(UInt8(label.count))
                key += label
            }
            return key
        }

        static func unescaped(_ label: Substring) -> [UInt8] {
            var raw: [UInt8] = []
            var characters = Array(label.utf8)[...]
            while let byte = characters.popFirst() {
                if byte == UInt8(ascii: "\\"), characters.count >= 3,
                    let value = UInt8(String(decoding: characters.prefix(3), as: UTF8.self))
                {
                    raw.append(value)
                    characters = characters.dropFirst(3)
                } else {
                    raw.append(byte)
                }
            }
            return raw
        }

        mutating func record(_ record: Record) {
            name(record.name)
            u16(record.type)
            u16(record.recordClass)
            u32(record.ttl)
            let lengthAt = bytes.count
            u16(0)
            if let pieces = record.pieces {
                for piece in pieces {
                    switch piece {
                    case .name(let name): self.name(name)
                    case .bytes(let data): bytes += data
                    }
                }
            } else {
                bytes += record.data
            }
            let length = bytes.count - lengthAt - 2
            bytes[lengthAt] = UInt8(truncatingIfNeeded: length >> 8)
            bytes[lengthAt + 1] = UInt8(truncatingIfNeeded: length)
        }

        mutating func opt(_ edns: EDNS) {
            bytes.append(0)
            u16(RecordType.opt)
            u16(edns.payloadSize)
            u32(UInt32(edns.extendedCode) << 24 | UInt32(edns.version) << 16 | (edns.dnssecOK ? 0x8000 : 0))
            var data: [UInt8] = []
            for option in edns.options {
                data += [UInt8(option.code >> 8), UInt8(option.code & 0xFF)]
                data += [UInt8(option.data.count >> 8), UInt8(option.data.count & 0xFF)] + option.data
            }
            u16(UInt16(data.count))
            bytes += data
        }
    }
}

extension DNSMessage.EDNS {
    init(_ record: DNSMessage.Record) throws(DNSMessage.ParseError) {
        payloadSize = record.recordClass
        extendedCode = UInt8(truncatingIfNeeded: record.ttl >> 24)
        version = UInt8(truncatingIfNeeded: record.ttl >> 16)
        dnssecOK = record.ttl & 0x8000 != 0
        options = []
        var cursor = 0
        let data = record.data
        while cursor < data.count {
            guard cursor + 4 <= data.count else { throw .badOPT }
            let code = UInt16(data[cursor]) << 8 | UInt16(data[cursor + 1])
            let length = Int(data[cursor + 2]) << 8 | Int(data[cursor + 3])
            guard cursor + 4 + length <= data.count else { throw .badOPT }
            options.append((code, Array(data[(cursor + 4)..<(cursor + 4 + length)])))
            cursor += 4 + length
        }
    }

    var extendedErrors: [UInt16] {
        options.filter { $0.code == 15 && $0.data.count >= 2 }.map { UInt16($0.data[0]) << 8 | UInt16($0.data[1]) }
    }
}
