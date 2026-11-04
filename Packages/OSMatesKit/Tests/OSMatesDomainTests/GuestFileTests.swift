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
                process: "9f86d081884c7d65", data: Data(count: GuestProcessLimits.maximumChunk + 1), offset: 0,
                closing: false, wait: .zero
            ).validate()
        }
        #expect(throws: GuestRequestError.invalidOffset(.max)) {
            try GuestRequest.writeInput(
                process: "9f86d081884c7d65", data: Data(count: 2), offset: .max, closing: false, wait: .zero
            ).validate()
        }
        #expect(throws: GuestRequestError.noProgram) {
            try GuestRequest.startProcess(GuestProcessRequest([]), id: "9f86d081884c7d65", again: false).validate()
        }
        for id in ["", "9F86D081884C7D65", "9f86d081884c7d6", "../x"] {
            #expect(throws: GuestRequestError.invalidProcess(id)) {
                try GuestRequest.startProcess(GuestProcessRequest(["true"]), id: id, again: false).validate()
            }
        }
        let fullwidth = "9f86d081884c7d6\u{FF15}"
        #expect(throws: GuestRequestError.invalidProcess(fullwidth)) {
            try GuestRequest.waitForProcess(process: fullwidth, wait: .seconds(1)).validate()
        }
    }

    // The host's ids are 16 lowercase hexadecimal digits from 64 random bits (ADR-0071).
    @Test func makesProcessIdsTheAgentTakes() {
        let ids = (0..<100).map { _ in GuestProcessID.makeProcess() }
        #expect(ids.allSatisfy(GuestProcessID.isAgentID))
        #expect(Set(ids).count == ids.count)
    }

    // What can be sent again, and what waits for a paused guest; signals go once (ADR-0071).
    @Test func namesTheRequestsThatCanBeSentAgain() {
        let start = GuestRequest.startProcess(GuestProcessRequest(["true"]), id: "9f86d081884c7d65", again: false)
        let again = GuestRequest.startProcess(GuestProcessRequest(["true"]), id: "9f86d081884c7d65", again: true)
        let output = GuestRequest.readOutput(
            process: "9f86d081884c7d65", stream: .standardOutput, offset: 0, length: 1, wait: .seconds(10))
        let signal = GuestRequest.signalProcess(process: "9f86d081884c7d65", signal: .kill)
        #expect(start.isRepeatable && again.isRepeatable && output.isRepeatable)
        #expect(!signal.isRepeatable && !GuestRequest.info.isRepeatable)
        #expect(!start.continuesAProcess && again.continuesAProcess && signal.continuesAProcess)
        #expect(output.answerBound == .seconds(10) + .seconds(20) + .seconds(10))
        #expect(start.answerBound == .seconds(10) + .seconds(90) + .seconds(10))
        #expect(GuestRequest.info.answerBound == .seconds(180) + .seconds(30) + .seconds(10))
    }

    // The agent gives its helper 10 s to start and the wait plus 5 s to answer, and the host waits longer (ADR-0145).
    @Test func boundsALoginFocusRead() throws {
        #expect(throws: GuestRequestError.invalidWait(.seconds(11))) {
            try GuestRequest.loginFocus(wait: .seconds(11)).validate()
        }
        #expect(throws: GuestRequestError.invalidWait(.milliseconds(-1))) {
            try GuestRequest.loginFocus(wait: .milliseconds(-1)).validate()
        }
        try GuestRequest.loginFocus(wait: LoginFocus.maximumWait).validate()
        let read = GuestRequest.loginFocus(wait: .seconds(3))
        #expect(read.replyDeadline == .seconds(3) + .seconds(20))
        #expect(!read.isRepeatable && !read.continuesAProcess)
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
        #expect(JobID("job-012345678\u{FF19}ab") == nil, "a fullwidth 9")
        #expect(JobID("job-012345678\u{FF19}") == nil, "a fullwidth 9 in 16 bytes")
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
