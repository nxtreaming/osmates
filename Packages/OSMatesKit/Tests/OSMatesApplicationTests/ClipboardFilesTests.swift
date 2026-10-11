import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

@Suite(.timeLimit(.minutes(1))) struct ClipboardFilesTests {
    let guest = FakeGuestAgent { command in
        GuestCommandResult(
            exitCode: 0, standardOutput: command.arguments.contains("create") ? Data("archive".utf8) : Data())
    }
    let host = FakeHostFileSystem()
    let folder = FakeGuestAgent.clipboardFolder

    var files: ClipboardFiles {
        ClipboardFiles(clipboard: AgentGuestClipboard(agent: guest, system: .windows), host: host)
    }

    // The guest's clipboard is empty while the files unpack, and then holds them.
    @Test func putsFilesOnTheGuestsClipboardAsTheUser() async throws {
        host[file: "/Users/dat/Ghi chú.txt"] = Data("note".utf8)
        host.addFolder("/Users/dat/Photos", size: 20, count: 4)

        let (copy, sequence) = try await files.put(
            ["/Users/dat/Ghi chú.txt", "/Users/dat/Photos"], origin: .mac, concealed: true
        ) { _ in }

        let tar = try #require(guest.commands.last)
        #expect(tar.runsOnDesktop)
        #expect(tar.arguments == ["osmates-agent", "archive", "extract", folder])
        let name = try #require(copy.paths.first.map(GuestFile.parent).map(GuestFile.lastComponent))
        #expect(
            tar.standardInput
                == Data("tar of /Users/dat/Ghi chú.txt, /Users/dat/Photos under \(name)".utf8))
        #expect(copy.paths == ["\(folder)\\\(name)\\Ghi chú.txt", "\(folder)\\\(name)\\Photos"])
        #expect(copy.bytes == UInt64(tar.standardInput?.count ?? 0))
        #expect(guest.clipboardSets.map(\.content) == [ClipboardContent(), ClipboardContent(files: copy.paths)])
        #expect(guest.clipboardSets.map(\.origin) == [.mac, .mac])
        #expect(guest.clipboardSets.map(\.concealed) == [false, true])
        #expect(sequence == guest.clipboardSequence)
    }

    // As the agent's archive names them; a name Windows cannot hold is left out before anything changes.
    @Test func namesTheFilesAsWindowsDoes() async throws {
        host[file: "/Users/dat/Q: why?.txt"] = Data("a".utf8)
        let (copy, _) = try await files.put(["/Users/dat/Q: why?.txt"], origin: .host, concealed: false) { _ in }
        #expect(copy.paths.first?.hasSuffix("\\Q_ why_.txt") == true)
        host[file: "/Users/dat/Ba\u{301}o.txt"] = Data("e".utf8)
        let (composed, _) = try await files.put(["/Users/dat/Ba\u{301}o.txt"], origin: .host, concealed: false) { _ in }
        #expect(
            composed.paths.first?.unicodeScalars.suffix(7).map(\.value)
                == Array("B\u{e1}o.txt".unicodeScalars.map(\.value)))

        host[file: "/Users/dat/NUL.txt"] = Data("b".utf8)
        host[file: "/Users/dat/a"] = Data("c".utf8)
        host[file: "/Users/other/A"] = Data("d".utf8)
        let sets = guest.clipboardSets.count
        for paths in [["/Users/dat/NUL.txt"], ["/Users/dat/a", "/Users/other/A"]] {
            await #expect {
                _ = try await files.put(paths, origin: .host, concealed: false) { _ in }
            } throws: { error in
                if case .clipboardLeftOut = error as? ServiceError { true } else { false }
            }
        }
        #expect(guest.clipboardSets.count == sets, "the guest's clipboard stays as it was")
    }

    @Test func copiesGuestFilesToTheMac() async throws {
        guest.copyInGuest(
            ClipboardContent(files: ["C:\\Users\\dat\\Desktop\\a.txt", "C:\\Users\\dat\\Desktop\\b", "D:\\c.png"]),
            fileBytes: 7)
        let clipboard = AgentGuestClipboard(agent: guest, system: .windows)

        let copy = try await files.copyToMac(try await clipboard.state(), into: "/tmp/copy") { _ in }

        let tar = try #require(guest.commands.last)
        #expect(tar.runsOnDesktop)
        #expect(
            tar.arguments == [
                "osmates-agent", "archive", "create", "-C", "C:\\Users\\dat\\Desktop", "a.txt", "b", "-C", "D:\\",
                "c.png",
            ])
        #expect(copy.paths == ["/tmp/copy/a.txt", "/tmp/copy/b", "/tmp/copy/c.png"])
        #expect(host.extracted(into: "/tmp/copy") == Data("archive".utf8))
    }

    // A link the guest sent would lead a program given the files to a file of the Mac's.
    @Test func refusesLinksFromTheGuest() async throws {
        guest.copyInGuest(ClipboardContent(files: ["C:\\Users\\dat\\report.pdf"]), fileBytes: 7)
        let state = try await AgentGuestClipboard(agent: guest, system: .windows).state()
        host.unpackedLink = "report.pdf"

        await #expect {
            _ = try await files.copyToMac(state, into: "/tmp/copy") { _ in }
        } throws: { error in
            if case .guestRequestFailed = error as? ServiceError { true } else { false }
        }
    }

    @Test func stopsAtTheCap() async throws {
        guest.copyInGuest(
            ClipboardContent(files: ["C:\\Users\\dat\\big.iso"]), fileBytes: ClipboardLimits.maximumFileBytes + 1)
        let state = try await AgentGuestClipboard(agent: guest, system: .windows).state()
        await #expect {
            _ = try await files.copyToMac(state, into: "/tmp/copy") { _ in }
        } throws: { error in
            if case .clipboardLeftOut = error as? ServiceError { true } else { false }
        }

        host.addFolder("/Users/dat/many", size: 1, count: ClipboardLimits.maximumFiles + 1)
        await #expect {
            _ = try await files.put(["/Users/dat/many"], origin: .host, concealed: false) { _ in }
        } throws: { error in
            if case .clipboardLeftOut = error as? ServiceError { true } else { false }
        }
        #expect(guest.commands.isEmpty && guest.clipboardSets.isEmpty, "nothing is copied")
        #expect(host.extracted(into: "/tmp/copy") == nil)
    }

    // The guest is untrusted: what it lists must be files it can hand over, each by its own name.
    @Test func refusesWhatTheGuestCouldNotMeanAsFiles() throws {
        for paths in [["C:\\a\\.."], ["relative"], ["C:\\a\\x", "D:\\X"], ["C:\\a\\-C"], [String]()] {
            #expect(throws: ServiceError.self) { try ClipboardFiles.packing(paths) }
        }
        let long = (0..<400).map { "C:\\Users\\dat\\\(String(repeating: "n", count: 100))\($0)" }
        #expect(throws: ServiceError.self) { try ClipboardFiles.packing(long) }
    }
}
