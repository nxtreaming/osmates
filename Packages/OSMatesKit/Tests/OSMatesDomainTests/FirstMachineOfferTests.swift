import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0236: what the welcome offers for each goal, from the catalog and the Mac's macOS, before and after Apple names
// its newest image.
@Suite struct FirstMachineOfferTests {
    static let catalog = MachineTemplate.catalog()
    static let macOS27 = RestoreImage(
        url: URL(filePath: "/fake/UniversalMac_27.0_Restore.ipsw"), build: "27A100", version: "27.0",
        minimumCPUCount: 2, minimumMemorySize: 4 << 30)
    static let macOS26 = RestoreImage(
        url: URL(filePath: "/fake/UniversalMac_26.6_Restore.ipsw"), build: "25G100", version: "26.6",
        minimumCPUCount: 2, minimumMemorySize: 4 << 30)

    // An Ubuntu desktop as its catalog item will add one, on Ubuntu's cloud image with a desktop installed.
    static let ubuntu: MachineTemplate = {
        let debian = MachineTemplate.named("debian-13-desktop", in: catalog)
        return MachineTemplate(
            id: "ubuntu-26.04-desktop", title: "Ubuntu 26.04 Desktop", system: .linux, engine: .hypervisor,
            source: .cloudImage, defaults: MachineResources(cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30),
            minimums: MachineResources(cpuCount: 2, memorySize: 2 << 30, diskSize: 16 << 30),
            display: debian?.display, downloadSize: 650 << 20, unpackedSize: 2560 << 20, installedSize: 4 << 30,
            image: "ubuntu-26.04",
            desktop: LinuxDesktop(
                id: "gnome", title: "GNOME", session: "ubuntu", packages: ["ubuntu-desktop-minimal"],
                withoutPackages: [], packagesDownload: 900 << 20),
            acceleratedGraphics: true, sound: true)
    }()

    static func host(_ version: MacOSVersion) -> HostCapacity {
        var host = HostCapacity.fake
        host.macOS = HostMacOS(version)
        return host
    }

    static let hosts = [host(MacOSVersion(26, 4)), host(MacOSVersion(26, 6)), host(MacOSVersion(27))]

    func offers(
        _ goal: WelcomeGoal, on host: HostCapacity = .fake, templates: [MachineTemplate] = catalog,
        restoreImage: RestoreImage? = nil
    ) -> [FirstMachineOffer] {
        FirstMachineOffer.offers(goal: goal, host: host, templates: templates, restoreImage: restoreImage)
    }

    @Test(arguments: hosts) func aDesktopOffersDebianFirstThenTheOtherDesktopsWindowsAndMacOS(host: HostCapacity) {
        let offers = offers(.desktop, on: host)

        #expect(
            offers.map(\.id) == [
                "debian-13-desktop", MachineTemplate.fedoraWorkstationISOID, "omarchy", "windows", "macos",
            ])
        #expect(offers.allSatisfy { $0.role == .desktop })
        let debian = offers[0]
        #expect(debian.availability == .ready && debian.setup == .fewMinutes && debian.asksPassword)
        #expect(debian.download == (289 << 20) + LinuxDesktop.xfce.packagesDownload)
        #expect(offers[1].setup == .upToAnHour && offers[2].setup == .shortlyAfterDownload)
        #expect(offers[3].availability == .needsFile(.iso) && offers[3].download == nil)
        #expect(offers[3].setup == .about20Minutes && offers[3].asksPassword)
    }

    @Test func ubuntusDesktopLeadsOnceTheCatalogHasIt() {
        let offers = offers(.desktop, templates: Self.catalog + [Self.ubuntu])

        #expect(offers.first?.id == Self.ubuntu.id)
        #expect(offers.first?.download == (650 << 20) + (900 << 20) && offers.first?.setup == .fewMinutes)
        #expect(offers.dropFirst().first?.id == "debian-13-desktop")
    }

    @Test func agentsGetTheTemplateForAgentsAlone() {
        let offers = offers(.agents)

        #expect(offers.map(\.id) == [MachineTemplate.agentLinuxID])
        #expect(offers[0].role == .agents && offers[0].setup == .setUpBoot && !offers[0].asksPassword)
        #expect(offers[0].download == 289 << 20)
    }

    // One Debian image serves Debian's desktop and the template for agents; Ubuntu's desktop shares nothing with it.
    @Test func bothAddsTheTemplateForAgentsAfterTheDesktops() throws {
        let offers = offers(.both)
        let agents = try #require(offers.last)

        #expect(agents.role == .agents && offers.dropLast().allSatisfy { $0.role == .desktop })
        #expect(offers[0].sharesImage(with: agents))
        #expect(!(offers.first { $0.id == "windows" }?.sharesImage(with: agents) ?? true))
        let withUbuntu = self.offers(.both, templates: Self.catalog + [Self.ubuntu])
        #expect(withUbuntu.first?.sharesImage(with: agents) == false)
    }

    // Before Apple answers nothing says which macOS it offers: the page asks once the person picks macOS.
    @Test(arguments: hosts) func macOSWaitsForApplesAnswer(host: HostCapacity) throws {
        let macOS = try #require(offers(.desktop, on: host).last)

        #expect(macOS.id == "macos" && macOS.availability == .waitingForApple && macOS.download == nil)
        #expect(macOS.asksPassword == host.macOS.has(.macGuestProvisioning))
    }

    @Test func macOS27OnMacOS26Point4NeedsTheMacUpdated() throws {
        let macOS = try #require(
            offers(.desktop, on: Self.host(MacOSVersion(26, 4)), restoreImage: Self.macOS27).last)

        #expect(macOS.availability == .needsMacOS(MacOSVersion(26, 6)))
        #expect(!macOS.asksPassword)
    }

    // From 26.6 macOS 27 installs, and the person finishes Setup Assistant until the Mac runs macOS 27.
    @Test func macOS27OnMacOS26Point6InstallsAndThePersonFinishesSetup() throws {
        let macOS = try #require(
            offers(.desktop, on: Self.host(MacOSVersion(26, 6)), restoreImage: Self.macOS27).last)

        #expect(macOS.availability == .ready && !macOS.asksPassword)
    }

    @Test func macOS27OnMacOS27SetsItsAccountUp() throws {
        let macOS = try #require(offers(.desktop, on: Self.host(MacOSVersion(27)), restoreImage: Self.macOS27).last)

        #expect(macOS.availability == .ready && macOS.asksPassword)
    }

    // An older image needs no later Mac, and sets up no account of its own.
    @Test func macOS26InstallsOnTheFloor() throws {
        let macOS = try #require(
            offers(.desktop, on: Self.host(MacOSVersion(26, 4)), restoreImage: Self.macOS26).last)

        #expect(macOS.availability == .ready && !macOS.asksPassword)
    }

    @Test func aCatalogWithoutDesktopsOffersWhatItHas() {
        let headless = Self.catalog.filter { !$0.isDesktop && $0.system != .windows && $0.system != .macOS }

        #expect(offers(.desktop, templates: headless).isEmpty)
        #expect(offers(.both, templates: headless).map(\.id) == [MachineTemplate.agentLinuxID])
    }

    @Test func theGoalSuggestedFollowsTheAgentAppsFound() {
        #expect(WelcomeGoal.suggested(agentAppFound: true) == .both)
        #expect(WelcomeGoal.suggested(agentAppFound: false) == .desktop)
        #expect(WelcomeGoal.both.includesDesktop && WelcomeGoal.both.includesAgents)
        #expect(!WelcomeGoal.desktop.includesAgents && !WelcomeGoal.agents.includesDesktop)
    }
}
