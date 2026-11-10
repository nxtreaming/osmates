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

    // A macOS guest keeps the Mac's names and its paths are POSIX ones; it tells no case apart either.
    @Test func putsFilesInAMacOSGuestUnderTheirNames() async throws {
        let staging = "/private/var/folders/x1/T/OSMates Clipboard"
        guest.clipboardStagingFolder = staging
        host[file: "/Users/dat/Q: why?.txt"] = Data("a".utf8)
        let (copy, _) = try await files.put(["/Users/dat/Q: why?.txt"], origin: .mac, concealed: false) { _ in }
        let tar = try #require(guest.commands.last)
        #expect(tar.arguments == ["osmates-agent", "archive", "extract", staging])
        let name = try #require(copy.paths.first.map(GuestFile.parent).map(GuestFile.lastComponent))
        #expect(copy.paths == ["\(staging)/\(name)/Q: why?.txt"])

        host[file: "/Users/dat/a"] = Data("c".utf8)
        host[file: "/Users/other/A"] = Data("d".utf8)
        await #expect {
            _ = try await files.put(["/Users/dat/a", "/Users/other/A"], origin: .host, concealed: false) { _ in }
        } throws: { error in
            if case .clipboardLeftOut = error as? ServiceError { true } else { false }
        }
    }

    @Test func packsAMacOSGuestsFiles() throws {
        #expect(
            try ClipboardFiles.packing(["/Users/dat/Desktop/a.txt", "/Users/dat/Desktop/b", "/tmp/c"])
                == [
                    "osmates-agent", "archive", "create", "-C", "/Users/dat/Desktop", "a.txt", "b", "-C", "/tmp", "c",
                ])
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

    // Through the call that quarantines them and takes only the listed names; a copy to the guest is not one from it
    // (ADR-0129).
    @Test func copiesToTheMacFromTheGuest() async throws {
        guest.copyInGuest(ClipboardContent(files: ["C:\\Users\\dat\\a.txt", "C:\\Users\\dat\\b"]), fileBytes: 7)
        let clipboard = AgentGuestClipboard(agent: guest, system: .windows)

        _ = try await files.copyToMac(try await clipboard.state(), into: "/tmp/copy") { _ in }
        host[file: "/Users/dat/c.txt"] = Data("c".utf8)
        _ = try await files.put(["/Users/dat/c.txt"], origin: .mac, concealed: false) { _ in }
        _ = try await files.copyIntoGuest(["/Users/dat/c.txt"], shares: nil) { _ in }

        #expect(host.fromGuest.map(\.path) == ["/tmp/copy"])
        #expect(host.fromGuest.map(\.unpacking) == [.items(["a.txt", "b"])])
    }

    @Test func aDragUnpacksFromTheGuest() async throws {
        let file = GuestDraggedFile(path: "C:\\Users\\dat\\Desktop\\report.pdf", isFolder: false, count: 1, bytes: 7)

        let path = try await files.copyDragged(file, into: "/Users/dat/Downloads/.x.partial") { _ in }

        #expect(path == "/Users/dat/Downloads/.x.partial/report.pdf")
        #expect(host.fromGuest.map(\.path) == ["/Users/dat/Downloads/.x.partial"])
        #expect(host.fromGuest.map(\.unpacking) == [.items(["report.pdf"])])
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

    // A file in a share crosses as its path on the share's drive, without a copy (ADR-0043).
    @Test func namesFilesInASharesOnTheGuestsDrive() async throws {
        let shares = SharePaths(
            shares: [SharedFolder(name: "work", folder: URL(filePath: "/Users/dat/work"))], guestRoot: "Z:\\")
        host[file: "/Users/dat/elsewhere.txt"] = Data("e".utf8)
        host[file: "/Users/dat/work/a.txt"] = Data("a".utf8)
        host.addFolder("/Users/dat/work/sub")

        // A folder's file URL ends with a slash.
        let (inShare, _) = try await files.put(
            ["/Users/dat/work/a.txt", "/Users/dat/work/sub/"], shares: shares, origin: .mac, concealed: false
        ) { _ in }
        #expect(inShare.paths == ["Z:\\work\\a.txt", "Z:\\work\\sub"] && inShare.bytes == 0)
        #expect(guest.commands.isEmpty, "nothing is copied")
        #expect(guest.clipboardSets.map(\.content) == [ClipboardContent(files: inShare.paths)])

        let (mixed, _) = try await files.put(
            ["/Users/dat/work/a.txt", "/Users/dat/elsewhere.txt"], shares: shares, origin: .mac, concealed: false
        ) { _ in }
        #expect(mixed.paths.first == "Z:\\work\\a.txt")
        #expect(mixed.paths.last?.hasPrefix(folder) == true && mixed.paths.last?.hasSuffix("\\elsewhere.txt") == true)
        #expect(guest.commands.count == 1)
    }

    // The guest cannot follow a link, nor open a Windows device's name: such a file in a share is copied.
    @Test func copiesAShareFileTheGuestCouldNotOpenThere() async throws {
        let shares = SharePaths(
            shares: [SharedFolder(name: "work", folder: URL(filePath: "/Users/dat/work"))], guestRoot: "Z:\\")
        host.addLink("/Users/dat/work/linked")
        host[file: "/Users/dat/work/linked/a.txt"] = Data("a".utf8)
        host[file: "/Users/dat/work/con/b.txt"] = Data("b".utf8)

        let copy = try await files.copyIntoGuest(
            ["/Users/dat/work/linked/a.txt", "/Users/dat/work/con/b.txt"], shares: shares
        ) { _ in }

        #expect(copy.paths.count == 2 && copy.paths.allSatisfy { $0.hasPrefix(folder) })
        #expect(guest.commands.count == 1)
    }

    // By the names its folders hold, which Explorer gives in capitals.
    @Test func givesTheMacTheSharesOwnPathOfAGuestFileInIt() async throws {
        let shares = SharePaths(
            shares: [SharedFolder(name: "work", folder: URL(filePath: "/Users/dat/work"))], guestRoot: "Z:\\")
        host[file: "/Users/dat/work/Sub/a.txt"] = Data("a".utf8)
        guest.copyInGuest(
            ClipboardContent(files: ["Z:\\WORK\\SUB\\a.txt", "Z:\\work\\link", "C:\\Users\\dat\\b.txt"]),
            fileBytes: 3)
        let clipboard = AgentGuestClipboard(agent: guest, system: .windows)

        let copy = try await files.copyToMac(try await clipboard.state(), into: "/tmp/copy", shares: shares) { _ in }

        // What the host cannot reach through folders only, such as a link, is copied as any other file.
        #expect(copy.paths == ["/Users/dat/work/Sub/a.txt", "/tmp/copy/link", "/tmp/copy/b.txt"])
        let tar = try #require(guest.commands.last)
        #expect(!tar.arguments.contains("a.txt") && tar.arguments.contains("link") && tar.arguments.contains("b.txt"))
    }
}
