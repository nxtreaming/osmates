import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// The guest's clipboard for agents (ADR-0045), which never touches the Mac's pasteboard.
extension VirtualMachineToolboxTests {
    @Test func readsTheGuestClipboard() async throws {
        try await startMachine()
        control.guest.copyInGuest(ClipboardContent(text: "Xin chào"))
        let text = try await harness.callTool("vm_read_clipboard", ["vm": "alpine"])
        #expect(
            self.text(text).contains(
                "Text of 9 bytes:\n<guest-data source=\"clipboard-text\" bytes=\"9\" shown=\"9\">\nXin chào\n</guest-data>"
            ),
            "\(self.text(text))")
        #expect(text["structuredContent"]?["text"]?["guest_data"] == "Xin chào")

        // 32 KiB of text, with its full length (ADR-0102).
        let long = String(repeating: "a", count: (1 << 20) + 10)
        control.guest.copyInGuest(ClipboardContent(text: long))
        let cut = self.text(try await harness.callTool("vm_read_clipboard", ["vm": "alpine", "part": "text"]))
        #expect(cut.contains("<guest-data source=\"clipboard-text\" bytes=\"\((1 << 20) + 10)\" shown=\"32768\">"))
        #expect(cut.count < (32 << 10) + 200)

        // 32 KiB is not a multiple of 3, so the cut falls inside a character, which is left out.
        let vietnamese = String(repeating: "ạ", count: 400_000)
        control.guest.copyInGuest(ClipboardContent(text: vietnamese))
        let shown = self.text(try await harness.callTool("vm_read_clipboard", ["vm": "alpine", "part": "text"]))
        let whole = (32 << 10) / 3 * 3
        #expect(shown.contains("bytes=\"1200000\" shown=\"\(whole)\""), "\(shown.prefix(200))")
        #expect(shown.hasSuffix(String(repeating: "ạ", count: whole / 3) + "\n</guest-data>"))
        let format = try await harness.callTool("vm_read_clipboard", ["vm": "alpine", "format": "gif"])
        #expect(format["isError"] == true)

        let screenshot = try Self.png(width: 64, height: 32)
        control.guest.copyInGuest(ClipboardContent(image: try ClipboardImage(png: screenshot.png)))
        let image = try await harness.callTool("vm_read_clipboard", ["vm": "alpine"])
        #expect(image["content"]?.arrayValue?.contains { $0["type"] == "image" } == true)
        #expect(self.text(image).contains("An image of 64 x 32 pixels"))

        control.guest.copyInGuest(ClipboardContent(files: ["C:\\Users\\dat\\a.txt"]))
        #expect(
            self.text(try await harness.callTool("vm_read_clipboard", ["vm": "alpine"])).contains(
                "C:\\Users\\dat\\a.txt"))

        // Text that takes the whole budget leaves the paths to a read of their own.
        control.guest.copyInGuest(ClipboardContent(text: long, files: ["C:\\Users\\dat\\a.txt"]))
        let both = self.text(try await harness.callTool("vm_read_clipboard", ["vm": "alpine"]))
        #expect(both.contains("0 of them shown; read them with part: files."), "\(both.suffix(300))")
        let files = self.text(try await harness.callTool("vm_read_clipboard", ["vm": "alpine", "part": "files"]))
        #expect(files.contains("C:\\Users\\dat\\a.txt") && !files.contains("read them with part"))
    }

    @Test func refusesWithheldContent() async throws {
        try await startMachine()
        _ = try await control.guest.setClipboard(ClipboardContent(text: "from the Mac"), origin: .mac, concealed: false)

        let result = try await harness.callTool("vm_read_clipboard", ["vm": "alpine"])

        #expect(text(result).contains("pasted from the Mac") && !text(result).contains("from the Mac\n"))
        #expect(result["structuredContent"]?["withheld"] == true)
        control.guest.copyInGuest(ClipboardContent(text: "token"), concealed: true)
        #expect(text(try await harness.callTool("vm_read_clipboard", ["vm": "alpine"])).contains("concealed"))
    }

    @Test func writesTheGuestClipboard() async throws {
        try await startMachine()
        let png = try Self.png(width: 4, height: 4).png

        let result = try await harness.callTool(
            "vm_write_clipboard", ["vm": "alpine", "text": "hello", "image": .string(png.base64EncodedString())])

        #expect(text(result).contains("Verified"), "\(text(result))")
        let set = try #require(control.guest.clipboardSets.last)
        #expect(set.origin == .host && set.content.text == "hello" && set.content.image?.png == png)
        let empty = try await harness.callTool("vm_write_clipboard", ["vm": "alpine"])
        #expect(empty["isError"] == true)
    }

    // A macOS agent sets text and answers -32007 to a watch, which leaves the write unverified, not failed.
    @Test func writesAClipboardItCannotReadBack() async throws {
        try await startMachine()
        control.guest.clipboardReadRefusal = .guestFeatureUnavailable(
            "the agent cannot read the clipboard in macOS guests")

        let result = try await harness.callTool("vm_write_clipboard", ["vm": "alpine", "text": "from mcp"])

        #expect(result["isError"] != true, "\(text(result))")
        #expect(result["structuredContent"]?["verification"]?["status"] == "unverified")
        #expect(text(result).contains("The guest cannot read its clipboard back."), "\(text(result))")
        #expect(!text(result).contains("macOS guests"), "evidence never quotes the guest")
        #expect(control.guest.clipboard == ["from mcp"])
    }

    @Test func namesTheLockOfTheGuestsScreen() async throws {
        try await startMachine()
        control.guest.session = GuestSessionState(isGraphical: true, user: "dat", isLocked: true)

        let read = try await harness.callTool("vm_read_clipboard", ["vm": "alpine"])
        let write = try await harness.callTool("vm_write_clipboard", ["vm": "alpine", "text": "x"])

        for result in [read, write] {
            #expect(result["isError"] == true)
            // ADR-0104: osmatesd names the machine; the user the agent named stays the guest's, marked (ADR-0102).
            #expect(
                text(result).contains("alpine's screen is locked with <guest-data>dat</guest-data> signed in"),
                "\(text(result))")
            #expect(text(result).contains(#"call vm_sign_in with {"locked":true,"vm":"alpine"}"#), "\(text(result))")
        }
        #expect(control.guest.clipboardSets.isEmpty)
    }

    // Also from a Windows machine that shares both ways, whose CLI clone would keep that.
    @Test func createsAndClonesWithTheClipboardOff() async throws {
        let store = FakeMachineStore()
        let harness = Harness(control: control, store: store)
        var source = try await harness.supervisor.createMachine(
            MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 4 << 30, diskSize: 8 << 30))
        source.operatingSystem = .windows
        source.processor = .standard
        source.clipboard = .both
        try await store.update(source)

        let clone = try await harness.callTool("vm_clone", ["source": "dev", "name": "scratch"])

        #expect(clone["structuredContent"]?["clipboard"] == "off")
        #expect(try await harness.supervisor.info(of: "scratch").configuration?.clipboard == .off)

        let media = FileManager.default.temporaryDirectory.appending(path: "osmates-\(UUID().uuidString).iso")
        try Data("ISO".utf8).write(to: media)
        defer { try? FileManager.default.removeItem(at: media) }
        _ = try await harness.callTool(
            "vm_create",
            [
                "name": "win", "image": .string(WindowsInstallation.catalogID), "password": "secret",
                "installation_media": .string(media.path), "wait_seconds": 0,
            ])
        let staged = { await store.staged.values.first { $0.name == "win" } }
        for _ in 0..<200 where await staged() == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let windows = try #require(await staged())
        #expect(windows.operatingSystem == .windows && windows.clipboard == .off)
    }

    @Test func infoShowsTheClipboard() async throws {
        try await startMachine()
        control.settingRefusal = nil
        try await control.apply(.clipboard(.both))

        let info = text(try await harness.callTool("vm_info", ["vm": "alpine"]))

        #expect(
            info.contains("Clipboard: shared both ways with the Mac; ready for <guest-data>dat</guest-data>."),
            "\(info)")
    }

    @Test func describesReasonsInsideOneSentence() {
        let stopped = ClipboardStatus(sharing: .both, channel: .unavailable("The machine is not running."))
        #expect(
            VirtualMachineToolbox.describe(stopped).description
                == "Clipboard: shared both ways with the Mac; not available: The machine is not running.")
        let locked = ClipboardStatus(sharing: .both, channel: .locked(user: "dat"))
        #expect(
            VirtualMachineToolbox.describe(locked).description
                == "Clipboard: shared both ways with the Mac; waiting for dat to unlock the screen.")

        let carry = ClipboardTransfer(
            direction: .toMac, parts: [.text], bytes: 5, leftOut: [ClipboardLeftOut(.image, "It is too large.")],
            date: Date(timeIntervalSince1970: 0))
        let failed = ClipboardStatus(sharing: .toMac, channel: .failed("The agent stopped."), lastCarry: carry)
        #expect(
            VirtualMachineToolbox.describe(failed).description
                == "Clipboard: shared from the guest to the Mac; failed: The agent stopped. Last carried text to the Mac "
                + "at 1970-01-01T00:00:00Z; left out: image (It is too large).")
    }

    @Test func clipboardToolsFollowTheProfiles() {
        #expect(
            VirtualMachineToolbox.allows(.readOnly, "vm_read_clipboard")
                && !VirtualMachineToolbox.allows(.readOnly, "vm_write_clipboard"))
        #expect(VirtualMachineToolbox.allows(.operator, "vm_write_clipboard"))
        let read = VirtualMachineToolbox.allTools.first { $0.name == "vm_read_clipboard" }
        #expect(read?.annotations["readOnlyHint"] == true)
        #expect(read?.description.contains("never reads the Mac's pasteboard") == true)
    }
}
