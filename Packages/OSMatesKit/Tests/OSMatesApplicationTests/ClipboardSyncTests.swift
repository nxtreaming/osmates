import Foundation
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesApplication

final class Presses: Sendable {
    private let counts = Mutex<[Int]>([])

    func record(_ count: Int) {
        counts.withLock { $0.append(count) }
    }

    var all: [Int] {
        counts.withLock { $0 }
    }
}

// What the guest's archive does as it runs, set by a test after the agent is made.
final class Hook: Sendable {
    private let action = Mutex<(@Sendable () -> Void)?>(nil)

    func set(_ action: @escaping @Sendable () -> Void) {
        self.action.withLock { $0 = action }
    }

    func run() {
        action.withLock { $0 }?()
    }
}

@Suite(.timeLimit(.minutes(1))) struct ClipboardSyncTests {
    let guest = FakeGuestAgent()
    let pasteboard = FakeHostPasteboard()
    let files = FakeHostFileSystem()
    let folder = "/tmp/OSMates Clipboard/machine"
    // How many clipboard sets the guest had when each paste shortcut was pressed.
    let presses = Presses()

    func makeSync(
        _ sharing: ClipboardSharing = .both, guest: FakeGuestAgent? = nil, system: GuestOperatingSystem = .windows
    ) async -> ClipboardSync {
        let guest = guest ?? self.guest
        let presses = presses
        let sync = ClipboardSync(
            sharing: sharing, host: ClipboardHost(pasteboard: pasteboard, files: files, folder: folder),
            guest: { AgentGuestClipboard(agent: guest, system: system) },
            pressPaste: { presses.record(guest.clipboardSets.count) },
            timing: ClipboardSync.Timing(watch: .milliseconds(20), retry: .milliseconds(5)))
        await sync.observe(agentIsReady: true, user: "dat")
        return sync
    }

    var pressed: [Int] {
        presses.all
    }

    // Long enough for a few watches, after which nothing should have happened.
    func settle() async throws {
        try await Task.sleep(for: .milliseconds(100))
    }

    func pasted(_ content: ClipboardContent, changeCount: Int = 5, concealed: Bool = false) -> PastedContent {
        PastedContent(content: content, isConcealed: concealed, changeCount: changeCount)
    }

    static func image(width: UInt32 = 2, height: UInt32 = 2) throws -> ClipboardImage {
        var data = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13])
        data.append(contentsOf: Array("IHDR".utf8))
        for value in [width, height] {
            withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
        }
        return try ClipboardImage(png: data)
    }

    // MARK: - Mac to guest

    @Test func pastesFromTheMacOnCommandV() async throws {
        let sync = await makeSync()

        await sync.paste(pasted(ClipboardContent(text: "Xin chào\nViệt Nam")))

        let set = try #require(guest.clipboardSets.last)
        #expect(set.content.text == "Xin chào\r\nViệt Nam")
        #expect(set.origin == .mac && !set.concealed)
        #expect(pressed == [1], "the shortcut is pressed after the set")
        #expect(await sync.status.lastCarry?.direction == .toGuest)
        #expect(await sync.status.lastCarry?.parts == [.text])
    }

    @Test func pastesOnlyWhenTheGuestStillHoldsWhatTheMacGot() async throws {
        let sync = await makeSync()

        await sync.paste(pasted(ClipboardContent(text: "once"), changeCount: 7))
        await sync.paste(pasted(ClipboardContent(text: "once"), changeCount: 7))
        #expect(guest.clipboardSets.count == 1)
        #expect(pressed == [1, 1])

        guest.copyInGuest(ClipboardContent(text: "the guest's"))
        await sync.paste(pasted(ClipboardContent(text: "once"), changeCount: 7))
        #expect(guest.clipboardSets.count == 2)
        #expect(pressed == [1, 1, 2])

        // A sequence alone does not tell the content: a restarted helper may give an old one to an agent's text.
        guest.replaceClipboard(with: ClipboardContent(text: "an agent's"), origin: .host, at: guest.clipboardSequence)
        await sync.paste(pasted(ClipboardContent(text: "once"), changeCount: 7))
        #expect(guest.clipboardSets.count == 3)
        #expect(pressed == [1, 1, 2, 3])
    }

    // What the Mac got from the guest goes back with the shortcut alone, until the person copies on the Mac.
    @Test func pastesBackWhatTheMacGotFromTheGuest() async throws {
        let sync = await makeSync()
        await sync.windowBecameKey()
        try await settle()
        guest.copyInGuest(ClipboardContent(text: "from the guest"))
        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) { pasteboard.writes.count == 1 }

        await sync.paste(
            pasted(ClipboardContent(text: "from the guest"), changeCount: pasteboard.writes[0].changeCount))
        #expect(guest.clipboardSets.isEmpty && pressed == [0])

        let copied = pasteboard.copyOnTheMac()
        await sync.paste(pasted(ClipboardContent(text: "the Mac's"), changeCount: copied))
        let set = try #require(guest.clipboardSets.last)
        #expect(set.origin == .mac && set.content.text == "the Mac's" && pressed == [0, 1])
    }

    // The guest's clipboard is empty while the files copy, and the shortcut waits for them.
    @Test func pastesFilesAfterTheyArrive() async throws {
        files[file: "/Users/dat/Ảnh.png"] = Data("pixels".utf8)
        files.addFolder("/Users/dat/project", size: 10, count: 3)
        let sync = await makeSync()

        await sync.paste(pasted(ClipboardContent(files: ["/Users/dat/Ảnh.png", "/Users/dat/project"])))

        let sets = guest.clipboardSets
        #expect(sets.count == 2)
        #expect(sets.first?.content == ClipboardContent())
        let paths = try #require(sets.last?.content.files)
        #expect(paths.count == 2 && paths.allSatisfy { $0.hasPrefix(FakeGuestAgent.clipboardFolder + "\\") })
        #expect(paths.first?.hasSuffix("\\Ảnh.png") == true && paths.last?.hasSuffix("\\project") == true)
        let tar = try #require(guest.commands.last)
        #expect(tar.arguments == ["osmates-agent", "archive", "extract", FakeGuestAgent.clipboardFolder])
        #expect(tar.runsOnDesktop)
        #expect(tar.standardInput.map { String(decoding: $0, as: UTF8.self) }?.contains("Ảnh.png") == true)
        #expect(pressed == [2])
    }

    // A file in a share crosses as its path, both ways, without a copy (ADR-0043).
    @Test func carriesFilesInASharesAsTheirPaths() async throws {
        let shares = SharePaths(
            shares: [SharedFolder(name: "work", folder: URL(filePath: "/Users/dat/work"))], guestRoot: "Z:\\")
        files[file: "/Users/dat/work/a.txt"] = Data("a".utf8)
        files[file: "/Users/dat/work/b.txt"] = Data("b".utf8)
        let sync = ClipboardSync(
            sharing: .both, host: ClipboardHost(pasteboard: pasteboard, files: files, folder: folder),
            guest: { [guest] in AgentGuestClipboard(agent: guest, system: .windows) }, pressPaste: {},
            shares: { _ in shares }, timing: ClipboardSync.Timing(watch: .milliseconds(20), retry: .milliseconds(5)))
        await sync.observe(agentIsReady: true, user: "dat")

        await sync.paste(pasted(ClipboardContent(files: ["/Users/dat/work/a.txt"])))
        #expect(guest.clipboardSets.map(\.content) == [ClipboardContent(files: ["Z:\\work\\a.txt"])])
        #expect(guest.commands.isEmpty)

        await sync.windowBecameKey()
        try await settle()
        guest.copyInGuest(ClipboardContent(files: ["Z:\\work\\b.txt"]), fileBytes: 1)
        try await settle()
        await sync.windowResignedKey()
        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) { pasteboard.writes.count == 1 }
        #expect(pasteboard.writes.first?.content.files == ["/Users/dat/work/b.txt"])
        #expect(guest.commands.isEmpty, "nothing is packed")
    }

    @Test func refusesFilesOverTheCapBeforeCopying() async throws {
        files.addFolder("/Users/dat/big", size: 10, count: ClipboardLimits.maximumFiles + 1)
        let sync = await makeSync()

        await sync.paste(pasted(ClipboardContent(files: ["/Users/dat/big"])))

        #expect(guest.commands.isEmpty, "no tar ran")
        #expect(guest.clipboardSets.map(\.content) == [ClipboardContent()])
        #expect(pressed.isEmpty)
        #expect(await sync.status.lastCarry?.leftOut.map(\.part) == [.files])
    }

    @Test func carriesThePartsThatFit() async throws {
        let sync = await makeSync()

        await sync.paste(pasted(ClipboardContent(text: "fits", image: try Self.image(width: 20000, height: 1))))

        #expect(guest.clipboardSets.last?.content == ClipboardContent(text: "fits"))
        let carry = await sync.status.lastCarry
        #expect(carry?.parts == [.text] && carry?.leftOut.map(\.part) == [.image])
        #expect(pressed == [1])

        let tiff = ClipboardLeftOut(.image, ClipboardError.imageTooLarge(width: 20000, height: 1).description)
        await sync.paste(
            PastedContent(content: ClipboardContent(text: "too"), isConcealed: false, changeCount: 6, leftOut: [tiff]))
        #expect(await sync.status.lastCarry?.leftOut == [tiff], "what the read left out is told too")
    }

    @Test func emptiesTheOtherClipboardWhenNothingFits() async throws {
        let sync = await makeSync()
        await sync.paste(pasted(ClipboardContent(text: String(repeating: "a", count: ClipboardLimits.maximumText + 1))))
        #expect(guest.clipboardSets.map(\.content) == [ClipboardContent()])
        #expect(pressed.isEmpty, "an emptied clipboard pastes nothing")

        await sync.windowBecameKey()
        try await settle()
        guest.copyInGuest(ClipboardContent(text: "huge"), textBytes: UInt64(ClipboardLimits.maximumText) + 1)
        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) { pasteboard.clears.count == 1 }
        #expect(pasteboard.writes.isEmpty)
    }

    // MARK: - Guest to Mac

    @Test func carriesGuestChangesOnlyWhileKey() async throws {
        let sync = await makeSync()
        guest.copyInGuest(ClipboardContent(text: "before"))
        await sync.windowBecameKey()
        try await settle()
        #expect(pasteboard.writes.isEmpty, "what the guest held when the window became key does not cross")

        guest.copyInGuest(ClipboardContent(text: "one\r\ntwo"))
        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) { pasteboard.writes.count == 1 }
        #expect(pasteboard.writes.first?.content == ClipboardContent(text: "one\ntwo"))
        #expect(await sync.status.lastCarry?.direction == .toMac)

        await sync.windowResignedKey()
        guest.copyInGuest(ClipboardContent(text: "later"))
        try await settle()
        #expect(pasteboard.writes.count == 1)
    }

    // What an agent copies in the guest while it drives the machine stays there; the person's own copies cross again
    // once they paused it (ADR-0077 point 11).
    @Test func guestToMacStopsWhileAnAgentDrives() async throws {
        let sync = await makeSync()
        await sync.windowBecameKey()
        await sync.observeAgent(drives: true)
        guest.copyInGuest(ClipboardContent(text: "the agent's"))
        try await settle()
        #expect(pasteboard.writes.isEmpty)

        await sync.observeAgent(drives: false)
        try await settle()
        guest.copyInGuest(ClipboardContent(text: "the person's"))
        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) { pasteboard.writes.count == 1 }
        #expect(pasteboard.writes.first?.content == ClipboardContent(text: "the person's"))
    }

    // Into a new folder once the window resigns key, after the copies of before are deleted.
    @Test func carriesFilesWhenTheWindowResignsKey() async throws {
        files[file: "\(folder)/old/a.txt"] = Data("old".utf8)
        let sync = await makeSync()
        await sync.windowBecameKey()
        try await settle()

        guest.copyInGuest(ClipboardContent(files: ["C:\\Users\\dat\\Documents\\Báo cáo.docx"]), fileBytes: 10)
        try await settle()
        #expect(pasteboard.writes.isEmpty)
        await sync.windowResignedKey()

        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) { pasteboard.writes.count == 1 }
        let paths = try #require(pasteboard.writes.first?.content.files)
        #expect(paths.count == 1 && paths[0].hasPrefix(folder + "/") && paths[0].hasSuffix("/Báo cáo.docx"))
        #expect(pasteboard.clears.count == 1, "the pasteboard is empty while the files copy")
        #expect(files.removed == ["\(folder)/old"])
        let tar = try #require(guest.commands.last)
        #expect(
            tar.arguments == ["osmates-agent", "archive", "create", "-C", "C:\\Users\\dat\\Documents", "Báo cáo.docx"])
        #expect(tar.runsOnDesktop)
    }

    // Through the call that quarantines them, into a new folder of its own (ADR-0129).
    @Test func filesFromTheGuestUnpackFromTheGuest() async throws {
        let sync = await makeSync()
        await sync.windowBecameKey()
        try await settle()
        guest.copyInGuest(ClipboardContent(files: ["C:\\Users\\dat\\Documents\\a.txt"]), fileBytes: 10)
        try await settle()

        await sync.windowResignedKey()

        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) { pasteboard.writes.count == 1 }
        let copy = try #require(files.fromGuest.first)
        #expect(files.fromGuest.count == 1)
        #expect(copy.path.hasPrefix(folder + "/") && copy.unpacking == .items(["a.txt"]))
        #expect(pasteboard.writes.first?.content.files == [copy.path + "/a.txt"])
    }

    @Test func ignoresHostAndMacOrigins() async throws {
        let sync = await makeSync()
        await sync.windowBecameKey()
        try await settle()

        _ = try await guest.setClipboard(ClipboardContent(text: "typed by an agent"), origin: .host, concealed: false)
        _ = try await guest.setClipboard(ClipboardContent(text: "pasted from the Mac"), origin: .mac, concealed: false)
        try await settle()

        #expect(pasteboard.writes.isEmpty)
    }

    // The guest's late render repeats the last carry; a copy of it after the person copied on the Mac does not.
    @Test func carriesARepeatOnceThePersonCopiedOnTheMac() async throws {
        let sync = await makeSync()
        await sync.windowBecameKey()
        try await settle()
        guest.copyInGuest(ClipboardContent(text: "same"))
        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) { pasteboard.writes.count == 1 }

        _ = pasteboard.copyOnTheMac()
        guest.copyInGuest(ClipboardContent(text: "same"))

        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) { pasteboard.writes.count == 2 }
        #expect(pasteboard.writes.last?.content == ClipboardContent(text: "same"))
    }

    // A pasted link would lead the program it is pasted into to a file of the Mac's.
    @Test func putsNoLinkTheGuestSentOnThePasteboard() async throws {
        files.unpackedLink = "report.pdf"
        let sync = await makeSync()
        await sync.windowBecameKey()
        try await settle()
        guest.copyInGuest(ClipboardContent(files: ["C:\\Users\\dat\\report.pdf"]), fileBytes: 10)
        try await settle()

        await sync.windowResignedKey()

        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) {
            if case .failed = await sync.status.channel { true } else { false }
        }
        #expect(pasteboard.writes.isEmpty)
        #expect(files.removed.count == 1 && files.removed.first?.hasPrefix(folder + "/") == true)
    }

    // The person's copy on the Mac while the files copied stays, and so does the Mac when the sharing stopped.
    @Test func keepsTheMacsPasteboardWhenItChangedDuringACopy() async throws {
        let pasteboard = pasteboard
        let hook = Hook()
        let guest = FakeGuestAgent { command in
            hook.run()
            return GuestCommandResult(exitCode: 0, standardOutput: Data("archive".utf8))
        }
        let sync = await makeSync(guest: guest)
        let copyFiles = {
            let before = guest.commands.count
            await sync.windowBecameKey()
            try await settle()
            guest.copyInGuest(ClipboardContent(files: ["C:\\Users\\dat\\a.txt"]), fileBytes: 1)
            try await settle()
            await sync.windowResignedKey()
            try await eventually(timeout: .seconds(1), every: .milliseconds(5)) { guest.commands.count == before + 1 }
            try await settle()
        }

        hook.set { _ = pasteboard.copyOnTheMac() }
        try await copyFiles()
        #expect(pasteboard.writes.isEmpty)

        hook.set {
            Task { await sync.apply(.toGuest) }
            Thread.sleep(forTimeInterval: 0.2)
        }
        try await copyFiles()
        #expect(pasteboard.writes.isEmpty)
        #expect(files.removed.filter { $0.hasPrefix(folder + "/") }.count == 2, "the copies are gone")
    }

    // MARK: - Paused (ADR-0046)

    static let fullVolume = "the volume holding /m/disk.img is full; the machine continues once there is room"

    // Files the guest copied before the pause cross once the guest runs again, as the window was left meanwhile.
    @Test func copiesFilesPendingBeforeAPauseOnceItEnds() async throws {
        let sync = await makeSync()
        await sync.windowBecameKey()
        try await settle()
        guest.copyInGuest(ClipboardContent(files: ["C:\\Users\\dat\\a.txt"]), fileBytes: 1)
        try await settle()

        await sync.observePause(Self.fullVolume)
        await sync.windowResignedKey()
        try await settle()
        #expect(guest.commands.isEmpty && pasteboard.writes.isEmpty)
        #expect(await sync.status.channel == .unavailable("the machine is paused: \(Self.fullVolume)"))

        await sync.observePause(nil)
        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) { pasteboard.writes.count == 1 }
        try await settle()
        #expect(guest.commands.count == 1, "one copy")
        #expect(await sync.status.channel == .ready(user: "dat"))
    }

    // A copy the guest's archive was making when the pause came lands once it is done.
    @Test func letsACopyUnderWayGoOnThroughAPause() async throws {
        let hook = Hook()
        let guest = FakeGuestAgent { command in
            hook.run()
            return GuestCommandResult(exitCode: 0, standardOutput: Data("archive".utf8))
        }
        let sync = await makeSync(guest: guest)
        await sync.windowBecameKey()
        try await settle()
        guest.copyInGuest(ClipboardContent(files: ["C:\\Users\\dat\\a.txt"]), fileBytes: 1)
        try await settle()
        hook.set {
            Task { await sync.observePause(Self.fullVolume) }
            Thread.sleep(forTimeInterval: 0.2)
        }

        await sync.windowResignedKey()

        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) { pasteboard.writes.count == 1 }
        #expect(guest.commands.count == 1)
        #expect(await sync.status.channel == .unavailable("the machine is paused: \(Self.fullVolume)"))
    }

    // Files the guest copied while the window was key stay there once the sharing stops carrying to the Mac.
    @Test func forgetsPendingFilesWhenTheSharingChanges() async throws {
        let sync = await makeSync()
        await sync.windowBecameKey()
        try await settle()
        guest.copyInGuest(ClipboardContent(files: ["C:\\Users\\dat\\a.txt"]), fileBytes: 1)
        try await settle()

        await sync.apply(.toGuest)
        await sync.apply(.both)
        await sync.windowResignedKey()
        try await settle()

        #expect(guest.commands.isEmpty && pasteboard.writes.isEmpty)
    }

    @Test func skipsARepeatOfTheLastCarry() async throws {
        let sync = await makeSync()
        await sync.windowBecameKey()
        try await settle()

        guest.copyInGuest(ClipboardContent(text: "same"))
        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) { pasteboard.writes.count == 1 }
        guest.renderInGuest()
        try await settle()

        #expect(pasteboard.writes.count == 1)
        #expect(guest.clipboardReads == [.text], "a repeat is told by its digest, without reading it")
    }

    @Test func respectsEachDirection() async throws {
        let toGuest = await makeSync(.toGuest)
        await toGuest.windowBecameKey()
        try await settle()
        guest.copyInGuest(ClipboardContent(text: "stays in the guest"))
        try await settle()
        #expect(pasteboard.writes.isEmpty && guest.clipboardWatches == 0)
        await toGuest.paste(pasted(ClipboardContent(text: "in")))
        #expect(guest.clipboardSets.count == 1)

        let toMac = await makeSync(.toMac)
        await toMac.paste(pasted(ClipboardContent(text: "stays on the Mac"), changeCount: 9))
        #expect(guest.clipboardSets.count == 1)

        let off = await makeSync(.off)
        await off.windowBecameKey()
        await off.paste(pasted(ClipboardContent(text: "nothing"), changeCount: 10))
        guest.copyInGuest(ClipboardContent(text: "nothing either"))
        try await settle()
        #expect(guest.clipboardSets.count == 1 && pasteboard.writes.isEmpty)
        #expect(await off.status.channel == .off)
    }

    @Test func marksConcealedContent() async throws {
        let sync = await makeSync()
        await sync.paste(pasted(ClipboardContent(text: "hunter2"), concealed: true))
        #expect(guest.clipboardSets.last?.concealed == true)

        await sync.windowBecameKey()
        try await settle()
        guest.copyInGuest(ClipboardContent(text: "a token"), concealed: true)
        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) { pasteboard.writes.count == 1 }
        #expect(pasteboard.writes.first?.concealed == true)
    }

    // MARK: - State

    @Test func reportsTheChannelState() async throws {
        let sync = ClipboardSync(
            sharing: .both, host: ClipboardHost(pasteboard: pasteboard, files: files, folder: folder),
            guest: { [guest] in AgentGuestClipboard(agent: guest, system: .windows) }, pressPaste: {},
            timing: ClipboardSync.Timing(watch: .milliseconds(20), retry: .milliseconds(5)))
        #expect(await sync.status.channel == .connecting)
        await sync.observe(agentIsReady: true, user: nil)
        #expect(await sync.status.channel == .waitingForSignIn)
        await sync.observe(agentIsReady: true, user: "dat")
        #expect(await sync.status.channel == .ready(user: "dat"))

        files[file: "/Users/dat/a.txt"] = Data("a".utf8)
        let updates = await sync.updates()
        await sync.paste(pasted(ClipboardContent(files: ["/Users/dat/a.txt"])))
        var seen: [ClipboardChannel] = []
        for await status in updates {
            seen.append(status.channel)
            if seen.count > 1, status.channel == .ready(user: "dat") { break }
        }
        #expect(seen.contains { if case .copying(.toGuest, _) = $0 { true } else { false } })

        guest.clipboardRefusal = .guestRequestFailed("the helper ended")
        await sync.paste(pasted(ClipboardContent(text: "x"), changeCount: 11))
        #expect(
            await sync.status.channel == .failed("The guest agent could not carry out the request: the helper ended"))

        guest.clipboardRefusal = .guestFeatureUnavailable("the agent cannot read the clipboard in these guests")
        await sync.windowBecameKey()
        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) {
            await sync.status.channel == .unavailable("the agent cannot read the clipboard in these guests")
        }
    }

    // -32008 from a watch, when the user signs out before the heartbeat tells.
    @Test func waitsForSignInWhenTheUserLeaves() async throws {
        let sync = await makeSync()
        await sync.windowBecameKey()
        try await settle()

        guest.session = GuestSessionState(isGraphical: true, user: nil, showsLoginScreen: true)

        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) {
            await sync.status.channel == .waitingForSignIn
        }
    }

    // Windows keeps the clipboard from the agent while the screen is locked: the watch stops until it is unlocked.
    @Test func waitsForTheUserToUnlockTheScreen() async throws {
        let sync = await makeSync()
        await sync.windowBecameKey()
        try await settle()

        guest.session = GuestSessionState(isGraphical: true, user: "dat", isLocked: true)
        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) {
            await sync.status.channel == .locked(user: "dat")
        }
        let watches = guest.clipboardWatches
        try await settle()
        #expect(guest.clipboardWatches == watches)

        guest.session = GuestSessionState(isGraphical: true, user: "dat", isLocked: false)
        await sync.observe(agentIsReady: true, user: "dat", isLocked: false)
        #expect(await sync.status.channel == .ready(user: "dat"))
        try await settle()
        guest.copyInGuest(ClipboardContent(text: "carried"))
        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) { pasteboard.writes.count == 1 }
        #expect(pasteboard.writes.first?.content == ClipboardContent(text: "carried"))

        await sync.observe(agentIsReady: true, user: "dat", isLocked: true)
        #expect(await sync.status.channel == .locked(user: "dat"))
    }

    // As the runner's heartbeat sees it: the agent goes and comes back, and only a change after that crosses.
    @Test func resumesAfterTheAgentReconnects() async throws {
        let sync = await makeSync()
        await sync.windowBecameKey()
        try await settle()
        guest.disconnect()
        await sync.observe(agentIsReady: false, user: nil)
        #expect(await sync.status.channel == .connecting)
        guest.copyInGuest(ClipboardContent(text: "while the agent was away"))
        guest.reconnect()
        await sync.observe(agentIsReady: true, user: "dat")
        try await settle()
        #expect(pasteboard.writes.isEmpty)

        guest.copyInGuest(ClipboardContent(text: "after the reconnection"))

        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) { pasteboard.writes.count == 1 }
        #expect(pasteboard.writes.first?.content == ClipboardContent(text: "after the reconnection"))
    }
}
