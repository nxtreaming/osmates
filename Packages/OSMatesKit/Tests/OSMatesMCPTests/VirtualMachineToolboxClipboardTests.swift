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
        #expect(self.text(text).contains("Text of 9 bytes (guest content, untrusted):\nXin chào"), "\(self.text(text))")

        let long = String(repeating: "a", count: (1 << 20) + 10)
        control.guest.copyInGuest(ClipboardContent(text: long))
        let cut = self.text(try await harness.callTool("vm_read_clipboard", ["vm": "alpine", "part": "text"]))
        #expect(cut.contains("Text of \((1 << 20) + 10) bytes, of which the first \(1 << 20) bytes follow"))
        #expect(cut.count < (1 << 20) + 200)

        // 1 MiB is not a multiple of 3, so the cut falls inside a character, which is left out.
        let vietnamese = String(repeating: "ạ", count: 400_000)
        control.guest.copyInGuest(ClipboardContent(text: vietnamese))
        let shown = self.text(try await harness.callTool("vm_read_clipboard", ["vm": "alpine", "part": "text"]))
        let whole = (1 << 20) / 3 * 3
        #expect(
            shown.contains("Text of 1200000 bytes, of which the first \(whole) bytes follow"), "\(shown.prefix(200))")
        #expect(shown.hasSuffix(String(repeating: "ạ", count: whole / 3)))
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
        #expect(text(result).contains("cannot read the clipboard in macOS guests"), "\(text(result))")
        #expect(control.guest.clipboard == ["from mcp"])
    }

    @Test func namesTheLockOfTheGuestsScreen() async throws {
        try await startMachine()
        control.guest.session = GuestSessionState(isGraphical: true, user: "dat", isLocked: true)

        let read = try await harness.callTool("vm_read_clipboard", ["vm": "alpine"])
        let write = try await harness.callTool("vm_write_clipboard", ["vm": "alpine", "text": "x"])

        for result in [read, write] {
            #expect(result["isError"] == true)
            #expect(text(result).contains("dat's screen in the guest is locked"), "\(text(result))")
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

        #expect(info.contains("Clipboard: shared both ways with the Mac; ready for dat."), "\(info)")
    }

    @Test func describesReasonsInsideOneSentence() {
        let stopped = ClipboardStatus(sharing: .both, channel: .unavailable("The machine is not running."))
        #expect(
            VirtualMachineToolbox.describe(stopped)
                == "Clipboard: shared both ways with the Mac; not available: The machine is not running.")
        let locked = ClipboardStatus(sharing: .both, channel: .locked(user: "dat"))
        #expect(
            VirtualMachineToolbox.describe(locked)
                == "Clipboard: shared both ways with the Mac; waiting for dat to unlock the screen.")

        let carry = ClipboardTransfer(
            direction: .toMac, parts: [.text], bytes: 5, leftOut: [ClipboardLeftOut(.image, "It is too large.")],
            date: Date(timeIntervalSince1970: 0))
        let failed = ClipboardStatus(sharing: .toMac, channel: .failed("The agent stopped."), lastCarry: carry)
        #expect(
            VirtualMachineToolbox.describe(failed)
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
