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

    // The catalog of a host whose image list lacks Ubuntu's cloud image, and so its desktop.
    static let catalogWithoutUbuntu = MachineTemplate.catalog(
        images: GuestImage.catalog.filter { $0.id != "ubuntu-26.04" })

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

    @Test(arguments: hosts) func aDesktopOffersUbuntuFirstThenTheOtherDesktopsWindowsAndMacOS(host: HostCapacity) {
        let offers = offers(.desktop, on: host)

        #expect(
            offers.map(\.id) == [
                MachineTemplate.ubuntuDesktopID, "debian-13-desktop", MachineTemplate.fedoraWorkstationISOID, "omarchy",
                "windows", "macos",
            ])
        #expect(offers.allSatisfy { $0.role == .desktop })
        let ubuntu = offers[0]
        #expect(ubuntu.availability == .ready && ubuntu.setup == .fewMinutes && ubuntu.asksPassword)
        #expect(ubuntu.download == (885 << 20) + LinuxDesktop.gnome.packagesDownload)
        #expect(offers[1].download == (289 << 20) + LinuxDesktop.xfce.packagesDownload)
        #expect(offers[2].setup == .upToAnHour && offers[3].setup == .shortlyAfterDownload)
        #expect(offers[4].availability == .needsFile(.iso) && offers[4].download == nil)
        #expect(offers[4].setup == .about20Minutes && offers[4].asksPassword)
    }

    @Test func debiansDesktopLeadsWithoutUbuntusImage() {
        let offers = offers(.desktop, templates: Self.catalogWithoutUbuntu)

        #expect(offers.first?.id == "debian-13-desktop" && offers.first?.setup == .fewMinutes)
        #expect(!offers.contains { $0.id == MachineTemplate.ubuntuDesktopID })
    }

    @Test func agentsGetTheTemplateForAgentsAlone() {
        let offers = offers(.agents)

        #expect(offers.map(\.id) == [MachineTemplate.agentLinuxID])
        #expect(offers[0].role == .agents && offers[0].setup == .setUpBoot && !offers[0].asksPassword)
        #expect(offers[0].download == 289 << 20)
    }

    @Test func bothAddsTheTemplateForAgentsAfterTheDesktops() throws {
        let offers = offers(.both)
        let agents = try #require(offers.last)

        #expect(agents.role == .agents && offers.dropLast().allSatisfy { $0.role == .desktop })
        #expect(agents.id == MachineTemplate.agentLinuxID && !agents.asksPassword)
        #expect(offers.first?.id == MachineTemplate.ubuntuDesktopID)
        let withoutUbuntu = self.offers(.both, templates: Self.catalogWithoutUbuntu)
        #expect(withoutUbuntu.first?.id == "debian-13-desktop")
        #expect(withoutUbuntu.last?.id == MachineTemplate.agentLinuxID)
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
