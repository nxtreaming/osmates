import Foundation
import Testing

@testable import OSMatesGPU

// Every structure's length, count and offset against the request's own bytes (VIRTIO 1.4, 5.7.6).
@Suite struct GPURequestTests {
    typealias R = GPURequests

    static func decode(_ bytes: [UInt8]) -> Result<GPURequest, GPURequestError> {
        do {
            return .success(try GPURequest(Data(bytes)))
        } catch let error as GPURequestError {
            return .failure(error)
        } catch {
            Issue.record("an error that is not the decoder's: \(error)")
            return .failure(.shorterThanAHeader)
        }
    }

    // Each command at the size of its structure, in the order its fields are.
    static let commands: [(type: UInt32, body: [UInt8], command: GPUCommand)] = [
        (0x0100, [], .getDisplayInfo),
        (0x0101, R.words(7, 2, 640, 480), .resourceCreate2D(resource: 7, format: 2, width: 640, height: 480)),
        (0x0102, R.words(7, 0), .resourceUnref(resource: 7)),
        (
            0x0103, R.words(1, 2, 3, 4, 0, 7),
            .setScanout(GPURectangle(x: 1, y: 2, width: 3, height: 4), scanout: 0, resource: 7)
        ),
        (0x0104, R.words(1, 2, 3, 4, 7, 0), .resourceFlush(GPURectangle(x: 1, y: 2, width: 3, height: 4), resource: 7)),
        (
            0x0105, R.words(1, 2, 3, 4) + R.bytes(UInt64(1 << 40)) + R.words(7, 0),
            .transferToHost2D(GPURectangle(x: 1, y: 2, width: 3, height: 4), offset: 1 << 40, resource: 7)
        ),
        (
            0x0106, R.words(7, 1) + R.bytes(UInt64(0x4000_0000)) + R.words(4096, 0),
            .attachBacking(resource: 7, entries: [GPUMemoryEntry(address: 0x4000_0000, length: 4096)])
        ),
        (0x0107, R.words(7, 0), .detachBacking(resource: 7)),
        (0x0108, R.words(1, 0), .getCapsetInfo(index: 1)),
        (0x0109, R.words(2, 1), .getCapset(id: 2, version: 1)),
        (0x010A, R.words(0, 0), .getEDID(scanout: 0)),
        (
            0x010C,
            R.words(7, 3, 5, 2) + R.bytes(UInt64(1 << 33)) + R.bytes(UInt64(1 << 20)) + R.bytes(UInt64(0x4000_0000))
                + R.words(4096, 0) + R.bytes(UInt64(0x5000_0000)) + R.words(8192, 0),
            .resourceCreateBlob(
                GPUBlob(resource: 7, memory: 3, flags: 5, id: 1 << 33, size: 1 << 20),
                entries: [
                    GPUMemoryEntry(address: 0x4000_0000, length: 4096),
                    GPUMemoryEntry(address: 0x5000_0000, length: 8192),
                ])
        ),
        (
            0x010D, R.words(1, 2, 3, 4, 0, 7, 640, 480, 2, 0, 2560, 0, 0, 0, 64, 0, 0, 0),
            .setScanoutBlob(
                GPUScanoutBlob(
                    rectangle: GPURectangle(x: 1, y: 2, width: 3, height: 4), scanout: 0, resource: 7, width: 640,
                    height: 480, format: 2, strides: [2560, 0, 0, 0], offsets: [64, 0, 0, 0]))
        ),
        (
            0x0200, R.words(3, 0) + Array("Xwa".utf8) + [UInt8](repeating: 0, count: 61),
            .contextCreate(contextInit: 0, name: Data("Xwa".utf8))
        ),
        (0x0201, [], .contextDestroy),
        (0x0202, R.words(7, 0), .contextAttachResource(resource: 7)),
        (0x0203, R.words(7, 0), .contextDetachResource(resource: 7)),
        (
            0x0204, R.words(7, 2, 1, 2, 64, 32, 1, 1, 0, 4, 0, 0),
            .resourceCreate3D(
                GPUResourceDescription(
                    resource: 7, target: 2, format: 1, bind: 2, width: 64, height: 32, samples: 4))
        ),
        (
            0x0205, R.words(1, 2, 3, 4, 5, 6) + R.bytes(UInt64(64)) + R.words(7, 1, 256, 8192),
            .transferToHost3D(
                GPUTransfer(
                    box: GPUBox(x: 1, y: 2, z: 3, width: 4, height: 5, depth: 6), offset: 64, resource: 7, level: 1,
                    stride: 256, layerStride: 8192))
        ),
        (
            0x0206, R.words(0, 0, 0, 1, 1, 1) + R.bytes(UInt64(0)) + R.words(7, 0, 0, 0),
            .transferFromHost3D(
                GPUTransfer(
                    box: GPUBox(x: 0, y: 0, z: 0, width: 1, height: 1, depth: 1), offset: 0, resource: 7, level: 0,
                    stride: 0, layerStride: 0))
        ),
        (0x0207, R.words(8, 0) + R.words(0x0001_0007, 9), .submit3D(Data(R.words(0x0001_0007, 9)))),
        (0x0208, R.words(7, 0) + R.bytes(UInt64(1 << 32)), .resourceMapBlob(resource: 7, offset: 1 << 32)),
        (0x0209, R.words(7, 0), .resourceUnmapBlob(resource: 7)),
        (
            0x0300, R.words(0, 10, UInt32(bitPattern: -5), 0, 7, 3, 4, 0),
            .updateCursor(GPUCursor(scanout: 0, x: 10, y: -5, resource: 7, hotX: 3, hotY: 4))
        ),
        (
            0x0301, R.words(0, 20, 30, 0, 0, 0, 0, 0),
            .moveCursor(GPUCursor(scanout: 0, x: 20, y: 30, resource: 0, hotX: 0, hotY: 0))
        ),
    ]

    @Test func decodesEachCommandsFields() throws {
        for entry in Self.commands {
            let request = try GPURequest(Data(R.header(entry.type, fence: 9, context: 3) + entry.body))
            #expect(request.command == entry.command, "\(String(format: "0x%04x", entry.type))")
            #expect(request.header == GPURequest.Header(type: entry.type, flags: 1, fence: 9, context: 3))
        }
    }

    // A command one byte short of its structure; ATTACH_BACKING, CREATE_BLOB and SUBMIT_3D also short of what they
    // count.
    @Test func refusesEveryCommandShortOfItsStructure() {
        for entry in Self.commands {
            let bytes = R.header(entry.type) + entry.body
            let structure = GPUCommand.size(of: entry.type) ?? 0
            #expect(structure >= 24 && structure <= bytes.count, "\(entry.type)")
            let short = Array(bytes.prefix(max(structure, bytes.count) - 1))
            guard short.count >= 24 else { continue }
            #expect(Self.decode(short) == .failure(.truncated(entry.type)), "\(String(format: "0x%04x", entry.type))")
        }
    }

    @Test func refusesWhatIsNoRequest() {
        #expect(Self.decode([]) == .failure(.shorterThanAHeader))
        #expect(Self.decode(Array(R.header(0x0100).prefix(23))) == .failure(.shorterThanAHeader))
        #expect(Self.decode(R.header(0x010B)) == .failure(.unknownCommand(0x010B)), "resource UUIDs are not offered")
        #expect(Self.decode(R.header(0xFFFF_FFFF)) == .failure(.unknownCommand(0xFFFF_FFFF)))
        #expect(GPURequestError.shorterThanAHeader.response == GPUResponse.unspecified)
        #expect(GPURequestError.unknownCommand(1).response == GPUResponse.unspecified)
        #expect(GPURequestError.truncated(1).response == GPUResponse.invalidParameter)
    }

    // None, more than a backing takes, more than the request holds, and one whose 16-byte length overflows.
    @Test func boundsBackingEntriesByTheRequest() {
        let entry = R.bytes(UInt64(0x4000_0000)) + R.words(4096, 0)
        #expect(Self.decode(R.header(0x0106) + R.words(7, 0)) == .failure(.invalid(0x0106, "0 backing entries")))
        #expect(Self.decode(R.header(0x0106) + R.words(7, 2) + entry) == .failure(.truncated(0x0106)))
        let largest = UInt32(GPUProtocol.largestBacking)
        #expect(
            Self.decode(R.header(0x0106) + R.words(7, largest + 1) + entry)
                == .failure(.invalid(0x0106, "\(largest + 1) backing entries")))
        #expect(
            Self.decode(R.header(0x0106) + R.words(7, 0xFFFF_FFFF) + entry)
                == .failure(.invalid(0x0106, "4294967295 backing entries")))
        let three = R.header(0x0106) + R.words(7, 3) + entry + entry + entry
        guard case .success(let request) = Self.decode(three), case .attachBacking(_, let entries) = request.command
        else {
            Issue.record("three entries did not decode")
            return
        }
        #expect(entries.count == 3)
    }

    // A host blob has no entries; a guest blob's are bounded as a backing's.
    @Test func boundsABlobsEntriesByTheRequest() {
        let blob = R.words(7, 2, 1, 0) + R.bytes(UInt64(1)) + R.bytes(UInt64(16384))
        guard case .success(let request) = Self.decode(R.header(0x010C) + blob),
            case .resourceCreateBlob(_, let entries) = request.command
        else {
            Issue.record("a blob without entries did not decode")
            return
        }
        #expect(entries.isEmpty)
        let entry = R.bytes(UInt64(0x4000_0000)) + R.words(4096, 0)
        let counted = R.words(7, 1, 0, 2) + R.bytes(UInt64(0)) + R.bytes(UInt64(8192))
        #expect(Self.decode(R.header(0x010C) + counted + entry) == .failure(.truncated(0x010C)))
        let largest = UInt32(GPUProtocol.largestBacking)
        let many = R.words(7, 1, 0, largest + 1) + R.bytes(UInt64(0)) + R.bytes(UInt64(8192))
        #expect(
            Self.decode(R.header(0x010C) + many + entry)
                == .failure(.invalid(0x010C, "\(largest + 1) backing entries")))
    }

    // The ring index of a fenced request with VIRTIO_GPU_FLAG_INFO_RING_IDX.
    @Test func readsAFencesRing() throws {
        let request = try GPURequest(Data(R.header(0x0207, fence: 3, context: 2, ring: 5) + R.words(0, 0)))
        #expect(request.header.ringIndex == 5 && request.header.isOnRing)
        let plain = try GPURequest(Data(R.header(0x0207, fence: 3, context: 2) + R.words(0, 0)))
        #expect(!plain.header.isOnRing)
        let unfenced = GPURequest.Header(type: 0x0207, flags: 2, ringIndex: 5)
        #expect(!unfenced.isOnRing, "a ring without a fence")
    }

    @Test func boundsAStreamAndANameByTheRequest() {
        #expect(
            Self.decode(R.header(0x0207) + R.words(6, 0) + [1, 2, 3, 4, 5, 6])
                == .failure(.invalid(0x0207, "a stream of 6 bytes")))
        #expect(Self.decode(R.header(0x0207) + R.words(16, 0) + R.words(1, 2, 3)) == .failure(.truncated(0x0207)))
        #expect(Self.decode(R.header(0x0207) + R.words(0xFFFF_FFFC, 0) + R.words(1)) == .failure(.truncated(0x0207)))
        #expect(Self.decode(R.header(0x0207) + R.words(0, 0)) == .success(R.request(R.header(0x0207) + R.words(0, 0))))
        let name = [UInt8](repeating: 0x41, count: 64)
        #expect(
            Self.decode(R.header(0x0200) + R.words(65, 0) + name) == .failure(.invalid(0x0200, "a name of 65 bytes")))
        guard case .success(let request) = Self.decode(R.header(0x0200) + R.words(64, 0) + name),
            case .contextCreate(_, let decoded) = request.command
        else {
            Issue.record("a 64-byte name did not decode")
            return
        }
        #expect(decoded == Data(name))
    }

    // Bytes the device copied out of guest memory may sit anywhere in a larger buffer.
    @Test func decodesASliceAsItsOwnBytes() throws {
        let bytes = R.header(0x0207, fence: 5, context: 2) + R.words(8, 0) + R.words(0xAABB_CCDD, 0x1122_3344)
        let buffer = Data([0xEE, 0xEE, 0xEE] + bytes + [0xEE])
        let slice = buffer[3..<(3 + bytes.count)]
        let request = try GPURequest(slice)
        #expect(request.header == GPURequest.Header(type: 0x0207, flags: 1, fence: 5, context: 2))
        #expect(request.command == .submit3D(Data(R.words(0xAABB_CCDD, 0x1122_3344))))
    }

    // A reply copies a fenced request's fence and context, and nothing of one that is not (5.7.6.7).
    @Test func aReplyCarriesTheFenceOfAFencedRequest() {
        let fenced = GPURequest.Header(type: 0x0207, flags: 0b11, fence: 1 << 40, context: 6, ringIndex: 3)
        let reply = GPUReply.header(GPUResponse.noData, for: fenced)
        #expect(reply.count == 24)
        #expect([UInt8](reply) == R.words(0x1100, 1) + R.bytes(UInt64(1 << 40)) + R.words(6, 0), "no ring index")
        let plain = GPUReply.header(GPUResponse.invalidParameter, for: GPURequest.Header(type: 1, fence: 9, context: 6))
        #expect([UInt8](plain) == R.words(0x1205, 0) + R.bytes(UInt64(0)) + R.words(0, 0))
        let partial = GPURequest.Header(Data(R.words(0x0100, 1)))
        #expect(partial == GPURequest.Header(type: 0x0100, flags: 1))
    }

    @Test func repliesHaveTheirStructuresSizes() {
        let header = GPURequest.Header(type: 0x0100)
        let info = GPUReply.displayInfo(for: header, scanouts: [GPUScanoutMode(x: 0, y: 0, width: 2880, height: 1800)])
        #expect(info.count == 24 + 24 * 16)
        #expect([UInt8](info[24..<48]) == R.words(0, 0, 2880, 1800, 1, 0))
        #expect(info[48...].allSatisfy { $0 == 0 })
        let edid = GPUReply.edid(for: header, [UInt8](repeating: 7, count: 128))
        #expect(edid.count == 24 + 8 + 1024)
        #expect([UInt8](edid[24..<32]) == R.words(128, 0))
        #expect(GPUReply.capsetInfo(for: header, id: 2, version: 2, size: 1408).count == 40)
        let map = GPUReply.mapInfo(for: GPURequest.Header(type: 0x0208), cache: 3)
        #expect([UInt8](map) == R.words(0x1106, 0) + R.bytes(UInt64(0)) + R.words(0, 0) + R.words(3, 0))
    }
}
