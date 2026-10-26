import Foundation
import Synchronization
import Testing

@testable import OSMatesHypervisor

// Sends the drive command descriptor blocks as a transport does; the disc is 64 blocks that start with their number.
@Suite final class OpticalDriveTests {
    static let blocks = 64
    static let serial = "0123456789AB"
    let image: URL
    let clock = Clock()
    let drive: OpticalDrive

    // The time the drive's timers run on.
    final class Clock: Sendable {
        let time = Mutex(ContinuousClock.now)
    }

    init() throws {
        image = FileManager.default.temporaryDirectory.appending(path: "osmates-disc-\(UUID().uuidString).iso")
        var contents = Data(count: Self.blocks * OpticalDrive.blockSize)
        for block in 0..<Self.blocks {
            contents[block * OpticalDrive.blockSize] = UInt8(block)
        }
        try contents.write(to: image)
        let clock = clock
        drive = try OpticalDrive(image: image, serial: Self.serial, now: { clock.time.withLock { $0 } })
    }

    deinit {
        try? FileManager.default.removeItem(at: image)
    }

    // MARK: - Initiator

    func sent(_ cdb: [UInt8]) -> [UInt8]? {
        guard case .data(let data) = drive.execute(cdb) else { return nil }
        return [UInt8](data)
    }

    // Sense key, additional sense code and qualifier of the last failure.
    func sense() -> [UInt8] {
        let data = sent([0x03, 0, 0, 0, 18, 0]) ?? []
        return data.count == 18 ? [data[2], data[12], data[13]] : []
    }

    // Takes the two unit attention conditions of a reset.
    func ready() {
        #expect(sense() == [6, 0x29, 0])
        #expect(sense() == [6, 0x28, 0])
    }

    func events(_ classes: UInt8, length: UInt8 = 8) -> [UInt8]? {
        sent([0x4A, 1, 0, 0, classes, 0, 0, 0, length, 0])
    }

    func modeSense(page: UInt8, control: UInt8 = 0) -> [UInt8]? {
        sent([0x5A, 0, control << 6 | page, 0, 0, 0, 0, 0, 255, 0])
    }

    // MODE SELECT (10) of one page; whether the drive took it.
    func modeSelect(_ page: [UInt8], length: Int? = nil) -> Bool {
        let list = [UInt8](repeating: 0, count: 8) + page
        let count = length ?? list.count
        guard drive.execute([0x55, 0x10, 0, 0, 0, 0, 0, 0, UInt8(count), 0]) == .parameters(count) else { return false }
        return drive.receive(Data(list.prefix(count)))
    }

    // MARK: - Tests

    @Test func reportsItsResetAndItsDiscBeforeItTakesCommands() throws {
        let inquiry = try #require(sent([0x12, 0, 0, 0, 255, 0]))
        #expect(inquiry.count == 74)
        #expect(Array(inquiry[..<5]) == [0x05, 0x80, 0x05, 0x02, 69], "a removable CD/DVD device of SPC-3")
        #expect(String(decoding: inquiry[8..<32], as: UTF8.self) == "OSMates DVD-ROM Drive   ")
        #expect(Array(inquiry[58..<62]) == [0x04, 0xE0, 0x03, 0x00], "MMC-6 and SPC-3")

        #expect(drive.execute([0x00, 0, 0, 0, 0, 0]) == .checkCondition)
        #expect(sense() == [6, 0x29, 0], "power on or reset")
        #expect(drive.execute([0x00, 0, 0, 0, 0, 0]) == .checkCondition)
        #expect(sense() == [6, 0x28, 0], "the medium may have changed")
        #expect(drive.execute([0x00, 0, 0, 0, 0, 0]) == .good)
        #expect(sense() == [0, 0, 0])

        drive.reset()
        ready()
        #expect(drive.execute([0x00, 0, 0, 0, 0, 0]) == .good)
    }

    @Test func identifiesItselfInItsVitalProductData() throws {
        #expect(sent([0x12, 1, 0x00, 0, 255, 0]) == [0x05, 0x00, 0, 3, 0x00, 0x80, 0x83])
        #expect(sent([0x12, 1, 0x80, 0, 255, 0]) == [0x05, 0x80, 0, 12] + Array(Self.serial.utf8))
        let identification = try #require(sent([0x12, 1, 0x83, 0, 255, 0]))
        let identifier = Array("OSMates DVD-ROM Drive   \(Self.serial)".utf8)
        #expect(
            identification == [0x05, 0x83, 0, 80] + [0x02, 0x01, 0, 36] + identifier + [0x02, 0x21, 0, 36] + identifier)
        #expect(drive.execute([0x12, 1, 0xB0, 0, 255, 0]) == .checkCondition)
        #expect(drive.execute([0x12, 0, 0x80, 0, 255, 0]) == .checkCondition, "a page code without EVPD")
        #expect(sent([0xA0, 0, 0, 0, 0, 0, 0, 0, 0, 16, 0, 0]) == [0, 0, 0, 8] + [UInt8](repeating: 0, count: 12))
    }

    @Test func readsBlocksAndRefusesThoseBeyondTheDisc() throws {
        ready()
        #expect(sent([0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0]) == [0, 0, 0, 63, 0, 0, 0x08, 0])
        #expect(drive.execute([0x28, 0, 0, 0, 0, 5, 0, 0, 2, 0]) == .medium(offset: 5 * 2048, count: 4096))
        var blocks = Data(count: 4096)
        #expect(blocks.withUnsafeMutableBytes { drive.readMedium(at: 5 * 2048, into: $0) })
        #expect(blocks[0] == 5 && blocks[2048] == 6)
        #expect(drive.execute([0x28, 0, 0, 0, 0, 5, 0, 0, 0, 0]) == .good, "no blocks is no error")

        #expect(drive.execute([0x28, 0, 0, 0, 0, 63, 0, 0, 2, 0]) == .checkCondition)
        #expect(sense() == [5, 0x21, 0], "logical block address out of range")
        #expect(drive.execute([0xA8, 0, 0, 0, 0, 62, 0, 0, 0, 2, 0x80, 0]) == .medium(offset: 62 * 2048, count: 4096))
        #expect(drive.execute([0xA8, 0x08, 0, 0, 0, 0, 0, 0, 0, 1, 0x80, 0]) == .checkCondition)
        #expect(sense() == [5, 0x24, 0], "Streaming with FUA")
        #expect(drive.execute([0x2A, 0, 0, 0, 0, 0, 0, 0, 1, 0]) == .checkCondition)
        #expect(sense() == [5, 0x20, 0], "a drive that cannot write has no WRITE")
    }

    @Test func describesTheFeaturesOfADVDROMDrive() throws {
        let all = try #require(sent([0x46, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0]))
        #expect(
            Array(all[..<8]) == [0, 0, 0, UInt8(all.count - 4), 0, 0, 0x00, 0x10], "the DVD-ROM profile is current")
        var codes: [Int] = []
        var offset = 8
        while offset < all.count {
            codes.append(Int(all[offset]) << 8 | Int(all[offset + 1]))
            #expect(all[offset + 2] & 0b11 == 0b11, "persistent and current")
            offset += 4 + Int(all[offset + 3])
        }
        #expect(codes == [0x0000, 0x0001, 0x0002, 0x0003, 0x0010, 0x001F, 0x0100, 0x0105, 0x0107])

        #expect(
            sent([0x46, 2, 0x00, 0x10, 0, 0, 0, 0, 255, 0])
                == [0, 0, 0, 16, 0, 0, 0x00, 0x10] + [0x00, 0x10, 0x03, 8, 0, 0, 0x08, 0, 0x00, 0x10, 0x01, 0])
        #expect(sent([0x46, 2, 0x00, 0x04, 0, 0, 0, 0, 255, 0]) == [0, 0, 0, 4, 0, 0, 0x00, 0x10])
        #expect(sent([0x46, 0, 0x01, 0x05, 0, 0, 0, 0, 255, 0])?.count == 8 + 8 + 8)
        #expect(drive.execute([0x46, 3, 0, 0, 0, 0, 0, 0, 255, 0]) == .checkCondition)
    }

    @Test func reportsAnEventOnceAndThenNoChange() {
        // Operational Change, Power Management, Media and Device Busy.
        let supported: UInt8 = 0b0101_0110
        #expect(drive.execute([0x4A, 0, 0, 0, 0x10, 0, 0, 0, 8, 0]) == .checkCondition, "polled only")
        #expect(events(0x10, length: 4) == [0, 4, 4, supported], "the header alone reports nothing")
        #expect(events(0x10) == [0, 4, 4, supported, 2, 0x02, 0, 0], "new media, present")
        #expect(events(0x10) == [0, 4, 4, supported, 0, 0x02, 0, 0])
        // The lowest class asked for comes first.
        #expect(events(0x54) == [0, 4, 2, supported, 1, 3, 0, 0], "in Standby after the reset")
        #expect(events(0x54) == [0, 4, 2, supported, 0, 3, 0, 0])
        #expect(events(0x40) == [0, 4, 6, supported, 0, 0, 0, 0], "not busy")
        #expect(events(0x08) == [0, 0, 0x80, supported], "no External Request events")
    }

    @Test func changesPowerStateByCommandAndByTimer() {
        ready()
        #expect(drive.power == .standby)
        #expect(drive.execute([0x00, 0, 0, 0, 0, 0]) == .good)
        #expect(drive.power == .active)
        #expect(drive.execute([0x1B, 0, 0, 0, 0x20, 0]) == .good)
        #expect(drive.power == .idle)
        #expect(events(0x04) == [0, 4, 2, 0b0101_0110, 1, 2, 0, 0], "a successful change to Idle")
        #expect(drive.execute([0x1B, 0, 0, 0, 0x30, 0]) == .good)
        #expect(drive.power == .standby)
        _ = events(0x04)

        #expect(drive.execute([0x1B, 0, 0, 0, 0x50, 0]) == .checkCondition, "the drive cannot sleep")
        #expect(events(0x04) == [0, 4, 2, 0b0101_0110, 2, 3, 0, 0], "the change failed")
        #expect(drive.execute([0x1B, 0, 0, 0, 0x01, 0]) == .good, "Start")
        #expect(drive.power == .active)

        // Idle after 1 s and Standby after 3 s without a command that reads the disc.
        #expect(modeSelect([0x1A, 0x0A, 0, 0b11, 0, 0, 0, 10, 0, 0, 0, 30]))
        clock.time.withLock { $0 += .milliseconds(1500) }
        #expect(drive.power == .idle)
        clock.time.withLock { $0 += .milliseconds(2000) }
        #expect(drive.power == .standby)
        #expect(drive.execute([0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0]) != .checkCondition)
        #expect(drive.power == .active)
    }

    @Test func keepsModePagesAndTakesOnlyTheChangesTheyAllow() throws {
        ready()
        let all = try #require(modeSense(page: 0x3F))
        #expect(Array(all[..<8]) == [0, 42, 0, 0, 0, 0, 0, 0], "no block descriptors")
        #expect(all.count == 44)
        #expect([all[8], all[20], all[32]] == [0x01, 0x1A, 0x1D])
        #expect(modeSense(page: 0x1D).map { Array($0[8...]) } == [0x1D, 0x0A, 0, 0, 0, 0, 0, 30, 0, 60, 0, 0])
        #expect(modeSense(page: 0x01, control: 1).map { Array($0[8..<12]) } == [0x01, 0x0A, 0x37, 0])
        #expect(sent([0x1A, 0, 0x01, 0, 255, 0]).map { Array($0[..<6]) } == [15, 0, 0, 0, 0x01, 0x0A])

        // Transfer Block may change, the retry count may not.
        #expect(modeSelect([0x01, 0x0A, 0x20, 0, 0, 0, 0, 0, 0, 0, 0, 0]))
        #expect(modeSense(page: 0x01).map { $0[10] } == 0x20)
        #expect(modeSense(page: 0x01, control: 2).map { $0[10] } == 0, "the default")
        #expect(!modeSelect([0x01, 0x0A, 0x20, 5, 0, 0, 0, 0, 0, 0, 0, 0]))
        #expect(sense() == [5, 0x26, 0], "invalid field in parameter list")
        #expect(!modeSelect([0x08, 0x0A, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]), "no Caching page")
        #expect(!modeSelect([0x01, 0x0A, 0x20, 0, 0, 0, 0, 0, 0, 0, 0, 0], length: 14))
        #expect(sense() == [5, 0x1A, 0], "parameter list length error")

        #expect(drive.execute([0x5A, 0, 0xC1, 0, 0, 0, 0, 0, 255, 0]) == .checkCondition)
        #expect(sense() == [5, 0x39, 0], "saving parameters not supported")
        #expect(drive.execute([0x5A, 0, 0x2A, 0, 0, 0, 0, 0, 255, 0]) == .checkCondition)
        #expect(drive.execute([0x55, 0x11, 0, 0, 0, 0, 0, 0, 20, 0]) == .checkCondition, "no saved pages")

        drive.reset()
        ready()
        #expect(modeSense(page: 0x01).map { $0[10] } == 0)
    }

    @Test func fabricatesATableOfContentsForItsOneTrack() {
        ready()
        let track: [UInt8] = [0, 0x14, 1, 0]
        let leadOut: [UInt8] = [0, 0x14, 0xAA, 0]
        #expect(
            sent([0x43, 0, 0, 0, 0, 0, 0, 0, 255, 0])
                == [0, 18, 1, 1] + track + [0, 0, 0, 0] + leadOut + [0, 0, 0, 64])
        #expect(
            sent([0x43, 2, 0, 0, 0, 0, 0, 0, 255, 0])
                == [0, 18, 1, 1] + track + [0, 0, 2, 0] + leadOut + [0, 0, 2, 64], "minutes, seconds, frames")
        #expect(sent([0x43, 0, 0, 0, 0, 0, 0xAA, 0, 255, 0]) == [0, 10, 1, 1] + leadOut + [0, 0, 0, 64])
        #expect(sent([0x43, 0, 1, 0, 0, 0, 0, 0, 255, 0]) == [0, 10, 1, 1] + track + [0, 0, 0, 0])
        #expect(
            sent([0x43, 0, 0, 0, 0, 0, 0, 0, 255, 0x40]) == [0, 10, 1, 1] + track + [0, 0, 0, 0], "the old place")
        #expect(drive.execute([0x43, 0, 2, 0, 0, 0, 0, 0, 255, 0]) == .checkCondition, "a format of CDs")
        #expect(drive.execute([0x43, 0, 0, 0, 0, 0, 2, 0, 255, 0]) == .checkCondition, "no track 2")
        #expect(sense() == [5, 0x24, 0])
    }

    @Test func describesTheDiscAndItsStructures() throws {
        ready()
        let physical = try #require(sent([0xAD, 0, 0, 0, 0, 0, 0, 0x00, 0x08, 0x04, 0, 0]))
        #expect(physical.count == 2052)
        #expect(Array(physical[..<8]) == [0x08, 0x02, 0, 0, 0x01, 0x02, 0x01, 0x00])
        #expect(Array(physical[8..<20]) == [0, 0x03, 0, 0, 0, 0x03, 0, 63, 0, 0, 0, 0], "sectors 030000h to 03003Fh")
        #expect(sent([0xAD, 0, 0, 0, 0, 0, 0, 0x01, 0, 255, 0, 0]) == [0, 6, 0, 0, 0, 0, 0, 0], "no protection")
        #expect(sent([0xAD, 0, 0, 0, 0, 0, 0, 0x04, 0x08, 0x04, 0, 0])?.count == 2052)
        #expect(
            sent([0xAD, 0, 0, 0, 0, 0, 0, 0xFF, 0, 255, 0, 0])
                == [0, 18, 0, 0] + [0x00, 0x40, 0, 0, 0x01, 0x40, 0, 0, 0x04, 0x40, 0, 0, 0xFF, 0x40, 0, 0])
        for refused: [UInt8] in [
            [0xAD, 0, 0, 0, 0, 0, 0, 0x03, 0, 255, 0, 0], [0xAD, 0, 0, 0, 0, 0, 1, 0x00, 0, 255, 0, 0],
            [0xAD, 1, 0, 0, 0, 0, 0, 0x00, 0, 255, 0, 0],
        ] {
            #expect(drive.execute(refused) == .checkCondition)
            #expect(sense() == [5, 0x24, 0])
        }

        // A complete disc of one session and one track, for unrestricted use.
        #expect(
            sent([0x51, 0, 0, 0, 0, 0, 0, 0, 255, 0])
                == [0, 32, 0x0E, 1, 1, 1, 1, 0x20] + [UInt8](repeating: 0, count: 26))
        #expect(sent([0xBD, 0, 0, 0, 0, 0, 0, 0, 0, 255, 0, 0]) == [UInt8](repeating: 0, count: 8))
    }

    @Test func namesItsSpeedAndTakesStreamingRequestsWithinIt() {
        ready()
        let speed: [UInt8] = [0, 0, 0x56, 0x90]
        #expect(
            sent([0xAC, 0x10, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0])
                == [0, 0, 0, 20, 0, 0, 0, 0] + [0, 0, 0, 0] + speed + [0, 0, 0, 63] + speed)
        #expect(sent([0xAC, 0x10, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0]) == [0, 0, 0, 20, 0, 0, 0, 0], "no descriptors")
        #expect(sent([0xAC, 0x12, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0]) == [0, 0, 0, 4, 1, 0, 0, 0], "no exceptions")
        for refused: [UInt8] in [
            [0xAC, 0x14, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0], [0xAC, 0x00, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0],
            [0xAC, 0x10, 0, 0, 0, 0, 0, 0, 0, 1, 3, 0],
        ] {
            #expect(drive.execute(refused) == .checkCondition, "write speeds, a tolerance and a type it lacks")
        }

        func stream(flags: UInt8, last: UInt8 = 63, kilobytes: [UInt8] = [0, 0, 0x10, 0], length: Int = 28) -> Bool {
            let descriptor =
                [flags, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, last] + kilobytes + [0, 0, 0x03, 0xE8]
                + [UInt8](repeating: 0, count: 8)
            guard drive.execute([0xB6, 0, 0, 0, 0, 0, 0, 0, 0, 0, UInt8(length), 0]) == .parameters(length) else {
                return false
            }
            return drive.receive(Data(descriptor.prefix(length)))
        }
        #expect(stream(flags: 0b010), "4096 kB/s, exactly")
        #expect(!stream(flags: 0b010, kilobytes: [0, 1, 0, 0]), "65536 kB/s is more than it reads")
        #expect(sense() == [5, 0x26, 0])
        #expect(!stream(flags: 0b010, last: 64), "a block the disc lacks")
        #expect(stream(flags: 0, last: 64), "as best as possible is no error")
        #expect(stream(flags: 0b100, last: 64), "back to the defaults")
        #expect(!stream(flags: 0, length: 20))
        #expect(sense() == [5, 0x1A, 0])
        #expect(drive.execute([0xB6, 0, 0, 0, 0, 0, 0, 0, 5, 0, 28, 0]) == .checkCondition)
    }

    @Test func locksItsTrayAndNeitherLoadsNorEjects() {
        ready()
        #expect(drive.execute([0x1E, 0, 0, 0, 0b11, 0]) == .good)
        #expect(events(0x02) == [0, 4, 1, 0b0101_0110, 0, 0x80, 0, 0], "persistent prevent")
        #expect(drive.execute([0x1E, 0, 0, 0, 0b10, 0]) == .good)
        #expect(events(0x02) == [0, 4, 1, 0b0101_0110, 0, 0, 0, 0])
        #expect(drive.execute([0x1E, 0, 0, 0, 0b01, 0]) == .good)
        for request: UInt8 in [0b10, 0b11] {
            #expect(drive.execute([0x1B, 0, 0, 0, request, 0]) == .checkCondition)
            #expect(sense() == [5, 0x24, 0])
        }
        #expect(drive.execute([0x1B, 0, 0, 0, 0, 0]) == .good, "Stop")
    }

    @Test func refusesAnImageWithoutASector() throws {
        let empty = FileManager.default.temporaryDirectory.appending(path: "osmates-disc-\(UUID().uuidString).iso")
        try Data(count: 100).write(to: empty)
        defer { try? FileManager.default.removeItem(at: empty) }
        #expect(throws: HypervisorError.self) { try OpticalDrive(image: empty, serial: Self.serial) }
    }
}
