import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// A Linux agent shares plain text with wl-clipboard or xclip, under the same setting, limits and marks (ADR-0045).
extension ClipboardSyncTests {
    @Test func linuxTakesTheTextOfAPaste() async throws {
        let sync = await makeSync(system: .linux)

        await sync.paste(pasted(ClipboardContent(text: "Xin chào\nViệt Nam", image: try Self.image())))

        #expect(guest.clipboardSets.map(\.content) == [ClipboardContent(text: "Xin chào\nViệt Nam")], "with LF")
        #expect(pressed == [1])
        let carry = await sync.status.lastCarry
        #expect(carry?.parts == [.text])
        #expect(carry?.leftOut == [ClipboardLeftOut(.image, ClipboardError.textOnly(.image).description)])
    }

    // Nothing of the Mac's is left on the guest's clipboard to paste instead, and no archive runs.
    @Test func linuxEmptiesItsClipboardForFiles() async throws {
        files[file: "/Users/dat/a.txt"] = Data("a".utf8)
        let sync = await makeSync(system: .linux)

        await sync.paste(pasted(ClipboardContent(text: "a.txt", files: ["/Users/dat/a.txt"])))

        #expect(guest.clipboardSets.map(\.content) == [ClipboardContent()])
        #expect(guest.commands.isEmpty && pressed.isEmpty)
        #expect(await sync.status.lastCarry?.leftOut.map(\.part) == [.files])
    }

    @Test func linuxCarriesTextToTheMacWhileKey() async throws {
        let sync = await makeSync(system: .linux)
        await sync.windowBecameKey()
        try await settle()

        guest.copyInGuest(ClipboardContent(text: "one\ntwo\r\n"))

        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) { pasteboard.writes.count == 1 }
        #expect(pasteboard.writes.first?.content == ClipboardContent(text: "one\ntwo\r\n"), "as the guest has it")
        #expect(await sync.status.lastCarry?.direction == .toMac)
    }

    // The agent offers no image or files; a guest that does gets its text across and nothing of the rest read.
    @Test func linuxSendsTheMacNoImageOrFiles() async throws {
        let sync = await makeSync(system: .linux)
        await sync.windowBecameKey()
        try await settle()

        guest.copyInGuest(ClipboardContent(text: "caption", image: try Self.image()))
        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) { pasteboard.writes.count == 1 }
        #expect(pasteboard.writes.first?.content == ClipboardContent(text: "caption"))
        #expect(await sync.status.lastCarry?.leftOut.map(\.part) == [.image])

        guest.copyInGuest(ClipboardContent(files: ["/home/dat/a.txt"]), fileBytes: 1)
        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) { pasteboard.clears.count == 1 }
        await sync.windowResignedKey()
        try await settle()
        #expect(pasteboard.writes.count == 1 && guest.commands.isEmpty)
        #expect(guest.clipboardReads == [.text])
    }

    @Test func linuxMarksConcealedContent() async throws {
        let sync = await makeSync(system: .linux)
        await sync.paste(pasted(ClipboardContent(text: "hunter2"), concealed: true))
        #expect(guest.clipboardSets.last?.concealed == true)

        await sync.windowBecameKey()
        try await settle()
        guest.copyInGuest(ClipboardContent(text: "a token"), concealed: true)
        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) { pasteboard.writes.count == 1 }
        #expect(pasteboard.writes.first?.concealed == true)
    }

    @Test func linuxFollowsEachDirection() async throws {
        let toGuest = await makeSync(.toGuest, system: .linux)
        await toGuest.windowBecameKey()
        try await settle()
        guest.copyInGuest(ClipboardContent(text: "stays in the guest"))
        try await settle()
        #expect(pasteboard.writes.isEmpty && guest.clipboardWatches == 0)

        let toMac = await makeSync(.toMac, system: .linux)
        await toMac.paste(pasted(ClipboardContent(text: "stays on the Mac")))
        #expect(guest.clipboardSets.isEmpty)
        #expect(await toMac.status.takesMacPaste == false)
    }

    // An agent without wl-clipboard or xclip says so, and ⌘V goes back to the guest.
    @Test func aLinuxAgentWithoutItsToolsLeavesThePasteToTheGuest() async throws {
        let sync = await makeSync(system: .linux)
        #expect(await sync.status.takesMacPaste)
        guest.clipboardRefusal = .guestFeatureUnavailable("wl-paste is not installed")

        await sync.windowBecameKey()

        try await eventually(timeout: .seconds(1), every: .milliseconds(5)) {
            await sync.status.channel == .unavailable("wl-paste is not installed")
        }
        #expect(await sync.status.takesMacPaste == false)
    }
}
