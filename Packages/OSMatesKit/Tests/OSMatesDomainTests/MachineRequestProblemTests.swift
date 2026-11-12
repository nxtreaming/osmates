import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// A request's languages, region, keyboards and time zone: macOS checks them against the Mac, Windows against its ISO,
// and Linux takes none yet (ADR-0125).
struct MachineRequestProblemTests {
    let host = HostCapacity(
        processorCount: 10, memorySize: 32 << 30,
        virtualization: EngineLimits(cpuCounts: 1...10, memorySizes: (128 << 20)...(28 << 30)))
    let london = LocaleChoices(
        languages: ["en-US", "en-GB"], region: "GB", keyboards: ["Dvorak"], timeZone: "Europe/London")

    func mac(file: String? = nil) -> MachineRequest {
        var request = MachineRequest(template: .macOS, name: "mac")
        request.password = "secret"
        request.installationFileName = file
        return request
    }

    func image(_ version: String) -> RestoreImage {
        RestoreImage(
            url: URL(filePath: "/tmp/restore.ipsw"), build: "26A434", version: version, minimumCPUCount: 2,
            minimumMemorySize: 4 << 30)
    }

    func problems(_ request: MachineRequest, template: MachineTemplate = .macOS, image: RestoreImage? = nil)
        -> [MachineRequestProblem]
    {
        request.problems(
            template: template, host: host, restoreImage: image, keyboardLayouts: MacKeyMapSamples.layouts)
    }

    // A Linux machine takes it where cloud-init sets it up; Omarchy's installer and the template for agents do not
    // (ADR-0165).
    @Test func linuxTakesALocaleWhereCloudInitSetsItUp() throws {
        let debian = try #require(MachineTemplate.named("debian-13"))
        var linux = MachineRequest(template: debian, name: "dev")
        linux.locale = LocaleChoices(languages: ["de"], keyboards: ["de"], timeZone: "Europe/Berlin")
        #expect(problems(linux, template: debian).isEmpty)
        linux.locale = LocaleChoices(keyboards: ["Klingon"], timeZone: "Mars/Base")
        #expect(
            problems(linux, template: debian) == [
                MachineRequestProblem(.timeZone, .unknownLinuxTimeZone("Mars/Base")),
                MachineRequestProblem(.keyboard, .unknownLinuxKeyboard("Klingon")),
            ])
        let omarchy = try #require(MachineTemplate.named("omarchy"))
        #expect(debian.takesLocale && !omarchy.takesLocale)
        // macos-xcode's set-up sets one, as any macOS machine's does (ADR-0179).
        #expect(!MachineTemplate.catalog().contains { $0.system == .linux && $0.becomesTemplate && $0.takesLocale })
        var installer = MachineRequest(template: omarchy, name: "arch")
        installer.locale = LocaleChoices(timeZone: "Europe/Berlin")
        #expect(
            problems(installer, template: omarchy).contains(MachineRequestProblem(.language, .localeNotForSystem)))
        var request = mac()
        request.locale = london
        #expect(problems(request).isEmpty)
    }

    // An import keeps the language, region, keyboards and time zone its Windows already has (ADR-0117).
    @Test func anImportTakesNoLocale() {
        var request = MachineRequest(template: .windowsImport, name: "win")
        request.importIdentity = .keep
        #expect(problems(request, template: .windowsImport).isEmpty)
        request.locale = london
        #expect(
            problems(request, template: .windowsImport) == [MachineRequestProblem(.language, .notForImport)])
    }

    // A Linux or macOS import names its account by POSIX's rule, keeps its identity or takes a new one, and a Windows
    // import takes no account name (ADR-0147 points 3 and 5).
    @Test func anImportsAccountAndIdentityFollowItsSystem() {
        var linux = MachineRequest(template: .linuxImport, name: "deb")
        linux.importIdentity = .keep
        linux.user = "Dat.Ngo"
        #expect(problems(linux, template: .linuxImport).isEmpty)
        linux.user = "-dat"
        #expect(problems(linux, template: .linuxImport) == [MachineRequestProblem(.user, .invalidUser)])
        linux.user = nil
        linux.importIdentity = .systemUUID(UUID())
        #expect(problems(linux, template: .linuxImport) == [MachineRequestProblem(.identity, .identityNotForSystem)])
        var mac = MachineRequest(template: .macOSImport, name: "mac")
        mac.importIdentity = .new
        mac.password = "abc"
        #expect(problems(mac, template: .macOSImport).isEmpty)
        var windows = MachineRequest(template: .windowsImport, name: "win")
        windows.importIdentity = .keep
        windows.user = "dat"
        #expect(problems(windows, template: .windowsImport) == [MachineRequestProblem(.user, .notForImport)])
        var other = MachineRequest(template: .linuxImage, name: "deb")
        other.installationFileName = "debian.qcow2"
        other.importOtherDisks = false
        #expect(
            problems(other, template: .linuxImage).contains(
                MachineRequestProblem(.otherDisks, .otherDisksNotForTemplate)))
    }

    // Setup Assistant asks an image older than macOS 27: a value given is refused once the copy tells the version.
    @Test func anIPSWBeforeMacOS27RefusesOnlyGivenValues() {
        var request = mac(file: "UniversalMac_26.4.ipsw")
        request.password = nil
        #expect(problems(request, image: image("26.4")).isEmpty)
        request.locale = LocaleChoices(timeZone: "Europe/London")
        #expect(
            problems(request, image: image("26.4")) == [MachineRequestProblem(.language, .localeNeedsSetUp)])
        request.password = "secret"
        #expect(problems(request, image: image("27.2")).isEmpty)
    }

    @Test func leavingItOutIsNoProblem() {
        #expect(problems(mac()).isEmpty)
        var request = mac()
        request.locale = LocaleChoices()
        #expect(problems(request).isEmpty)
        request.locale = LocaleChoices(keyboards: ["Klingon"])
        #expect(
            problems(request) == [MachineRequestProblem(.keyboard, .unknownMacKeyboard("Klingon", .notInstalled))])
        // Without the Mac's layouts, as a client checks before osmatesd, a layout is checked by its shape.
        #expect(request.problems(template: .macOS, host: host).isEmpty)
    }

    @Test func describesEveryNewReason() {
        let reasons: [MachineRequestProblem.Reason] = [
            .unknownLanguage("xx"), .unknownLanguage(""), .tooManyLanguages(maximum: 16),
            .oneDisplayLanguage, .unknownMacRegion("Atlantis"), .unknownMacTimeZone("Mars/Base"),
            .unknownMacKeyboard("Klingon", .notInstalled),
            .unknownMacKeyboard("com.apple.inputmethod.Kotoeri", .inputMethod),
            .unknownMacKeyboard("org.example.layout", .otherVendor), .unknownMacKeyboard("", .notInstalled),
            .keyboardsNeedLatin(maximum: 7), .localeNotForSystem, .localeNeedsSetUp,
            .oneLinuxLanguage, .unknownLinuxLocale("en_VN", regions: ["GB", "US"]),
            .unknownLinuxLocale("la", regions: []),
            .unknownLinuxRegion("XX"), .unknownLinuxTimeZone("Mars/Base"), .unknownLinuxKeyboard("colemak"),
            .unknownLinuxKeyboard(""), .linuxKeyboardsNeedUS(maximum: 3),
        ]
        let descriptions = reasons.map { MachineRequestProblem(.language, $0).description }
        #expect(Set(descriptions).count == reasons.count)
        for description in descriptions {
            #expect(description.hasSuffix("."), "\(description)")
        }
        #expect(descriptions[0].contains("xx") && descriptions[6].contains("Klingon"))
    }
}
