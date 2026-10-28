import Foundation
import OSMatesDomain
import Testing

// Shares as a machine keeps them, and the paths inside them as the Mac and the guest name them (ADR-0043).
@Suite struct SharedFolderTests {
    static let work = SharedFolder(name: "work", folder: URL(filePath: "/Users/dat/work"))

    @Test(arguments: ["work", "My Files", "build_2026", "v1.2", "Tài liệu", String(repeating: "x", count: 64)])
    func takesWindowsNames(name: String) throws {
        try SharedFolder.validate(name: name)
    }

    // FUSE takes a name of up to 255 bytes: 64 letters of 4 bytes are 256, and combining marks make one letter of
    // hundreds.
    @Test(arguments: [
        "", " work", "work ", ".work", "work.", "a/b", "a\\b", "a:b", "a*b", "CON", "con", "NUL.txt", "LPT1", "COM9",
        String(repeating: "x", count: 65), String(repeating: "\u{20000}", count: 64),
        "a" + String(repeating: "\u{301}", count: 200),
    ])
    func refusesOtherNames(name: String) {
        #expect(throws: SharedFolderError.invalidName(name)) { try SharedFolder.validate(name: name) }
    }

    @Test(arguments: ["/", "/Users/dat/work/", "/Users/dat/../work", "/Users/./dat"])
    func refusesFoldersThatAreNotPlainAbsolutePaths(path: String) {
        let share = SharedFolder(name: "work", folder: URL(filePath: path))
        #expect(throws: SharedFolderError.self) { try share.validate() }
    }

    // By their names, without the disk, which would give /tmp for /private/tmp, an existing folder's short name.
    @Test func readsPathsByTheirNames() throws {
        let temporary = URL.temporaryDirectory.path(percentEncoded: false)
        let folder = URL(filePath: String(temporary.dropLast()))
        let share = SharedFolder(name: "temporary", folder: folder)
        try share.validate()
        let inner = SharedFolder(name: "inner", folder: folder.appending(path: "inner"))
        #expect(throws: SharedFolderError.overlapping("temporary", "inner")) {
            try SharedFolder.validate([share, inner])
        }
        let paths = SharePaths(shares: [share], guestRoot: "Z:\\")
        #expect(
            paths.guestPath(of: folder.appending(path: "a.txt").path(percentEncoded: false))?.path
                == "Z:\\temporary\\a.txt")
    }

    @Test func refusesAFolderThatIsNoFileURL() throws {
        let relative = try #require(URL(string: "relative/path"))
        #expect(throws: SharedFolderError.self) { try SharedFolder(name: "work", folder: relative).validate() }
    }

    @Test func refusesDuplicatesOverlapsAndTooMany() throws {
        try SharedFolder.validate([Self.work, SharedFolder(name: "docs", folder: URL(filePath: "/Users/dat/docs"))])
        #expect(throws: SharedFolderError.duplicateName("WORK")) {
            try SharedFolder.validate([Self.work, SharedFolder(name: "WORK", folder: URL(filePath: "/Volumes/x"))])
        }
        #expect(throws: SharedFolderError.overlapping("work", "all")) {
            try SharedFolder.validate([Self.work, SharedFolder(name: "all", folder: URL(filePath: "/Users"))])
        }
        #expect(throws: SharedFolderError.overlapping("work", "same")) {
            try SharedFolder.validate([Self.work, SharedFolder(name: "same", folder: URL(filePath: "/users/DAT/work"))])
        }
        #expect(!Self.work.overlaps(URL(filePath: "/Users/dat/workshop")))
        let many = (0...SharedFolder.limit).map { SharedFolder(name: "s\($0)", folder: URL(filePath: "/s\($0)")) }
        #expect(throws: SharedFolderError.tooMany(SharedFolder.limit + 1)) { try SharedFolder.validate(many) }
    }

    @Test func keepsTheLibraryAndTheImageCacheOutOfShares() throws {
        let protected = [
            URL(filePath: "/Users/dat/Library/Application Support/OSMates/Machines"),
            URL(filePath: "/Users/dat/Library/Caches/OSMates/Images"),
        ]
        try SharedFolder.validate([Self.work], outside: protected)
        for path in [
            "/Users/dat", "/Users/dat/Library/Application Support/OSMates/Machines/x.osmate",
            "/Users/dat/Library/Caches",
            "/users/DAT/library/caches/osmates/images/edk2",
        ] {
            #expect(throws: SharedFolderError.protectedFolder(path)) {
                try SharedFolder.validate([SharedFolder(name: "home", folder: URL(filePath: path))], outside: protected)
            }
        }
        #expect(SharedFolderError.protectedFolder("/x").description.contains("OSMates' own files"))
    }

    @Test func machinesHaveNoSharesUnlessGiven() throws {
        let machine = MachineConfiguration(
            name: "win", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: nil, account: GuestAccount(user: "dat"))
        #expect(machine.shares.isEmpty)
        var shared = machine
        shared.shares = [Self.work]
        try shared.validate()
        let spec = shared.spec(in: MachineBundle(library: URL(filePath: "/Machines"), id: shared.id))
        #expect(spec.shares == [Self.work])
        let decoded = try MachineConfiguration.decode(try shared.encoded())
        #expect(decoded.shares == [Self.work])
    }

    // Shares validate the same on both engines (ADR-0082).
    @Test(arguments: [GuestOperatingSystem.linux, .macOS])
    func takesSharesOnVirtualizationMachines(system: GuestOperatingSystem) throws {
        var machine = MachineConfiguration(
            name: "vm", operatingSystem: system, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, network: nil,
            display: DisplaySpec(width: 1920, height: 1200), account: GuestAccount(user: "dat"))
        machine.shares = [Self.work]
        try machine.validate()
        let spec = machine.spec(in: MachineBundle(library: URL(filePath: "/Machines"), id: machine.id))
        try spec.validate()
        #expect(spec.shares == [Self.work])
    }

    @Test func aShareSendsTheMacsChangesUnlessAskedNot() throws {
        #expect(Self.work.events)
        let quiet = SharedFolder(name: "quiet", folder: URL(filePath: "/Users/dat/quiet"), events: false)
        let decoded = try JSONDecoder().decode(SharedFolder.self, from: try JSONEncoder().encode(quiet))
        #expect(decoded == quiet && !decoded.events)
        #expect(MachineSettingChange.share(quiet).description.contains("without events"))
    }

    @Test func mapsMacPathsInsideASharesToTheGuestsDrive() {
        let paths = SharePaths(
            shares: [Self.work, SharedFolder(name: "Docs", folder: URL(filePath: "/Volumes/Data/docs"))],
            guestRoot: "Z:\\")
        #expect(paths.guestPath(of: "/Users/dat/work/a/b.txt")?.path == "Z:\\work\\a\\b.txt")
        #expect(paths.guestPath(of: "/Users/dat/work/a/b.txt")?.share == Self.work)
        #expect(paths.guestPath(of: "/Users/dat/work")?.path == "Z:\\work")
        let docs = paths.guestPath(of: "/volumes/data/DOCS/Báo cáo.txt")
        #expect(docs?.path == "Z:\\Docs\\Báo cáo.txt" && docs?.share.name == "Docs")
        #expect(paths.guestPath(of: "/Users/dat/workshop/a") == nil, "outside the shares")
        #expect(paths.guestPath(of: "/Users/dat/work/a:b") == nil, "a name Windows cannot hold")
        #expect(paths.guestPath(of: "/Users/dat/work/trailing.") == nil)
        for device in ["CON", "aux.txt", "lpt1", "COM9.log"] {
            #expect(paths.guestPath(of: "/Users/dat/work/\(device)/a") == nil, "\(device) is a Windows device")
        }
        #expect(SharePaths(shares: [Self.work], guestRoot: "Z:").guestPath(of: "/Users/dat/work/a") == nil)
    }

    @Test func mapsGuestPathsOnTheDriveToTheMac() {
        let paths = SharePaths(shares: [Self.work], guestRoot: "Z:\\")
        #expect(paths.macPath(of: "Z:\\work\\a\\b.txt")?.path == "/Users/dat/work/a/b.txt")
        #expect(paths.macPath(of: "z:\\WORK\\a")?.path == "/Users/dat/work/a")
        #expect(paths.macPath(of: "Z:\\work")?.path == "/Users/dat/work")
        // The guest is untrusted.
        for path in [
            "Z:\\work\\..\\..\\etc", "Z:\\work\\.\\a", "Z:\\work\\a/../../b", "Z:\\other\\a", "C:\\work\\a",
            "Z:\\work\\", "Z:\\work\\a\u{0}b", "Z:\\",
        ] {
            #expect(paths.macPath(of: path) == nil, "\(path)")
        }
    }
}
