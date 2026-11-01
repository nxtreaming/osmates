import OSMatesApplication
import OSMatesDomain
import OSMatesMCP
import OSMatesTesting
import Testing

// `vm info` and `vm_info` say a macOS guest's zone, the account's languages and region and its keyboard, each the
// guest's, and what the machine's set-up set (ADR-0125).
@Suite struct VirtualMachineToolboxLocaleTests {
    func mac() -> MachineConfiguration {
        MachineConfiguration(
            name: "mac", operatingSystem: .macOS, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, network: nil,
            source: ImageSource(
                image: "macos", build: "26B123", version: "27.2",
                macOSLocale: FakeHostLocale.london),
            account: GuestAccount(user: "ana"))
    }

    func info(_ locale: GuestLocaleState?, onThisMac: Bool? = true) -> MachineInfo {
        let machine = mac()
        var agent = GuestAgentStatus(
            guest: FakeGuestAgent.info, session: GuestSessionState(isGraphical: true, user: "ana"), locale: locale)
        agent.layoutOnThisMac = onThisMac
        return MachineInfo(
            status: VirtualMachineStatus(id: machine.id, name: "mac", state: .running), configuration: machine,
            agent: agent)
    }

    static let london = GuestLocaleState(
        timeZone: "Europe/London", user: "ana", languages: ["en-US", "en-GB"], locale: "en_GB",
        inputSource: "com.apple.keylayout.Dvorak", inputSourceKind: .layout, layout: "com.apple.keylayout.Dvorak",
        keyboardType: 40, keyboardKind: .ansi)

    @Test func vmInfoShowsTheGuestsLocale() {
        let text = VirtualMachineToolbox.describe(info(Self.london))
        let shown = text.description
        #expect(shown.contains("Time zone: Europe/London."))
        #expect(shown.contains("Language and region of ana: languages en-US, en-GB; region en_GB."))
        #expect(shown.contains("Keyboard: com.apple.keylayout.Dvorak."))
        #expect(
            shown.contains(
                "Set up with languages en-US, en-GB, region en_GB, time zone Europe/London, keyboard "
                    + "com.apple.keylayout.Dvorak."))
        // Every value of the guest's is a piece of its own.
        let marked = text.rendered { "<g>\($0)</g>" }
        #expect(marked.contains("Time zone: <g>Europe/London</g>."))
        #expect(marked.contains("Keyboard: <g>com.apple.keylayout.Dvorak</g>."))
        #expect(marked.contains("of <g>ana</g>: languages <g>en-US, en-GB</g>; region <g>en_GB</g>."))
    }

    @Test func saysWhenTextIsPasted() {
        var method = Self.london
        method.inputSource = "com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese"
        method.inputSourceKind = .inputMethod
        #expect(
            VirtualMachineToolbox.describe(info(method)).description.contains(
                "Keyboard: com.apple.inputmethod.Kotoeri.RomajiTyping.Japanese over com.apple.keylayout.Dvorak; "
                    + "OSMates pastes text there."))
        var colemak = Self.london
        colemak.layout = "com.example.keylayout.Colemak"
        #expect(
            VirtualMachineToolbox.describe(info(colemak, onThisMac: false)).description.contains(
                "Keyboard: com.example.keylayout.Colemak; this Mac lacks it, so OSMates pastes text there."))
    }

    @Test func aGuestWithoutAUserOrTheMethodShowsLess() {
        let zoneAlone = VirtualMachineToolbox.describe(info(GuestLocaleState(timeZone: "Europe/London"))).description
        #expect(zoneAlone.contains("Time zone: Europe/London.") && !zoneAlone.contains("Keyboard:"))
        let none = VirtualMachineToolbox.describe(info(nil)).description
        #expect(!none.contains("Time zone:"))
    }
}
