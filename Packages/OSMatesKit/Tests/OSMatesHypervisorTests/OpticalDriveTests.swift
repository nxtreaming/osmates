import Foundation
import Synchronization
import Testing

@testable import OSMatesHypervisor

// Sends the drive command descriptor blocks as a transport does; the disc is 64 blocks that start with their number,
// and another is 32.
@Suite final class OpticalDriveTests {
    static let blocks = 64
    static let serial = "0123456789AB"
    let image: URL
    let other: URL
    let clock = Clock()
    let drive: OpticalDrive

    // The time the drive's timers run on.
    final class Clock: Sendable {
        let time = Mutex(ContinuousClock.now)

        var now: () -> ContinuousClock.Instant {
            { [self] in time.withLock { $0 } }
        }
    }

    init() throws {
        image = try TestDiscs.image(blocks: Self.blocks)
        other = try TestDiscs.image(blocks: 32)
        drive = OpticalDrive(disc: try TestDiscs.disc(image), serial: Self.serial, now: clock.now)
    }

    deinit {
        try? FileManager.default.removeItem(at: image)
        try? FileManager.default.removeItem(at: other)
    }

    func emptyDrive() -> OpticalDrive {
        OpticalDrive(disc: nil, serial: Self.serial, now: clock.now)
    }

    // MARK: - Initiator

    func sent(_ cdb: [UInt8], to drive: OpticalDrive? = nil) -> [UInt8]? {
        guard case .data(let data) = (drive ?? self.drive).execute(cdb) else { return nil }
        return [UInt8](data)
    }

    // Sense key, additional sense code and qualifier of the last failure.
    func sense(of drive: OpticalDrive? = nil) -> [UInt8] {
        let data = sent([0x03, 0, 0, 0, 18, 0], to: drive) ?? []
        return data.count == 18 ? [data[2], data[12], data[13]] : []
    }

    // Takes the two unit attention conditions of a reset.
    func ready() {
        #expect(sense() == [6, 0x29, 0])
        #expect(sense() == [6, 0x28, 0])
    }

    func events(_ classes: UInt8, length: UInt8 = 8, of drive: OpticalDrive? = nil) -> [UInt8]? {
        sent([0x4A, 1, 0, 0, classes, 0, 0, 0, length, 0], to: drive)
    }

    // The media class's event and media status, which also takes the event.
    func media(of drive: OpticalDrive? = nil) -> [UInt8]? {
        events(0x10, of: drive).map { Array($0[4...5]) }
    }

    static let testUnitReady: [UInt8] = [0x00, 0, 0, 0, 0, 0]
    static let eject: [UInt8] = [0x1B, 0, 0, 0, 0b10, 0]
    static let noMedium: [UInt8] = [2, 0x3A, 1]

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
        #expect(blocks.withUnsafeMutableBytes { drive.disc?.read(at: 5 * 2048, into: $0) == true })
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
        #expect(features(all).map(\.code) == [0x0000, 0x0001, 0x0002, 0x0003, 0x0010, 0x001F, 0x0100, 0x0105, 0x0107])
        for (code, flags) in features(all) {
            let discs = [0x0010, 0x001F, 0x0107].contains(code)
            #expect(flags == (discs ? 0b01 : 0b11), "feature \(code): the disc's are current, never persistent")
        }
        #expect(
            sent([0x46, 2, 0x00, 0x03, 0, 0, 0, 0, 255, 0]).map { Array($0[8...]) } == [
                0, 0x03, 0x0B, 4, 0x09, 0, 0, 0,
            ],
            "Removable Medium: a slot that ejects and locks, and does not load")

        #expect(
            sent([0x46, 2, 0x00, 0x10, 0, 0, 0, 0, 255, 0])
                == [0, 0, 0, 16, 0, 0, 0x00, 0x10] + [0x00, 0x10, 0x01, 8, 0, 0, 0x08, 0, 0x00, 0x10, 0x01, 0])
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

    // MARK: - The disc comes and goes (ADR-0152)

    @Test func anEmptyDriveIsNotReady() throws {
        let empty = emptyDrive()
        #expect(empty.execute(Self.testUnitReady) == .checkCondition)
        #expect(sense(of: empty) == [6, 0x29, 0], "the reset alone, no medium change")
        for cdb: [UInt8] in [
            Self.testUnitReady, [0x28, 0, 0, 0, 0, 0, 0, 0, 1, 0], [0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0],
            [0x43, 0, 0, 0, 0, 0, 0, 0, 255, 0], [0xA8, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0],
            [0x51, 0, 0, 0, 0, 0, 0, 0, 255, 0], [0xAD, 0, 0, 0, 0, 0, 0, 0x00, 0x08, 0x04, 0, 0],
            [0xAC, 0x10, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0], [0xB6, 0, 0, 0, 0, 0, 0, 0, 0, 0, 28, 0],
        ] {
            #expect(empty.execute(cdb) == .checkCondition, "\(cdb[0])")
            #expect(sense(of: empty) == Self.noMedium, "medium not present, tray closed")
        }
        #expect(sent([0x12, 0, 0, 0, 255, 0], to: empty)?.count == 74)
        #expect(sent([0x46, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0], to: empty) != nil)
        #expect(sent([0x5A, 0, 0x3F, 0, 0, 0, 0, 0, 255, 0], to: empty)?.count == 44)
        #expect(media(of: empty) == [0, 0], "no event, no media")
    }

    @Test func anEmptyDriveHasNoCurrentProfile() throws {
        let all = try #require(sent([0x46, 0, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0], to: emptyDrive()))
        #expect(Array(all[6..<8]) == [0, 0], "no current profile")
        #expect(Array(all[8..<16]) == [0, 0, 0x03, 4, 0x00, 0x10, 0x00, 0], "DVD-ROM, not current")
        for (code, flags) in features(all) {
            #expect(flags == ([0x0010, 0x001F, 0x0107].contains(code) ? 0 : 0b11), "feature \(code)")
        }
    }

    // RT 1: only the features current now, with or without a disc.
    @Test func theCurrentFeaturesFollowTheDisc() throws {
        let empty = try #require(sent([0x46, 1, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0], to: emptyDrive()))
        #expect(features(empty).map(\.code) == [0x0000, 0x0001, 0x0002, 0x0003, 0x0100, 0x0105])
        #expect(Array(empty[..<4]) == [0, 0, 0, UInt8(empty.count - 4)])
        ready()
        let loaded = try #require(sent([0x46, 1, 0, 0, 0, 0, 0, 0xFF, 0xFF, 0]))
        #expect(
            features(loaded).map(\.code) == [0x0000, 0x0001, 0x0002, 0x0003, 0x0010, 0x001F, 0x0100, 0x0105, 0x0107])
        #expect(features(loaded).allSatisfy { $0.flags & 0b01 != 0 })
        #expect(
            sent([0x46, 1, 0x00, 0x10, 0, 0, 0, 0, 0xFF, 0xFF], to: emptyDrive()).map { features($0).map(\.code) }
                == [0x0100, 0x0105], "from Random Readable on, none of the disc's")
    }

    // Each feature descriptor's code and its Persistent and Current bits.
    func features(_ configuration: [UInt8]) -> [(code: Int, flags: UInt8)] {
        var found: [(code: Int, flags: UInt8)] = []
        var offset = 8
        while offset + 4 <= configuration.count {
            found.append(
                (Int(configuration[offset]) << 8 | Int(configuration[offset + 1]), configuration[offset + 2] & 0b11))
            offset += 4 + Int(configuration[offset + 3])
        }
        return found
    }

    @Test func anInsertReportsNewMediaAndAUnitAttention() throws {
        let empty = emptyDrive()
        #expect(sense(of: empty) == [6, 0x29, 0])
        empty.insert(try TestDiscs.disc(image))
        #expect(media(of: empty) == [2, 0x02], "new media, present")
        #expect(empty.execute(Self.testUnitReady) == .checkCondition)
        #expect(sense(of: empty) == [6, 0x28, 0], "not ready to ready change")
        #expect(empty.execute(Self.testUnitReady) == .good)
        #expect(sent([0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0], to: empty) == [0, 0, 0, 63, 0, 0, 0x08, 0])
    }

    @Test func aRemovalReportsMediaRemoval() {
        ready()
        _ = media()
        #expect(drive.eject(force: false) == .ejected)
        #expect(drive.disc == nil)
        #expect(media() == [3, 0], "media removal, none present")
        #expect(drive.execute(Self.testUnitReady) == .checkCondition)
        #expect(sense() == Self.noMedium)
        #expect(drive.eject(force: false) == .empty)
    }

    @Test func aChangeReportsNewMedia() throws {
        ready()
        _ = media()
        drive.insert(try TestDiscs.disc(other))
        #expect(media() == [2, 0x02])
        #expect(drive.execute(Self.testUnitReady) == .checkCondition)
        #expect(sense() == [6, 0x28, 0])
        #expect(sent([0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0]) == [0, 0, 0, 31, 0, 0, 0x08, 0], "the new disc's 32 blocks")
    }

    @Test func mediaStatusFollowsTheDisc() throws {
        #expect(media() == [2, 0x02])
        #expect(media() == [0, 0x02])
        _ = drive.eject(force: false)
        _ = media()
        #expect(media() == [0, 0])
        drive.insert(try TestDiscs.disc(image))
        _ = media()
        #expect(media() == [0, 0x02])
    }

    @Test func theGuestEjectsAnUnlockedDisc() throws {
        ready()
        _ = media()
        let ejected = try #require(drive.disc)
        #expect(drive.execute(Self.eject) == .good)
        #expect(drive.disc == nil)
        #expect(drive.takeGuestEjection() === ejected, "the very disc that left")
        #expect(drive.takeGuestEjection() == nil, "told once")
        #expect(media() == [3, 0])
        #expect(drive.execute(Self.eject) == .good, "an empty drive's eject")
        #expect(drive.takeGuestEjection() == nil)
    }

    @Test(arguments: [UInt8(0b01), 0b11])
    func aPreventedEjectIsRefused(prevent: UInt8) {
        ready()
        #expect(drive.execute([0x1E, 0, 0, 0, prevent, 0]) == .good)
        #expect(drive.isRemovalPrevented)
        #expect(drive.execute(Self.eject) == .checkCondition)
        #expect(sense() == [5, 0x53, 2], "medium removal prevented")
        #expect(drive.disc != nil && drive.takeGuestEjection() == nil)
        #expect(drive.execute([0x1E, 0, 0, 0, prevent & 0b10, 0]) == .good, "allowed again")
        #expect(drive.execute(Self.eject) == .good)
        #expect(drive.disc == nil)
    }

    @Test func persistentPreventReportsAnOperationalChangeAndOutlivesAnAllow() {
        ready()
        #expect(drive.execute([0x1E, 0, 0, 0, 0b11, 0]) == .good)
        #expect(events(0x02) == [0, 4, 1, 0b0101_0110, 0, 0x80, 0, 0], "persistent prevent")
        #expect(drive.execute([0x1E, 0, 0, 0, 0b00, 0]) == .good)
        #expect(drive.isRemovalPrevented, "a plain allow leaves the persistent prevent")
        #expect(drive.execute([0x1E, 0, 0, 0, 0b10, 0]) == .good)
        #expect(events(0x02) == [0, 4, 1, 0b0101_0110, 0, 0, 0, 0])
        #expect(!drive.isRemovalPrevented)
    }

    @Test func loadIsInvalid() {
        ready()
        for cdb: [UInt8] in [[0x1B, 0, 0, 0, 0b11, 0], [0x1B, 0, 0, 1, 0, 0], [0x1B, 0, 0, 0, 0b100, 0]] {
            #expect(drive.execute(cdb) == .checkCondition, "a load, or a format layer")
            #expect(sense() == [5, 0x24, 0])
        }
        #expect(drive.disc != nil)
        #expect(drive.execute([0x1B, 0, 0, 0, 0, 0]) == .good, "Stop")
    }

    @Test func aHeldDiscGetsAnEjectRequest() {
        ready()
        _ = media()
        #expect(drive.execute([0x1E, 0, 0, 0, 1, 0]) == .good)
        #expect(drive.eject(force: false) == .askedGuest)
        #expect(drive.disc != nil)
        #expect(media() == [1, 0x02], "eject request, still present")
        #expect(drive.execute(Self.testUnitReady) == .good, "nothing else changed")
    }

    @Test func aForcedRemovalKeepsTheGuestsLock() {
        ready()
        _ = media()
        #expect(drive.execute([0x1E, 0, 0, 0, 1, 0]) == .good)
        #expect(drive.eject(force: true) == .ejected)
        #expect(drive.disc == nil && drive.isRemovalPrevented)
        #expect(media() == [3, 0])
        #expect(drive.execute(Self.eject) == .checkCondition, "the guest's own count still says locked")
        #expect(sense() == [5, 0x53, 2])
    }

    @Test func aResetKeepsTheDisc() {
        ready()
        _ = media()
        #expect(drive.execute([0x1E, 0, 0, 0, 1, 0]) == .good)
        drive.reset()
        ready()
        #expect(drive.disc != nil && !drive.isRemovalPrevented)
        #expect(media() == [2, 0x02])
        #expect(drive.execute(Self.testUnitReady) == .good)
    }

    @Test func aResetOfAnEmptyDriveReportsNoMedia() {
        let empty = emptyDrive()
        empty.reset()
        #expect(sense(of: empty) == [6, 0x29, 0])
        #expect(empty.execute(Self.testUnitReady) == .checkCondition)
        #expect(sense(of: empty) == Self.noMedium)
        #expect(media(of: empty) == [0, 0])
    }

    @Test func restoresTheSameDiscAsSaved() throws {
        ready()
        _ = media()
        let saved = drive.saved
        #expect(saved.disc == 64)
        let restored = OpticalDrive(disc: try TestDiscs.disc(image), serial: Self.serial, now: clock.now)
        try restored.restore(saved)
        #expect(media(of: restored) == [0, 0x02])
        #expect(restored.execute(Self.testUnitReady) == .good)
    }

    @Test func restoresAMissingDiscAsARemoval() throws {
        ready()
        _ = media()
        let restored = emptyDrive()
        try restored.restore(drive.saved)
        #expect(media(of: restored) == [3, 0])
        #expect(restored.execute(Self.testUnitReady) == .checkCondition)
        #expect(sense(of: restored) == Self.noMedium)
    }

    @Test func restoresAnotherDiscAsAChange() throws {
        ready()
        _ = media()
        let restored = OpticalDrive(disc: try TestDiscs.disc(other), serial: Self.serial, now: clock.now)
        try restored.restore(drive.saved)
        #expect(media(of: restored) == [2, 0x02])
        #expect(restored.execute(Self.testUnitReady) == .checkCondition)
        #expect(sense(of: restored) == [6, 0x28, 0])
        #expect(sent([0x25, 0, 0, 0, 0, 0, 0, 0, 0, 0], to: restored) == [0, 0, 0, 31, 0, 0, 0x08, 0])
    }

    @Test func restoresADiscInsertedSinceAsAChange() throws {
        let empty = emptyDrive()
        #expect(sense(of: empty) == [6, 0x29, 0])
        let saved = empty.saved
        #expect(saved.disc == nil)
        let restored = OpticalDrive(disc: try TestDiscs.disc(image), serial: Self.serial, now: clock.now)
        try restored.restore(saved)
        #expect(media(of: restored) == [2, 0x02])
        #expect(restored.execute(Self.testUnitReady) == .checkCondition)
        #expect(sense(of: restored) == [6, 0x28, 0])
        #expect(restored.execute(Self.testUnitReady) == .good)
    }
}
