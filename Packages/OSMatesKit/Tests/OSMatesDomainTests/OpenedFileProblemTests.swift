import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// A file opened with OSMates or dropped on it that starts nothing says why on the creator's first step, under the
// form's file row or under a creation's interruption (ADR-0122).
@Suite struct OpenedFileProblemTests {
    static let all: [OpenedFileProblem] = [
        .notInstallationFile, .notWindowsMedia, .notBootableISO(DiskImageProblem.x86Only.description), .wrongKind(.iso),
        .wrongKind(.ipsw), .wrongKind(.diskImage),
    ]

    @Test func eachNamesTheFileAndIsAWrongFileWithoutActions() {
        for problem in Self.all {
            let explanation = problem.explanation(file: "notes.txt")
            #expect(explanation.problem.description.hasPrefix("notes.txt "), "\(problem)")
            #expect(explanation.kind == .wrongInput, "\(problem)")
            #expect(explanation.actions.isEmpty && explanation.code == nil, "\(problem)")
            #expect(explanation.suggestion?.isEmpty == false, "\(problem)")
        }
    }

    @Test func aFileOfNoKindNamesNoDiskFormat() {
        let text = OpenedFileProblem.notInstallationFile.explanation(file: "notes.txt").description
        #expect(text.hasPrefix("notes.txt is neither an ISO image nor an IPSW file."))
        for word in ["qcow2", "RAW", "ASIF", "Disk Image"] {
            #expect(!text.contains(word), "\(word)")
        }
    }

    @Test func anISOWithoutWindowsSaysSoAndWhereLinuxComesFrom() {
        let explanation = OpenedFileProblem.notWindowsMedia.explanation(file: "debian.iso")
        #expect(
            explanation.problem.description
                == "debian.iso is not an ISO image of Windows: OSMates finds no Windows Setup in it.")
        #expect(explanation.suggestion?.contains("Linux from an ISO File") == true)
    }

    // An ISO the firmware would not start a Linux machine from says why with the reading's words (ADR-0204).
    @Test func anISOWithoutAnArm64LoaderGivesTheReadingsReason() {
        let explanation = OpenedFileProblem.notBootableISO(DiskImageProblem.x86Only.description)
            .explanation(file: "ubuntu-amd64.iso")
        #expect(
            explanation.problem.description
                == "ubuntu-amd64.iso holds no Windows Setup, and a Linux machine would not start from it: "
                + DiskImageProblem.x86Only.description)
        #expect(explanation.suggestion?.contains("arm64 (aarch64)") == true)
    }

    @Test func anotherKindSaysWhatTheSystemInstallsFrom() {
        #expect(
            OpenedFileProblem.wrongKind(.iso).explanation(file: "fake.ipsw").description
                == "fake.ipsw is not an ISO image. Windows installs from Microsoft's ISO image of Windows 11 for Arm.")
        #expect(
            OpenedFileProblem.wrongKind(.ipsw).explanation(file: "notes.txt").description
                == "notes.txt is not an IPSW file. macOS installs from an IPSW file.")
        #expect(
            OpenedFileProblem.wrongKind(.diskImage).explanation(file: "win.iso").description
                == "win.iso is not a disk image. Linux from a Disk Image takes a qcow2, RAW or ASIF file.")
    }

    // ADR-0104 point 2.
    @Test func noneNamesAnOSMatesCommandFlagOrTool() throws {
        let vocabulary = try ReferenceVocabulary(repository: ReferenceVocabulary.repository(of: #filePath))
        for problem in Self.all {
            let words = problem.explanation(file: "a.iso").description
            #expect(vocabulary.ownWords(in: words).isEmpty, "\(problem): \(words)")
        }
    }
}
