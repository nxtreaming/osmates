import Foundation
import Testing

@testable import OSMatesDomain

@Suite struct GuestFileTests {
    @Test(arguments: ["/etc/hosts", "C:\\Users\\dat\\notes.txt", "c:/Users/dat/", "\\\\server\\share\\notes.txt"])
    func takesAbsolutePathsOfEitherSystem(_ path: String) throws {
        try GuestFile.validate(path: path)
    }

    // A drive without a root, or a root without a drive, is relative in Windows.
    @Test(arguments: ["notes.txt", "./notes.txt", "C:notes.txt", "\\Users\\dat", "1:/notes.txt"])
    func refusesRelativePaths(_ path: String) {
        #expect(throws: GuestRequestError.relativePath(path)) { try GuestFile.validate(path: path) }
    }

    @Test func splitsWindowsPathsOnEitherSlash() {
        #expect(GuestFile.lastComponent(of: "C:\\Users\\Public\\big.bin") == "big.bin")
        #expect(GuestFile.lastComponent(of: "C:/Users/Public\\big.bin") == "big.bin")
        #expect(GuestFile.lastComponent(of: "/var/log/a\\b") == "a\\b", "a POSIX name may hold a backslash")
        #expect(GuestFile.isFolder("C:\\Users\\Public\\"))
        #expect(GuestFile.isFolder("/home/dat/"))
        #expect(!GuestFile.isFolder("/home/dat\\"))
    }
}

@Suite struct GuestPathTests {
    @Test(arguments: [
        ("/var/log/syslog", "/var/log"), ("/var/log/", "/var"), ("/etc", "/"),
        ("C:\\Users\\Public\\x", "C:\\Users\\Public"),
        ("C:\\x", "C:\\"), ("C:/Users/x", "C:/Users"), ("\\\\server\\share\\x", "\\\\server\\share"),
    ])
    func findsTheParent(path: String, parent: String) {
        #expect(GuestFile.parent(of: path) == parent)
    }

    @Test func appendsWithTheSystemsSeparator() {
        #expect(GuestFile.appending("a.txt", to: "/home/dat") == "/home/dat/a.txt")
        #expect(GuestFile.appending("a.txt", to: "/home/dat/") == "/home/dat/a.txt")
        #expect(GuestFile.appending("a.txt", to: "C:\\Users\\Public") == "C:\\Users\\Public\\a.txt")
    }
}

@Suite struct GuestRequestTests {
    @Test func checksProcessIdsWaitsAndChunks() {
        #expect(throws: GuestRequestError.invalidProcess("../x")) {
            try GuestRequest.waitForProcess(process: "../x", wait: .seconds(1)).validate()
        }
        #expect(throws: GuestRequestError.invalidWait(.seconds(11))) {
            try GuestRequest.waitForProcess(process: "9f86d081884c7d65", wait: .seconds(11)).validate()
        }
        #expect(throws: GuestRequestError.chunkTooLarge(GuestProcessLimits.maximumChunk + 1)) {
            try GuestRequest.writeInput(
                process: "9f86d081884c7d65", data: Data(count: GuestProcessLimits.maximumChunk + 1), closing: false,
                wait: .zero
            ).validate()
        }
        #expect(throws: GuestRequestError.noProgram) {
            try GuestRequest.startProcess(GuestProcessRequest([])).validate()
        }
    }

    @Test func checksClipboardReadsAndStages() {
        let chunk = ClipboardLimits.maximumChunk
        for length in [0, chunk + 1] {
            #expect(throws: GuestRequestError.invalidReadLength(length)) {
                try GuestRequest.readClipboard(part: .text, sequence: 1, offset: 0, length: length).validate()
            }
        }
        #expect(throws: GuestRequestError.chunkTooLarge(chunk + 1)) {
            try GuestRequest.stageClipboard(stage: 1, offset: 0, total: 1 << 20, data: Data(count: chunk + 1))
                .validate()
        }
        let stage = UInt64(ClipboardLimits.maximumStage)
        for (offset, total, count) in [(0, 8, 0), (0, stage + 1, 1), (6, 8, 4), (.max, 8, 1)] as [(UInt64, UInt64, Int)]
        {
            #expect(throws: GuestRequestError.invalidStage(offset: offset, total: total)) {
                try GuestRequest.stageClipboard(stage: 1, offset: offset, total: total, data: Data(count: count))
                    .validate()
            }
        }
        #expect(throws: Never.self) {
            try GuestRequest.stageClipboard(stage: 1, offset: 4, total: 8, data: Data(count: 4)).validate()
        }
    }

    @Test func writesProcessIdsWithTheirMachine() throws {
        let machine = VirtualMachineID()
        let id = GuestProcessID(machine: machine, process: "9f86d081884c7d65")

        #expect(GuestProcessID(id.description) == id)
        #expect(GuestProcessID("not-a-machine/9f86") == nil)
    }
}

@Suite struct JobIDTests {
    @Test func roundTripsAndRefusesOtherText() throws {
        let id = JobID()

        #expect(JobID(id.description) == id)
        #expect(try JSONDecoder().decode(JobID.self, from: JSONEncoder().encode(id)) == id)
        #expect(JobID("job-XYZ") == nil)
        #expect(JobID("task-1a2b3c4d5e6f") == nil)
    }

    @Test func summariesLeaveOutPasswords() {
        let request = JobRequest.createMachine(
            MachineRequest(
                name: "win", image: "windows", cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
                password: "hunter2"))

        #expect(!request.summary.contains("hunter2"))
        #expect(request.summary == "Create win from windows")
    }
}
