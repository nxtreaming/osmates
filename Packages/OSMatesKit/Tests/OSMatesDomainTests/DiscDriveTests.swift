import Foundation
import Testing

@testable import OSMatesDomain

// A disc's rules, names and sentences (ADR-0152).
@Suite struct DiscDriveTests {
    static let disc = URL(filePath: "/Users/me/Downloads/osmdisc1.iso")

    @Test func takesWholeBlocksOfAtLeastOneSector() throws {
        try DiscFile.check(size: 2048)
        try DiscFile.check(size: 4 << 30)
        #expect(throws: DiscRefusal.tooSmall) { try DiscFile.check(size: 0) }
        #expect(throws: DiscRefusal.tooSmall) { try DiscFile.check(size: 1024) }
        #expect(throws: DiscRefusal.notSectorMultiple) { try DiscFile.check(size: 2048 + 100) }
        try DiscFile.check(size: 2048 + 512)
    }

    @Test func namesTheDiscByItsFile() {
        #expect(DiscFile.name(of: Self.disc) == "osmdisc1.iso")
        #expect(DiscChange.insert(Self.disc, drive: 1, force: false).description == "disc osmdisc1.iso in drive 1")
        #expect(DiscChange.eject(drive: 2, force: true).description == "eject drive 2, forced")
        #expect(DiscChange.eject(drive: 1, force: false).forced == .eject(drive: 1, force: true))
        #expect(DiscChange.insert(Self.disc, drive: 1, force: false).disc == Self.disc)
        #expect(DiscChange.eject(drive: 1, force: false).disc == nil)
    }

    @Test func saysEachRefusalByTheFilesName() {
        let link = DiscRefusal.link.sentence(name: "x.iso")
        #expect(link.hasPrefix("x.iso is a link") && link.contains("choose the file itself"))
        #expect(DiscRefusal.otherVolume.sentence(name: "x.iso").contains("copy it there first"))
        #expect(
            DiscRefusal.askingPermission(folder: "Downloads").sentence(name: "x.iso")
                == "macOS is asking whether OSMates may read Downloads: answer it, then insert the disc again.")
        #expect(DiscRefusal.askingPermission(folder: "Downloads").isTemporary)
        #expect(!DiscRefusal.protected.isTemporary)
        for refusal: DiscRefusal in [
            .link, .notRegular, .tooSmall, .notSectorMultiple, .protected, .otherVolume, .missing, .unreadable("EIO"),
        ] {
            #expect(refusal.sentence(name: "x.iso").hasPrefix("x.iso "), "\(refusal)")
            #expect(!refusal.description.contains("x.iso"))
        }
    }

    @Test func keepsDrivesToFiveAbsoluteFiles() throws {
        try DiscDrive.validate(Array(repeating: DiscDrive(), count: 5))
        #expect(throws: DiscDriveError.tooMany(6)) { try DiscDrive.validate(Array(repeating: DiscDrive(), count: 6)) }
        #expect(throws: DiscDriveError.self) { try DiscDrive.check(URL(string: "https://example.com/x.iso")!) }
        try DiscDrive.check(Self.disc)
        #expect(DiscDrive(isRequired: true).required && !DiscDrive().required)
    }

    @Test func roundTripsAChange() throws {
        for change: DiscChange in [.insert(Self.disc, drive: 2, force: true), .eject(drive: 1, force: false)] {
            #expect(try JSONDecoder().decode(DiscChange.self, from: JSONEncoder().encode(change)) == change)
            let setting = MachineSettingChange.disc(change)
            #expect(
                try JSONDecoder().decode(MachineSettingChange.self, from: JSONEncoder().encode(setting)) == setting)
        }
    }
}
