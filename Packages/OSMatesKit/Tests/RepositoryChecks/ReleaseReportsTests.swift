import Foundation
import Testing

// scripts/release/release.sh checks that only the app carries OSMatesReports (ADR-0126 point 2).
@Suite(.timeLimit(.minutes(1))) struct ReleaseReportsTests {
    // The five programs, then the framework they all load, whose modules are in every process (ADR-0220).
    static let programs = [
        "OSMates.app/Contents/MacOS/OSMates", "OSMates.app/Contents/Helpers/osmatesd",
        "OSMates.app/Contents/Helpers/osmates", "OSMates.app/Contents/Helpers/osmates-remoted",
        "OSMates.app/Contents/Helpers/OSMatesWorker.app/Contents/MacOS/OSMatesWorker",
        "OSMates.app/Contents/Frameworks/OSMatesCore.framework/Versions/A/OSMatesCore",
    ]

    // A release folder whose programs are text, each holding the module's name or not; the app holds the Info.plist key
    // it reads whatever it carries.
    static func app(carrying: Set<String>) throws -> URL {
        let folder = try ReleaseNotesTests.folder()
        for program in programs {
            let file = folder.appending(path: program)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            var text = carrying.contains(program) ? "$s14OSMatesReports16FileReportOutboxVMn" : "$s13OSMatesDomain"
            if program == programs[0] {
                text += " OSMatesReportsURL"
            }
            try Data(text.utf8).write(to: file)
        }
        return folder
    }

    @Test func acceptsTheAppAlone() throws {
        let folder = try Self.app(carrying: [Self.programs[0]])
        defer { try? FileManager.default.removeItem(at: folder) }
        let outcome = try ReleaseNotesTests.release("check_reports_reach \"$OUT/OSMates.app\"", in: folder)
        #expect(outcome.status == 0, "\(outcome.error)")
    }

    @Test(arguments: programs.dropFirst())
    func refusesAnotherProgramThatCarriesIt(_ program: String) throws {
        let folder = try Self.app(carrying: [Self.programs[0], program])
        defer { try? FileManager.default.removeItem(at: folder) }
        let outcome = try ReleaseNotesTests.release("check_reports_reach \"$OUT/OSMates.app\"", in: folder)
        #expect(outcome.status == 1 && outcome.error.contains("carries OSMatesReports"), "\(outcome.error)")
    }

    @Test func refusesAnAppWithoutIt() throws {
        let folder = try Self.app(carrying: [])
        defer { try? FileManager.default.removeItem(at: folder) }
        let outcome = try ReleaseNotesTests.release("check_reports_reach \"$OUT/OSMates.app\"", in: folder)
        #expect(outcome.status == 1 && outcome.error.contains("does not carry OSMatesReports"), "\(outcome.error)")
    }
}
