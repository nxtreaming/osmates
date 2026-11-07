import Foundation
import OSMatesDomain
import XCTest

// A machine's bundle and disk as osmatesd keeps them, a disk written in so many pieces that osmatesd offers to compact
// it (ADR-0053), and the Info inspector, which an earlier run may have left hidden.
enum MachineOverviewUITestSupport {
    static func bundle(of name: String) throws -> URL {
        let id = try XCTUnwrap(UITestSupport.listing().machines.first { $0.status.name == name }?.status.id)
        return URL.applicationSupportDirectory.appending(
            path: "OSMates/Machines/\(id).osmate", directoryHint: .isDirectory)
    }

    // A block every 128 KiB in the upper half of a new machine's 8 GiB disk, which its image left empty: each is an
    // APFS extent of its own, so past 20,000 of them and 4 a MiB of data osmatesd counts the disk as fragmented. The
    // machine is never started.
    static func fragmentDisk(of name: String, pieces: UInt64 = 30_000) throws {
        let disk = try bundle(of: name).appending(path: "disk.img")
        let handle = try FileHandle(forWritingTo: disk)
        defer { try? handle.close() }
        let block = Data(repeating: 0x5A, count: 4096)
        for piece in 0..<pieces {
            try handle.seek(toOffset: (4 << 30) + piece * (128 << 10))
            try handle.write(contentsOf: block)
        }
        try handle.synchronize()
    }

    static func info(of name: String) throws -> MachineInfo {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(
            MachineInfo.self, from: Data(UITestSupport.osmates("vm", "info", name, "--json").utf8))
    }

    static func jobs(of name: String) throws -> [JobStatus] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode([JobStatus].self, from: Data(UITestSupport.osmates("job", "list", "--json").utf8))
            .filter { $0.machine == name }
    }

    // The selected machine's System row, with the inspector shown by its toolbar button when it was hidden.
    @MainActor
    static func inspectorSystem(in app: XCUIApplication) -> XCUIElement {
        let system = app.descendants(matching: .any)["info.system"].firstMatch
        let button = app.buttons["toolbar.inspector"]
        XCTAssertTrue(button.waitForExistence(timeout: 5), "the toolbar's Inspector button")
        if !system.waitForExistence(timeout: 2) {
            button.click()
        }
        XCTAssertTrue(system.waitForExistence(timeout: 5), "the Info inspector's System row")
        return system
    }
}
