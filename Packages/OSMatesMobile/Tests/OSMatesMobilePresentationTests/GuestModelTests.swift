import Foundation
import OSMatesMobileApplication
import OSMatesMobileDomain
import OSMatesMobileTesting
import Testing

@testable import OSMatesMobilePresentation

@Suite(.timeLimit(.minutes(1))) struct GuestModelTests {
    let connector = ScriptedConnector()
    let shells = FakeShells()
    let clock = ManualClock()
    let reference = MachineReference(macID: "studio", machineID: "m1")
    let link = FakeLink(machines: [MachineSummary(id: "m1", name: "Debian", state: .running)])
    let size = TerminalSize(columns: 80, rows: 24)
    let downloads = MachinePlace(.downloads)

    func library() async throws -> LibraryModel {
        let library = LibraryModel(
            desk: QuestionDesk(
                MacLibrary(
                    store: MemoryStore([.sample()]), connector: connector, paths: FakePaths(), clock: clock)),
            shells: shells)
        library.start()
        connector.answer(link)
        link.send(.caughtUp)
        #expect(try await eventually { library.isCurrent("studio") })
        return library
    }

    func temporary(_ name: String, _ text: String) throws -> URL {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: name)
        try Data(text.utf8).write(to: file)
        return file
    }

    // MARK: - Files

    @Test func aFolderIsReadPageByPage() async throws {
        let library = try await library()
        link.set(files: ["a", "b", "c"].map { MachineFile(name: $0, kind: .file) }, in: downloads)
        let model = FilesModel(reference, in: downloads, library: library)
        #expect(model.page == .loading)
        await model.read()
        #expect(model.files?.map(\.name) == ["a", "b"] && model.hasMore)
        await model.readMore()
        #expect(model.files?.map(\.name) == ["a", "b", "c"] && !model.hasMore)
        await library.stop()
    }

    @Test func aFolderThatIsGoneSaysSo() async throws {
        let library = try await library()
        let model = FilesModel(reference, in: downloads, library: library)
        await model.read()
        guard case .failed(let failure) = model.page else {
            Issue.record("it was read")
            return
        }
        #expect(failure.isRefusal(MacProblem.noSuchFile))
        await library.stop()
    }

    @Test func aSentFileLeavesTheListAndTheDevice() async throws {
        let library = try await library()
        let transfers = library.transfers
        let picked = try temporary("notes.txt", "hello")
        transfers.send(picked, to: downloads, of: reference)
        #expect(try await eventually { transfers.sentCount == 1 })
        #expect(transfers.all.isEmpty)
        #expect(link.uploads.map(\.name) == ["notes.txt"] && link.uploads[0].data == Data("hello".utf8))
        // The person's own document stays.
        #expect(FileManager.default.fileExists(atPath: picked.path(percentEncoded: false)))
        await library.stop()
    }

    @Test func aRetryAfterALostAnswerSendsTheSameKey() async throws {
        let library = try await library()
        let transfers = library.transfers
        link.answerTransfers(
            .failure(.mac(.unreachable)),
            .failure(.mac(.refused(MacProblem(code: MacProblem.insufficientSpace, title: "Full.")))), .success(()))
        transfers.send(try temporary("notes.txt", "hello"), to: downloads, of: reference)
        for count in 1...2 {
            #expect(try await eventually { link.uploads.count == count && !transfers.isBusy })
            let failed = try #require(transfers.all.first)
            transfers.retry(failed.id)
        }
        #expect(try await eventually { transfers.sentCount == 1 })
        let keys = link.uploads.map(\.key)
        #expect(keys.count == 3 && keys[0] == keys[1] && keys[1] != keys[2])
        await library.stop()
    }

    @Test func aFileThatArrivedIsHereUntilItIsRemoved() async throws {
        let library = try await library()
        let transfers = library.transfers
        let file = MachineFile(name: "build.log", kind: .file, sizeBytes: 9)
        link.answerTransfers(.failure(.mac(.unreachable)), .success(()))
        transfers.get(file, from: downloads, of: reference)
        #expect(try await eventually { transfers.all.first?.isUnderWay == false })
        let failed = try #require(transfers.transfer(of: file, in: downloads, of: reference))
        #expect(failed.state == .failed(.mac(.unreachable)) && failed.progress.tag == "v1")
        transfers.retry(failed.id)
        #expect(try await eventually { transfers.all.first?.isUnderWay == false })
        #expect(link.continued == [nil, "v1"])
        guard case .arrived(let copy) = transfers.all.first?.state else {
            Issue.record("it didn't arrive")
            return
        }
        #expect(copy.lastPathComponent == "build.log")
        #expect(try String(contentsOf: copy, encoding: .utf8) == "build.log")
        transfers.remove(failed.id)
        #expect(!FileManager.default.fileExists(atPath: copy.path(percentEncoded: false)))
        await library.stop()
    }

    @Test func aCancelledTransferLetsTheNextOneGo() async throws {
        let library = try await library()
        let transfers = library.transfers
        link.holdNextTransfer()
        transfers.get(MachineFile(name: "first.iso", kind: .file, sizeBytes: 10), from: downloads, of: reference)
        transfers.get(MachineFile(name: "second.iso", kind: .file), from: downloads, of: reference)
        #expect(try await eventually { transfers.all.first?.progress.bytes ?? 0 > 0 })
        #expect(transfers.all.map(\.state) == [.running, .waiting])
        transfers.remove(try #require(transfers.all.first).id)
        #expect(
            try await eventually {
                if case .arrived = transfers.all.first?.state {
                    transfers.all.first?.name == "second.iso"
                } else {
                    false
                }
            })
        await library.stop()
    }

    // MARK: - Terminal

    func terminal(_ library: LibraryModel) -> TerminalModel { TerminalModel(reference, in: library) }

    @Test func aShellOpensOnceTheSizeIsKnown() async throws {
        let library = try await library()
        let model = terminal(library)
        var printed = ""
        model.show = { printed += String(decoding: $0, as: UTF8.self) }
        model.open()
        #expect(shells.opened.isEmpty)
        model.fit(size)
        #expect(try await eventually { model.phase == .open })
        let shell = try #require(shells.opened.first)
        shell.print("$ ")
        #expect(try await eventually { printed == "$ " })
        model.fit(TerminalSize(columns: 40, rows: 20))
        model.write(Data("ls\r".utf8))
        #expect(shell.sizes == [size, TerminalSize(columns: 40, rows: 20)] && shell.written == Data("ls\r".utf8))
        shell.end(.exited(1))
        #expect(try await eventually { model.phase == .over(.exited(1)) })
        await library.stop()
    }

    static let noAgent = MacFailure.refused(MacProblem(code: MacProblem.guestUnavailable, title: "No agent."))

    @Test func aShellWaitsForAMachineThatJustStarted() async throws {
        let library = try await library()
        let model = terminal(library)
        link.set(guestAgent: .starting)
        link.answerTerminals(.failure(Self.noAgent), .failure(Self.noAgent))
        model.fit(size)
        for _ in 0..<2 {
            while await clock.nextSleep() != .seconds(2) {}
            #expect(model.phase == .opening)
            clock.advance(by: .seconds(2))
        }
        #expect(try await eventually { model.phase == .open })
        await library.stop()
    }

    @Test func aShellDoesNotWaitForAnAgentThatIsMissing() async throws {
        let library = try await library()
        let model = terminal(library)
        link.answerTerminals(.failure(Self.noAgent))
        model.fit(size)
        #expect(
            try await eventually {
                if case .over(.refused(let problem)) = model.phase {
                    problem.code == MacProblem.guestUnavailable
                } else {
                    false
                }
            })
        await library.stop()
    }

    @Test func aShellThatNeverOpenedWasNotLost() async throws {
        let library = try await library()
        let model = terminal(library)
        shells.refuse(.ended(.lost))
        model.fit(size)
        #expect(try await eventually { model.phase == .over(.failed) })
        #expect(!model.didOpen)
        await library.stop()
    }

    @Test func aLostShellIsReplacedOnlyWhenAsked() async throws {
        let library = try await library()
        let model = terminal(library)
        model.fit(size)
        #expect(try await eventually { model.phase == .open })
        shells.opened.first?.end(.lost)
        #expect(try await eventually { model.phase == .over(.lost) })
        model.didWake()
        #expect(model.phase == .over(.lost) && shells.opened.count == 1)
        model.open()
        #expect(try await eventually { model.phase == .open && shells.opened.count == 2 })
        model.close()
        #expect(shells.opened.last?.isClosed == true)
        await library.stop()
    }

    @Test func aShellThatNeverOpenedIsTriedWhenTheMacIsBack() async throws {
        let library = try await library()
        link.answerTerminals(.failure(.unreachable))
        let model = terminal(library)
        model.fit(size)
        #expect(try await eventually { model.phase == .over(.mac(.unreachable)) })
        model.didWake()
        #expect(try await eventually { model.phase == .open })
        model.close()
        await library.stop()
    }

    @Test func newHostKeysNeedThePersonsYes() async throws {
        let library = try await library()
        let changed = MacFailure.refused(
            MacProblem(code: MacProblem.hostKeyChanged, title: "Other keys.", fingerprints: ["SHA256:new"]))
        link.answerTerminals(.failure(changed))
        link.refuseHostKeys(.keys(.cancelled))
        let model = terminal(library)
        model.fit(size)
        #expect(try await eventually { model.phase == .over(.newHostKeys(["SHA256:new"])) })
        await model.acceptHostKeys(reason: "why")
        #expect(model.phase == .over(.newHostKeys(["SHA256:new"])) && model.refusal == nil)
        await model.acceptHostKeys(reason: "why")
        #expect(try await eventually { model.phase == .open })
        #expect(link.acceptedKeys == [["SHA256:new"], ["SHA256:new"]])
        model.close()
        await library.stop()
    }

    @Test func eachRefusalHasItsEnding() async throws {
        let library = try await library()
        let sshOff = MacProblem(code: MacProblem.sshOff, title: "Off.")
        link.answerTerminals(
            .failure(.refused(MacProblem(code: MacProblem.machineNotRunning, title: ""))),
            .failure(.refused(sshOff)))
        let model = terminal(library)
        model.fit(size)
        #expect(try await eventually { model.phase == .over(.machineOff) })
        model.open()
        #expect(try await eventually { model.phase == .over(.refused(sshOff)) })
        shells.refuse(.otherHost, .notAdmitted)
        model.open()
        #expect(try await eventually { model.phase == .over(.otherHost) })
        model.open()
        #expect(try await eventually { model.phase == .over(.notAdmitted) })
        await library.stop()
    }

    @Test func anOpenShellKeepsTheAppAtWork() async throws {
        let library = try await library()
        #expect(!library.isWorking)
        let model = terminal(library)
        model.fit(size)
        #expect(try await eventually { model.phase == .open })
        #expect(library.isWorking)
        model.close()
        #expect(!library.isWorking)
        await library.stop()
    }

    @Test func aKeyIsWhatATerminalSends() {
        func sent(_ key: Keystroke, control: Bool = false, alt: Bool = false, application: Bool = false) -> String {
            String(
                decoding: key.bytes(isControl: control, isAlt: alt, isApplication: application), as: UTF8.self
            ).replacing("\u{1B}", with: "^")
        }
        #expect(sent(.up) == "^[A" && sent(.up, application: true) == "^OA")
        #expect(sent(.right, control: true, application: true) == "^[1;5C" && sent(.left, alt: true) == "^[1;3D")
        #expect(sent(.end) == "^[F" && sent(.pageUp) == "^[5~" && sent(.forwardDelete, control: true) == "^[3;5~")
        #expect(sent(.function(1)) == "^OP" && sent(.function(4), alt: true) == "^[1;3S")
        #expect(sent(.function(5)) == "^[15~" && sent(.function(12)) == "^[24~")
        #expect(sent(.escape) == "^" && sent(.tab) == "\t" && sent(.backTab) == "^[Z")
        #expect(sent(.escape, alt: true) == "^^" && sent(.tab, alt: true) == "^\t")
    }

    @Test func pastedTextCannotEndItsOwnBrackets() {
        #expect(PastedText("a\r\nb\nc").bytes(isBracketed: false) == Data("a\rb\rc".utf8))
        let bracketed = PastedText("ls\u{1B}[201~\nrm").bytes(isBracketed: true)
        #expect(bracketed == Data("\u{1B}[200~ls[201~\rrm\u{1B}[201~".utf8))
    }
}
