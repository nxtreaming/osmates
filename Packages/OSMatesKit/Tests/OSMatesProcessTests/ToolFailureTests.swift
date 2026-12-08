import Foundation
import OSMatesProcess
import Testing

// A tool's failure keeps the command, how it ended and what it said, whatever a caller's rule reads of it (ADR-0244).
@Suite(.timeLimit(.minutes(1))) struct ToolFailureTests {
    static let shell = URL(filePath: "/bin/sh")

    func failure(_ script: String, within limit: Duration = .seconds(30), quotesOutput: Bool = true) async
        -> ToolFailure?
    {
        do {
            _ = try await ChildProcess.succeeding(
                Self.shell, ["-c", script], quotesOutput: quotesOutput, within: limit)
            return nil
        } catch let failure as ToolFailure {
            return failure
        } catch {
            Issue.record("\(error)")
            return nil
        }
    }

    @Test func aRunThatExitsWithZeroIsNoFailure() async throws {
        let ran = try await ChildProcess.succeeding(Self.shell, ["-c", "echo done"], within: .seconds(30))
        #expect(String(decoding: ran.output, as: UTF8.self) == "done\n")
    }

    @Test func anExitKeepsTheCommandTheStatusAndStandardError() async {
        let failure = await failure("echo printed; echo 'Error: Resource busy' >&2; exit 3")
        #expect(failure?.command == "/bin/sh -c 'echo printed; echo '\\''Error: Resource busy'\\'' >&2; exit 3'")
        #expect(failure?.end == .exited(3))
        #expect(failure?.said == "Error: Resource busy")
        #expect(
            failure?.description
                == "/bin/sh -c 'echo printed; echo '\\''Error: Resource busy'\\'' >&2; exit 3' exited with status 3: "
                + "Error: Resource busy")
    }

    // diskutil and docker-credential-helpers say why on standard output when standard error is empty.
    @Test func aToolThatSaysWhyOnStandardOutputIsHeard() async {
        #expect(await failure("echo 'Error: Failed to mount'; exit 1")?.said == "Error: Failed to mount")
    }

    @Test func outputThatMayHoldASecretIsNotQuoted() async {
        let failure = await failure("echo '-----BEGIN PRIVATE KEY-----'; exit 1", quotesOutput: false)
        #expect(failure?.said == "")
        #expect(failure?.description.hasSuffix("exited with status 1.") == true)
    }

    @Test func aSignalAndALimitAreSaidAsSuch() async {
        #expect(await failure("kill -9 $$")?.end == .signalled(9))
        let late = await failure("exec sleep 30", within: .seconds(1))
        #expect(late?.end == .timedOut(.seconds(1)))
        #expect(late?.description == "/bin/sh -c 'exec sleep 30' did not finish within 1 second and was ended.")
    }

    @Test func whatItSaidIsCut() async {
        let failure = await failure("yes xy | head -c 5000 >&2; exit 1")
        #expect(failure?.said.utf8.count == ToolFailure.kept)
    }

    @Test func aShownCommandNamesTheFailure() async {
        do {
            _ = try await ChildProcess.succeeding(
                URL(filePath: "/nonexistent/git"), ["status"], shown: "git status", within: .seconds(30))
            Issue.record("it ran")
        } catch let failure as ToolFailure {
            #expect(failure.command == "git status")
            #expect(failure.description.hasPrefix("git status could not start: "))
        } catch {
            Issue.record("\(error)")
        }
    }

    @Test func wordsAreQuotedAsAShellTakesThem() {
        #expect(ToolFailure.command(["diskutil", "eject", "/dev/disk9"]) == "diskutil eject /dev/disk9")
        #expect(
            ToolFailure.command(["ssh-keygen", "-N", "", "-C", "osmates dev"]) == "ssh-keygen -N '' -C 'osmates dev'")
        #expect(ToolFailure.command(["echo", "it's"]) == #"echo 'it'\''s'"#)
        #expect(ToolFailure.command(["ls", "/Volumes/Été"]) == "ls '/Volumes/Été'")
    }

    // Any catch-all that reads localizedDescription keeps the whole failure.
    @Test func itsLocalizedDescriptionIsTheFailure() {
        let failure = ToolFailure(command: "hdiutil makehybrid", end: .exited(1), said: "hdiutil: create failed")
        #expect(
            (failure as any Error).localizedDescription
                == "hdiutil makehybrid exited with status 1: hdiutil: create failed")
    }
}
