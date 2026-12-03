import Compression
import Foundation

// The person's cloud-init user-data for a Linux machine, checked as cloud-init reads it: a MIME document, or text that
// starts with a type cloud-init knows. Gzip is inflated here, and the content is what the seed carries (ADR-0090).
public struct GuestUserData: Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable, CaseIterable {
        case cloudConfig, script, include, includeOnce, boothook, jinja, archive, partHandler, jsonPatch, mime
    }

    public static let maximumSize = 1 << 20
    // A gzip file of that much content holds it in stored blocks within this, header and trailer too.
    public static let largestFile = maximumSize + (64 << 10)

    public let content: Data
    public let kind: Kind
    public let wasCompressed: Bool

    public init(_ bytes: Data) throws(MachineRequestProblem.Reason) {
        guard !bytes.isEmpty else { throw .userDataUnknownType }
        guard bytes.count <= Self.largestFile else { throw .userDataTooLarge(maximum: UInt64(Self.maximumSize)) }
        if bytes.starts(with: [0x1F, 0x8B]) {
            content = try Self.inflate(bytes)
            wasCompressed = true
        } else {
            content = bytes
            wasCompressed = false
        }
        kind = try Self.kind(of: content)
    }

    // cloud-init's handlers/__init__.py INCLUSION_TYPES_MAP, longest first, so that #cloud-config-archive is not read
    // as #cloud-config.
    static let prefixes: [(prefix: String, kind: Kind)] = [
        ("#cloud-config-archive", .archive), ("#cloud-config-jsonp", .jsonPatch), ("## template: jinja", .jinja),
        ("#cloud-boothook", .boothook), ("#cloud-config", .cloudConfig), ("#include-once", .includeOnce),
        ("#part-handler", .partHandler), ("#include", .include), ("#!", .script),
    ]

    static func kind(of content: Data) throws(MachineRequestProblem.Reason) -> Kind {
        guard !content.isEmpty else { throw .userDataUnknownType }
        guard content.count <= maximumSize else { throw .userDataTooLarge(maximum: UInt64(maximumSize)) }
        guard let text = String(data: content, encoding: .utf8) else { throw .userDataNotText }
        // cloud-init's user_data.py takes MIME by this test of the first 4096 bytes.
        if String(decoding: content.prefix(4096), as: UTF8.self).lowercased().contains("mime-version:") {
            return .mime
        }
        let start = text.drop { $0.isWhitespace }.prefix(32).lowercased()
        guard let match = prefixes.first(where: { start.hasPrefix($0.prefix) }) else { throw .userDataUnknownType }
        return match.kind
    }

    // RFC 1952: one member, its size in the trailer at most 1 MiB, and the length and CRC-32 it names. The inflated
    // content stops at 1 MiB, whatever the trailer says.
    static func inflate(_ bytes: Data) throws(MachineRequestProblem.Reason) -> Data {
        let data = [UInt8](bytes)
        guard data.count >= 18, data[2] == 8, data[3] & 0xE0 == 0 else {
            throw .userDataCompression("it is not a gzip member")
        }
        let flags = data[3]
        var position = 10
        if flags & 0x04 != 0 {
            guard position + 2 <= data.count else { throw .userDataCompression("its header is cut short") }
            position += 2 + (Int(data[position]) | Int(data[position + 1]) << 8)
        }
        for flag: UInt8 in [0x08, 0x10] where flags & flag != 0 {
            guard let end = data[min(position, data.count)...].firstIndex(of: 0) else {
                throw .userDataCompression("its header is cut short")
            }
            position = end + 1
        }
        if flags & 0x02 != 0 {
            position += 2
        }
        guard position + 8 <= data.count else { throw .userDataCompression("its header is cut short") }
        let trailer = Array(data[(data.count - 8)...])
        let crc = GUIDPartitionTable.read32(trailer, 0)
        let size = GUIDPartitionTable.read32(trailer, 4)
        guard size <= UInt32(maximumSize) else { throw .userDataTooLarge(maximum: UInt64(maximumSize)) }
        let stream = Array(data[position..<(data.count - 8)])
        let content = try deflated(stream)
        guard content.count == Int(size), CRC32.checksum([UInt8](content)) == crc else {
            throw .userDataCompression("its length or CRC-32 does not match its trailer")
        }
        // The decoder stops at the end of the deflate stream: one that still ends without its last byte ends before
        // the trailer, so another member or other bytes follow it.
        if !stream.isEmpty, (try? deflated(Array(stream.dropLast()))) != nil {
            throw .userDataCompression("it has more than one member")
        }
        return content
    }

    // A raw deflate stream's content, at most `maximumSize` bytes.
    private static func deflated(_ input: [UInt8]) throws(MachineRequestProblem.Reason) -> Data {
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK
        else { throw .userDataCompression("its deflate stream does not decode") }
        defer { compression_stream_destroy(stream) }
        var content = Data()
        var buffer = [UInt8](repeating: 0, count: 64 << 10)
        let outcome: Result<Void, MachineRequestProblem.Reason> = input.withUnsafeBufferPointer { source in
            buffer.withUnsafeMutableBufferPointer { output in
                guard let start = source.baseAddress, let destination = output.baseAddress else {
                    return .failure(.userDataCompression("its deflate stream does not decode"))
                }
                stream.pointee.src_ptr = start
                stream.pointee.src_size = source.count
                while true {
                    let left = stream.pointee.src_size
                    stream.pointee.dst_ptr = destination
                    stream.pointee.dst_size = output.count
                    let status = compression_stream_process(stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                    let produced = output.count - stream.pointee.dst_size
                    content.append(destination, count: produced)
                    guard content.count <= maximumSize else {
                        return .failure(.userDataTooLarge(maximum: UInt64(maximumSize)))
                    }
                    switch status {
                    case COMPRESSION_STATUS_END:
                        return .success(())
                    case COMPRESSION_STATUS_OK where produced > 0 || stream.pointee.src_size < left:
                        continue
                    default:
                        return .failure(.userDataCompression("its deflate stream does not decode"))
                    }
                }
            }
        }
        try outcome.get()
        return content
    }

    public func contains(_ boundary: String) -> Bool {
        content.range(of: Data(boundary.utf8)) != nil
    }

    // The part of the seed's MIME document: a MIME document as it is, other content as text/plain in base64, which
    // cloud-init types by its first line.
    public func part() -> String {
        if kind == .mime {
            let text = String(decoding: content, as: UTF8.self)
            return text.hasSuffix("\n") ? text : text + "\n"
        }
        return """
            Content-Type: text/plain; charset="utf-8"
            MIME-Version: 1.0
            Content-Transfer-Encoding: base64

            \(content.base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed]))

            """
    }
}

// A request or a bundle's file decodes the content again by the same rules.
extension GuestUserData: Codable {
    private enum CodingKeys: String, CodingKey {
        case content, wasCompressed
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        content = try container.decode(Data.self, forKey: .content)
        wasCompressed = try container.decode(Bool.self, forKey: .wasCompressed)
        do {
            kind = try Self.kind(of: content)
        } catch {
            throw DecodingError.dataCorruptedError(
                forKey: .content, in: container, debugDescription: MachineRequestProblem(.userData, error).description)
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(content, forKey: .content)
        try container.encode(wasCompressed, forKey: .wasCompressed)
    }

    // A bundle's `user-data` holds the content alone.
    public init(content: Data) throws(MachineRequestProblem.Reason) {
        self.content = content
        kind = try Self.kind(of: content)
        wasCompressed = false
    }
}
