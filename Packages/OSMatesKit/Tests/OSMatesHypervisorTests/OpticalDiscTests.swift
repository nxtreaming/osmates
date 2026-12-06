import Darwin
import Foundation
import OSMatesExpectations
import Synchronization
import Testing

@testable import OSMatesHypervisor

// A disc's image as the drive reads it (ADR-0152).
@Suite(.timeLimit(.minutes(1))) final class OpticalDiscTests {
    let image: URL

    init() throws {
        image = try TestDiscs.image(blocks: 4)
    }

    deinit {
        try? FileManager.default.removeItem(at: image)
    }

    @Test func aReadKeepsTheDescriptorOpen() throws {
        let gate = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        var disc: OpticalDisc? = try TestDiscs.disc(image) { descriptor, buffer, count, offset in
            entered.signal()
            gate.wait()
            return pread(descriptor, buffer, count, offset)
        }
        weak let gone = disc
        let descriptor = try #require(disc?.image.descriptor)
        let drive = OpticalDrive(disc: disc, serial: "0123456789AB")
        let read = Mutex<Bool?>(nil)
        // The reader's own reference, which it lets go once its read ends, as a transport's read does.
        let held = Mutex(disc)
        let reader = Thread {
            var bytes = Data(count: 2048)
            let whole = bytes.withUnsafeMutableBytes { buffer in
                let disc = held.withLock { $0 }
                defer { held.withLock { $0 = nil } }
                return disc?.read(at: 2048, into: buffer) ?? false
            }
            read.withLock { $0 = whole && bytes[0] == 1 }
        }
        disc = nil
        reader.start()
        #expect(entered.wait(timeout: .now() + 5) == .success)
        #expect(drive.eject(force: true) == .ejected)
        #expect(fcntl(descriptor, F_GETFD) != -1, "the read in flight still holds it")
        gate.signal()
        try eventuallyOnThisThread(every: .milliseconds(1)) { read.withLock { $0 } != nil }
        #expect(read.withLock { $0 } == true)
        let deadline = ContinuousClock.now + .seconds(5)
        while gone != nil, ContinuousClock.now < deadline {
            Thread.sleep(forTimeInterval: 0.001)
        }
        #expect(gone == nil, "closed once the read let it go")
    }

    @Test func aShortReadIsAMediumError() throws {
        let device = USBMassStorage(
            drive: OpticalDrive(disc: try TestDiscs.disc(image), serial: "0123456789AB"), serial: "0123456789AB")
        defer { device.stop() }
        #expect(truncate(image.path, 2048) == 0, "the person's file shrank to one block")
        #expect(device.control(USBSetup(requestType: 0x00, request: 0x09, value: 1), data: Data()) != nil)
        func command(_ cdb: [UInt8], expecting length: UInt32) -> USBTransfer {
            var wrapper = Data("USBC".utf8)
            for value in [UInt32(1), length] {
                withUnsafeBytes(of: value.littleEndian) { wrapper.append(contentsOf: $0) }
            }
            wrapper.append(contentsOf: [0x80, 0, UInt8(cdb.count)])
            wrapper.append(contentsOf: cdb + [UInt8](repeating: 0, count: 16 - cdb.count))
            return device.transferOut(endpoint: 2, data: wrapper)
        }
        func receive(_ length: Int) -> Data? {
            let deadline = ContinuousClock.now + .seconds(5)
            while ContinuousClock.now < deadline {
                if case .completed(let data) = device.transferIn(endpoint: 1, length: length) { return data }
                Thread.sleep(forTimeInterval: 0.001)
            }
            return nil
        }
        for _ in 0..<2 {
            _ = command([0x00, 0, 0, 0, 0, 0], expecting: 0)
            _ = receive(13)
        }
        #expect(command([0x28, 0, 0, 0, 0, 2, 0, 0, 1, 0], expecting: 2048) == .completed(Data()))
        #expect(receive(2048) == Data(count: 2048))
        #expect(receive(13)?.last == 1, "failed")
        _ = command([0x03, 0, 0, 0, 18, 0], expecting: 18)
        let sense = try #require(receive(18))
        #expect([sense[2], sense[12], sense[13]] == [3, 0x11, 0], "unrecovered read error")
    }
}
