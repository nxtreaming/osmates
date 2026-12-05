import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@Suite(.timeLimit(.minutes(1))) struct MachineLibraryTests {
    let store = FakeMachineStore()
    let images = FakeImageProvider()
    let restoreImages = FakeRestoreImageCatalog()
    let hostNetwork = FakeHostNetwork([IPv4Address("192.168.50.1")!])
    let secrets = FakeSecretStore()
    let settings = FakeLibrarySettings()
    let hostLocale = FakeHostLocale()
    let library: MachineLibrary

    init() {
        library = .fake(
            store: store, images: images, restoreImages: restoreImages, secrets: secrets, hostNetwork: hostNetwork,
            defaultUser: "me", settings: settings, hostLocale: hostLocale)
    }

    // A Linux desktop's has the password it needs (ADR-0215).
    func request(_ name: String = "dev", image: String = "debian-13", user: String? = nil) -> MachineRequest {
        let template = MachineTemplate.named(image)
        return MachineRequest(
            name: name, image: image, cpuCount: 4, memorySize: 4 << 30, diskSize: 32 << 30,
            display: DisplaySpec(width: 1600, height: 900), user: user, authorizedKeys: ["ssh-ed25519 AAAA me@mac"],
            password: template?.system == .linux && template?.needsPassword == true ? Self.desktopPassword : nil)
    }

    static let desktopPassword = "desk-secret"

    // A Linux machine, as its creation's job makes it.
    func create(_ request: MachineRequest) async throws -> MachineConfiguration {
        let creation = try await library.beginCreation(request, file: nil)
        return try await library.finishLinuxCreation(creation) { _ in }
    }

    func stageMacOS(_ request: MachineRequest, file: HandedFile? = nil) async throws
        -> (MachineConfiguration, VirtualMachineSpec)
    {
        var creation = try await library.beginCreation(request, file: file)
        if let file {
            creation = try await library.receiveInstallationFile(file, for: creation) { _ in }
        }
        let (_, machine, install) = try await library.stageMacOS(creation) { _ in }
        return (machine, install)
    }

    func stageWindows(_ request: MachineRequest, media: HandedFile? = nil) async throws
        -> (MachineConfiguration, VirtualMachineSpec)
    {
        let media = try media ?? Self.media()
        var creation = try await library.beginCreation(request, file: media)
        creation = try await library.receiveInstallationFile(media, for: creation) { _ in }
        let (_, machine, install) = try await library.stageWindows(creation)
        return (machine, install)
    }

    @Test func createsAMachineFromItsImage() async throws {
        let machine = try await create(request())

        #expect(machine.name == "dev" && machine.cpuCount == 4 && machine.diskSize == 32 << 30)
        #expect(machine.display == DisplaySpec(width: 1600, height: 900))
        #expect(
            machine.source
                == ImageSource(
                    image: "debian-13", digest: "sha512:ab", virtualSize: 3 << 30, linuxLocale: Self.macLinuxLocale))
        guard case .nat(let macAddress) = machine.network else {
            Issue.record("expected a NAT network")
            return
        }
        #expect(await images.requests == ["debian-13"])
        #expect(await store.baseImages[machine.id] == URL(filePath: "/fake/Images/debian-13.img"))
        let seed = try #require(await store.seeds[machine.id])
        #expect(seed.hostname == "dev" && seed.user == "me" && seed.macAddress == macAddress)
        #expect(seed.instanceID == machine.id.description.lowercased())
        #expect(seed.authorizedKeys == ["ssh-ed25519 AAAA me@mac"])
        #expect(seed.nameservers == [IPv4Address("192.168.50.1")!])
        #expect(try await library.machines() == [machine])
        #expect(try await library.creations().isEmpty, "the record goes when the machine joins the library")
    }

    @Test func usesTheRequestedAccount() async throws {
        let machine = try await create(request(user: "builder"))
        #expect(await store.seeds[machine.id]?.user == "builder")
        #expect(machine.account == GuestAccount(user: "builder", authorizedKeys: ["ssh-ed25519 AAAA me@mac"]))
    }

    @Test func writesTheSameSeedAgain() async throws {
        let machine = try await create(request())

        try await library.refreshSeed(of: machine)

        #expect(await store.rewrittenSeeds[machine.id] == [try #require(await store.seeds[machine.id])])
    }

    // MARK: - Creations (ADR-0047)

    @Test func recordsACreationBeforeDownloading() async throws {
        await images.holdRequests()
        let creation = try await library.beginCreation(request(), file: nil)

        #expect(await images.requests.isEmpty)
        #expect(try await library.creations() == [creation])
        #expect(creation.phase == .download && creation.request.name == "dev")
        #expect(await store.records[creation.id] == creation)
        await images.release()
    }

    @Test func storesThePasswordBeforeDownloading() async throws {
        let creation = try await library.beginCreation(macOSRequest(), file: nil)

        #expect(await images.requests.isEmpty)
        #expect(try secrets.secret(for: creation.id.description) == "secret")
        #expect(creation.request.password == nil, "the record keeps no password")
        #expect(try String(decoding: creation.encoded(), as: UTF8.self).contains("secret") == false)
    }

    @Test func reservesTheNamesOfRecordedCreations() async throws {
        await store.record(MachineCreation(request: request()))

        await #expect(throws: ServiceError.creationExists("dev", interrupted: true)) {
            try await library.beginCreation(request(), file: nil)
        }
        let source = try await create(request("web"))
        await #expect(throws: ServiceError.creationExists("dev", interrupted: true)) {
            try await library.clone(source, files: nil, snapshot: nil, as: "dev", isEphemeral: false, owner: nil)
        }
    }

    @Test func resumesALinuxCreationFromItsRecord() async throws {
        let recorded = MachineCreation(request: request())
        await store.record(recorded)
        let found = try #require(try await library.creation(named: "dev"))

        let machine = try await library.finishLinuxCreation(found) { _ in }

        #expect(machine.id == recorded.id, "the machine keeps the creation's identifier")
        #expect(try await library.machines().map(\.name) == ["dev"])
        #expect(try await library.creations().isEmpty)
    }

    @Test func resumesAMacOSCreationInterruptedDuringTheDownloadWithItsPassword() async throws {
        await images.holdRequests()
        let creation = try await library.beginCreation(macOSRequest(), file: nil)
        let interrupted = Task { try await library.stageMacOS(creation) { _ in } }
        while await images.requests.isEmpty { await Task.yield() }
        interrupted.cancel()
        await #expect(throws: CancellationError.self) { try await interrupted.value }

        // The record knows the restore image, so the download goes on with the same one.
        let recorded = try #require(try await library.creation(named: "mac"))
        #expect(recorded.restoreImage == FakeRestoreImageCatalog.latest)
        let (staged, machine, install) = try await library.stageMacOS(recorded) { _ in }

        guard case .macOS(let boot) = install.boot else {
            Issue.record("expected a macOS boot")
            return
        }
        #expect(boot.restoreImage == URL(filePath: "/fake/Images/macos-26A434/restore.ipsw"))
        #expect(try await library.setUpSpec(for: staged, machine: machine)?.provisioning?.password == "secret")
    }

    @Test func resumeAsksForTheFileWhenTheCopyDidNotFinish() async throws {
        let creation = MachineCreation(
            request: windowsRequest(), phase: .copy,
            installationFile: InstallationFileRecord(name: "Win11_Arm64.iso", size: 3), mediaStaged: false,
            windowsSetup: WindowsSetup.pinned(in: WindowsMediaSamples.microsoft26300))
        await store.record(creation)
        try secrets.store("secret", for: creation.id.description)

        #expect(creation.needsInstallationFile)
        await #expect(throws: ServiceError.installationFileNeeded(file: "Win11_Arm64.iso", creation: "win", kind: .iso))
        {
            try await library.stageWindows(creation)
        }
        let copied = try await library.receiveInstallationFile(try Self.media(), for: creation) { _ in }
        #expect(copied.mediaStaged && !copied.needsInstallationFile)
        _ = try await library.stageWindows(copied)
    }

    @Test func restagesAnInstallationBeforeItStartsOver() async throws {
        let creation = MachineCreation(request: windowsRequest(), phase: .install)
        await store.record(creation)

        try await library.restage(creation)

        #expect(await store.restaged == [creation.id])
    }

    @Test func deletesACreationAndItsPassword() async throws {
        let creation = try await library.beginCreation(macOSRequest(), file: nil)

        await library.discardCreation(creation.id)

        #expect(try await library.creations().isEmpty)
        #expect(secrets.keys.isEmpty)
        _ = try await library.beginCreation(macOSRequest(), file: nil)
    }

    // A delete that comes after the creation joined the library finds no record, and leaves the machine's password.
    @Test func discardsNothingOfACreationThatJoinedTheLibrary() async throws {
        let (machine, _) = try await stageMacOS(macOSRequest())
        try await library.commitStaged(machine)

        #expect(await !library.discardCreation(machine.id))

        #expect(secrets.keys == [machine.id.description])
    }

    @Test func refusesACreationWithoutSpace() async throws {
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 2 << 30, free: 2 << 30))
        let template = MachineTemplate.macOS

        // The fake server gives no size for the newest image.
        await #expect(
            throws: ServiceError.insufficientSpace(
                needed: template.installedSize + template.downloadSize, available: 2 << 30, volume: "Macintosh HD",
                purpose: .creation)
        ) {
            try await library.beginCreation(macOSRequest(), file: nil)
        }
        #expect(try await library.creations().isEmpty)
        #expect(await images.requests.isEmpty)
    }

    // A machine deleted to make room gives its space back in the background (ADR-0053).
    @Test func waitsForDeletesBeforeRefusingACreation() async throws {
        let needed = MachineTemplate.macOS.installedSize + MachineTemplate.macOS.downloadSize
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 2 << 30, free: 2 << 30))
        await store.setDeletesUnderWay(freeing: LibraryVolume(name: "Macintosh HD", available: needed, free: needed))

        _ = try await library.beginCreation(macOSRequest(), file: nil)

        #expect(await store.settledDeletes == 1)
        #expect(try await library.creations().count == 1)
    }

    @Test func estimatesTheDownloadTheCopyAndTheSystem() async throws {
        let image = try #require(GuestImage.catalog.first { $0.id == "debian-13" })
        await images.setSize(400 << 20, of: image.url)
        let linux = try await library.estimate(template: "debian-13", diskSize: 32 << 30, file: nil)
        #expect(linux.download == 400 << 20 && linux.mediaCopy == 0)
        #expect(linux.system == (1120 << 20) + (1 << 30))
        #expect(linux.volumeName == "Macintosh HD" && linux.available == 1 << 40 && linux.isEnough)

        await images.cache("debian-13")
        let cached = try await library.estimate(template: "debian-13", diskSize: 32 << 30, file: nil)
        #expect(cached.download == 0 && cached.system == 1 << 30)

        let iso = InstallationFileInfo(name: "Win11_Arm64.iso", size: 6 << 30)
        let windows = try await library.estimate(template: "windows", diskSize: 64 << 30, file: iso)
        #expect(windows.download == 0 && windows.mediaCopy == 6 << 30 && windows.system == 24 << 30)
    }

    @Test func countsOnlyWhatAnEarlierDownloadDidNotKeep() async throws {
        let image = try #require(GuestImage.catalog.first { $0.id == "debian-13" })
        await images.setSize(400 << 20, of: image.url)
        await images.setDownloadedPart(100 << 20, of: "debian-13")
        #expect(try await library.estimate(template: "debian-13", diskSize: 32 << 30, file: nil).download == 300 << 20)

        await images.setSize(18 << 30, of: FakeRestoreImageCatalog.latest.url)
        await images.setDownloadedPart(10 << 30, of: "macos-26A434")
        #expect(try await library.estimate(template: "macos", diskSize: 64 << 30, file: nil).download == 8 << 30)
    }

    // Apple's server gives no size for the newest image: the template's stands in, less what a download kept.
    @Test func estimatesAMacOSDownloadAtTheTemplatesSizeWhenTheServerGivesNone() async throws {
        let template = MachineTemplate.macOS
        let estimate = try await library.estimate(template: "macos", diskSize: 64 << 30, file: nil)

        #expect(estimate.download == template.downloadSize && estimate.mediaCopy == 0)
        #expect(estimate.system == template.installedSize)
        #expect(await images.sizeRequests == [FakeRestoreImageCatalog.latest.url])
        await images.setDownloadedPart(10 << 30, of: "macos-26A434")
        let resumed = try await library.estimate(template: "macos", diskSize: 64 << 30, file: nil)
        #expect(resumed.download == template.downloadSize - (10 << 30))
    }

    // Without Apple's newest image there is no URL to ask a size of.
    @Test func estimatesAMacOSDownloadAtTheTemplatesSizeWhenTheNewestImageIsUnknown() async throws {
        restoreImages.refuseLatest("offline")

        let estimate = try await library.estimate(template: "macos", diskSize: 64 << 30, file: nil)

        #expect(estimate.download == MachineTemplate.macOS.downloadSize)
        #expect(estimate.system == MachineTemplate.macOS.installedSize)
        #expect(await images.sizeRequests.isEmpty)
        #expect(restoreImages.latestRequests == 1)
    }

    // A resumed IPSW creation installs from its staged copy: it downloads nothing, and Apple is not asked.
    @Test func resumesAnIPSWCreationWithTheSpaceItsInstallationNeeds() async throws {
        let installed = MachineTemplate.macOS.installedSize
        let file = try FakeHandedFiles.make(Data("IPSW".utf8), named: "UniversalMac_27.0.1_26A434_Restore.ipsw")
        var creation = try await library.beginCreation(macOSRequest(), file: file)
        creation = try await library.receiveInstallationFile(file, for: creation) { _ in }
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: installed, free: installed))
        let asked = restoreImages.latestRequests

        try await library.checkSpace(for: creation)

        #expect(restoreImages.latestRequests == asked)
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: installed - 1, free: installed - 1))
        await #expect(
            throws: ServiceError.insufficientSpace(
                needed: installed, available: installed - 1, volume: "Macintosh HD", purpose: .creation)
        ) {
            try await library.checkSpace(for: creation)
        }
    }

    // A resumed download from Apple goes on with the image it began, not a newer one.
    @Test func resumesAMacOSDownloadWithTheImageItBegan() async throws {
        var creation = try await library.beginCreation(macOSRequest(), file: nil)
        var began = FakeRestoreImageCatalog.latest
        began.build = "25Z100"
        began.url = URL(string: "https://updates.cdn-apple.com/fake/Older.ipsw") ?? began.url
        creation.restoreImage = began
        await images.setSize(16 << 30, of: began.url)
        await images.setDownloadedPart(6 << 30, of: "macos-25Z100")
        let needed = (10 << 30) + MachineTemplate.macOS.installedSize
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: needed, free: needed))

        try await library.checkSpace(for: creation)

        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: needed - 1, free: needed - 1))
        await #expect(throws: ServiceError.self) { try await library.checkSpace(for: creation) }
    }

    @Test func validatesWithTheSharedRule() async throws {
        var tooMany = request()
        tooMany.cpuCount = 64
        await #expect(
            throws: ServiceError.machineRequestRefused(MachineRequestProblem(.cpuCount, .tooManyCPUs(maximum: 10)))
        ) {
            try await library.beginCreation(tooMany, file: nil)
        }
        var windows = windowsRequest()
        windows.password = "pässword"
        let media = try Self.media()
        await #expect(throws: ServiceError.self) { try await library.beginCreation(windows, file: media) }
        #expect(try await library.creations().isEmpty)
    }

    // The request's check and the Mac's layouts refuse a value with its field, before anything is recorded: the wrong
    // input, 65 on the command line (ADR-0130 point 6).
    @Test func refusesARequestsLocaleAsWrongInput() async throws {
        var zone = macOSRequest()
        zone.locale = LocaleChoices(timeZone: "Mars/Base")
        var omarchy = request("arch", image: "omarchy")
        omarchy.memorySize = 8 << 30
        omarchy.diskSize = 64 << 30
        omarchy.display = DisplaySpec(width: 1920, height: 1080)
        omarchy.locale = LocaleChoices(timeZone: "Europe/Berlin")
        let cyrillic = (1...8).map {
            HostKeyboardLayout(id: "com.apple.keylayout.Cyrillic\($0)", languages: ["ru"], isASCIICapable: false)
        }
        var keyboards = macOSRequest()
        keyboards.locale = LocaleChoices(keyboards: cyrillic.map(\.id))
        let russian = MachineLibrary.fake(store: store, hostLocale: FakeHostLocale(installed: cyrillic + [.abc]))
        let refusals: [(MachineLibrary, MachineRequest, MachineRequestProblem)] = [
            (library, zone, MachineRequestProblem(.timeZone, .unknownMacTimeZone("Mars/Base"))),
            (library, omarchy, MachineRequestProblem(.language, .localeNotForSystem)),
            (russian, keyboards, MachineRequestProblem(.keyboard, .keyboardsNeedLatin(maximum: 7))),
        ]

        for (library, request, problem) in refusals {
            let error = await #expect(throws: ServiceError.self) { try await library.beginCreation(request, file: nil) }
            #expect(error == .machineRequestRefused(problem))
            #expect(error?.explanation.kind == .wrongInput && error?.explanation.code == "machineRequestRefused")
        }
        #expect(try await library.creations().isEmpty)
    }

    // MARK: - macOS

    func macOSRequest(password: String? = "secret", memory: UInt64 = 8 << 30) -> MachineRequest {
        MachineRequest(
            name: "mac", image: RestoreImage.catalogID, cpuCount: 4, memorySize: memory, diskSize: 64 << 30,
            password: password, enablesRemoteLogin: true)
    }

    @Test func stagesAMacOSMachineFromTheNewestRestoreImage() async throws {
        let (machine, install) = try await stageMacOS(macOSRequest())

        #expect(machine.operatingSystem == .macOS)
        #expect(machine.display == DisplaySpec(width: 2880, height: 1800, scale: 2))
        #expect(
            machine.source
                == ImageSource(image: "macos", build: "26A434", version: "27.0.1", macOSLocale: try Self.macLocale()))
        #expect(machine.account == GuestAccount(user: "me", enablesRemoteLogin: true))
        #expect(await store.staged[machine.id] == machine)
        guard case .macOS(let boot) = install.boot else {
            Issue.record("expected a macOS boot")
            return
        }
        #expect(boot.restoreImage == URL(filePath: "/fake/Images/macos-26A434/restore.ipsw"))
        #expect(install.network == nil)
        #expect(secrets.keys == [machine.id.description])
        // The name stays reserved until the installation ends.
        await #expect(throws: ServiceError.creationExists("mac", interrupted: true)) {
            try await library.beginCreation(macOSRequest(), file: nil)
        }

        try await library.commitStaged(machine)
        #expect(try await library.machine(named: "mac") == machine)
    }

    // ADR-0132: the image's version and the Mac's macOS at the installation, which iCloud and a refused start go by.
    @Test func aMacOSCreationRecordsItsImageAndTheMacsMacOS() async throws {
        let library = MachineLibrary.fake(
            store: store, images: images, restoreImages: restoreImages, secrets: secrets, hostNetwork: hostNetwork,
            defaultUser: "me", hostBuild: "27.0.1 (26A434)", settings: settings, hostLocale: hostLocale)
        let creation = try await library.beginCreation(macOSRequest(), file: nil)

        let (_, machine, _) = try await library.stageMacOS(creation) { _ in }

        #expect(
            machine.source
                == ImageSource(
                    image: "macos", build: "26A434", version: "27.0.1", installedOn: "27.0.1 (26A434)",
                    macOSLocale: try Self.macLocale()))
    }

    // MARK: - Language, region, time zone and keyboard (ADR-0125)

    // What osmatesd resolves on this Mac when a request leaves them out.
    static func macLocale(
        _ choices: LocaleChoices? = nil, host: HostLocale = FakeHostLocale.vietnam, forAgent: Bool = false
    ) throws -> MacOSLocale {
        try MacOSLocale.resolve(choices, host: host, installed: MacKeyMapSamples.layouts, forAgent: forAgent)
    }

    // What this Mac gives a Linux machine: glibc has no en_VN (ADR-0165).
    static let macLinuxLocale = LinuxLocale(
        locale: "en_US.UTF-8", localeSource: .macLanguage, timeZone: "Asia/Ho_Chi_Minh", keyboards: ["us"],
        keyboardSource: .mac)

    static let berlin = HostLocale(
        timeZone: "Europe/Berlin", language: "de", region: "DE",
        keyboards: [MacKeyMapSamples.layouts[5]], preferredLanguages: ["de-DE"])

    @Test func resolvesTheLocaleOnceAtTheStart() async throws {
        let creation = try await library.beginCreation(macOSRequest(), file: nil)
        #expect(creation.macOSLocale == (try Self.macLocale()))
        #expect(creation.request.locale == nil)
        #expect(try await library.creations().first?.macOSLocale == creation.macOSLocale)
    }

    @Test func keepsTheRequestAsGiven() async throws {
        var request = macOSRequest()
        request.locale = LocaleChoices(region: "gb", keyboards: ["Dvorak"])
        let creation = try await library.beginCreation(request, file: nil)
        #expect(creation.request.locale == LocaleChoices(region: "gb", keyboards: ["Dvorak"]))
        #expect(creation.macOSLocale?.region == "GB" && creation.macOSLocale?.locale == "en_GB")
        #expect(creation.macOSLocale?.keyboardLayouts == ["com.apple.keylayout.Dvorak"])
        #expect(creation.macOSLocale?.timeZone == "Asia/Ho_Chi_Minh")
        var refused = macOSRequest()
        refused.name = "mac2"
        refused.locale = LocaleChoices(keyboards: ["com.apple.inputmethod.Kotoeri"])
        await #expect(throws: ServiceError.self) { try await library.beginCreation(refused, file: nil) }
    }

    // A Mac that moved after the creation began does not move the machine.
    @Test func aResumeKeepsTheLocaleTheMacHadAtTheStart() async throws {
        _ = try await library.beginCreation(macOSRequest(), file: nil)
        hostLocale.set(Self.berlin)
        let recorded = try #require(try await library.creations().first)
        let (staged, machine, _) = try await library.stageMacOS(recorded) { _ in }
        #expect(machine.source?.macOSLocale == (try Self.macLocale()))
        let setUp = try await library.setUpSpec(for: staged, machine: machine)
        #expect(setUp?.provisioning?.locale?.timeZone == "Asia/Ho_Chi_Minh")
    }

    // Setup Assistant asks an IPSW older than macOS 27, which takes the Mac's defaults no further.
    @Test func dropsDefaultsWhenTheCopyIsOlderThan27() async throws {
        var older = FakeRestoreImageCatalog.latest
        older.version = "26.4"
        restoreImages.setFile(older)
        let file = try FakeHandedFiles.make(Data("IPSW".utf8), named: "UniversalMac_26.4_Restore.ipsw")
        var creation = try await library.beginCreation(macOSRequest(password: nil), file: file)
        #expect(creation.macOSLocale != nil, "the version is known once copied")
        creation = try await library.receiveInstallationFile(file, for: creation) { _ in }
        let (staged, machine, _) = try await library.stageMacOS(creation) { _ in }
        #expect(staged.macOSLocale == nil && machine.source?.macOSLocale == nil)
        #expect(try await library.creations().first?.macOSLocale == nil)

        var given = macOSRequest(password: nil)
        given.name = "given"
        given.locale = LocaleChoices(timeZone: "Europe/London")
        let file2 = try FakeHandedFiles.make(Data("IPSW".utf8), named: "UniversalMac_26.4_Restore.ipsw")
        var refused = try await library.beginCreation(given, file: file2)
        refused = try await library.receiveInstallationFile(file2, for: refused) { _ in }
        await #expect(throws: ServiceError.machineRequestRefused(MachineRequestProblem(.language, .localeNeedsSetUp))) {
            try await library.stageMacOS(refused) { _ in }
        }
    }

    @Test func theSetUpBootCarriesTheLocale() async throws {
        var request = macOSRequest()
        request.locale = LocaleChoices(
            languages: ["en-US", "en-GB"], region: "GB", keyboards: ["Dvorak"], timeZone: "Europe/London")
        let creation = try await library.beginCreation(request, file: nil)
        let (staged, machine, _) = try await library.stageMacOS(creation) { _ in }
        let setUp = try #require(try await library.setUpSpec(for: staged, machine: machine))
        #expect(setUp.provisioning?.locale == FakeHostLocale.london)
        #expect(setUp.guestKeyboards == ["com.apple.keylayout.Dvorak"])
    }

    @Test func theMachineRecordsWhatItsSetUpSet() async throws {
        let creation = try await library.beginCreation(macOSRequest(), file: nil)
        let (_, machine, _) = try await library.stageMacOS(creation) { _ in }
        try await library.recordSetUp(
            MacOSLocale.NotSet(
                timeZone: "Asia/Ho_Chi_Minh", systemLanguage: "xx",
                keyboardLayouts: ["com.apple.keylayout.ABC", "com.example.Other"]),
            of: machine.id)
        let recorded = try await library.stagedMachine(of: creation).source?.macOSLocale?.notSet
        #expect(
            recorded
                == MacOSLocale.NotSet(timeZone: "Asia/Ho_Chi_Minh", keyboardLayouts: ["com.apple.keylayout.ABC"]),
            "only values the set-up was given")
    }

    @Test func anAgentsCreationGetsUS() async throws {
        var request = macOSRequest()
        request.creator = "claude"
        let creation = try await library.beginCreation(request, file: nil)
        #expect(creation.macOSLocale?.keyboardLayouts == ["com.apple.keylayout.US"])
        #expect(creation.macOSLocale?.languages == ["en-VN", "vi-VN"])
    }

    @Test func checksTheHardwareModelOfAMacOSMachineOnly() async throws {
        let linux = try await create(request())
        let (mac, _) = try await stageMacOS(macOSRequest())
        try await library.commitStaged(mac)
        restoreImages.setHardwareModelRuns(false)

        try await library.checkHardware(of: linux)
        #expect(restoreImages.hardwareModelsAsked.isEmpty)
        await #expect(
            throws: ServiceError.hardwareModelUnsupported(machine: "mac", installedOn: nil, runningOn: nil)
        ) { try await library.checkHardware(of: mac) }
        #expect(restoreImages.hardwareModelsAsked == [store.bundle(for: mac.id).hardwareModel])
        restoreImages.setHardwareModelRuns(nil)
        try await library.checkHardware(of: mac)
    }

    // osmatesd's log keeps each refusal with the Mac's macOS at the installation and now, as the explanation writes them.
    @Test func aRefusedModelIsLoggedWithBothMacOSVersions() async throws {
        let logged = Locked<[String]>([])
        let library = MachineLibrary.fake(
            store: store, restoreImages: restoreImages, hostBuild: "27.0.1 (26A434)",
            log: { line in logged.withLock { $0.append(line) } })
        let mac = MachineConfiguration(
            name: "mac", operatingSystem: .macOS, cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30, network: nil,
            source: ImageSource(
                image: RestoreImage.catalogID, build: "26C100", version: "27.2.0", installedOn: "27.2 (26C100)"),
            account: GuestAccount(user: "ana"))
        let older = MachineConfiguration(
            name: "older", operatingSystem: .macOS, cpuCount: 2, memorySize: 4 << 30, diskSize: 64 << 30, network: nil,
            account: GuestAccount(user: "ana"))

        try await library.checkHardware(of: mac)
        restoreImages.setHardwareModelRuns(nil)
        try await library.checkHardware(of: mac)
        #expect(logged.value.isEmpty, "a model that runs or cannot be read is no refusal")

        restoreImages.setHardwareModelRuns(false)
        await #expect(throws: ServiceError.self) { try await library.checkHardware(of: mac) }
        await #expect(throws: ServiceError.self) { try await library.checkHardware(of: older) }
        #expect(
            logged.value == [
                "\(mac.id): macOS 27.0.1 (26A434) does not run its hardware model, installed on macOS 27.2 (26C100)",
                "\(older.id): macOS 27.0.1 (26A434) does not run its hardware model, installed on macOS unknown",
            ])
    }

    @Test func installsMacOSFromTheStagedIPSW() async throws {
        let file = try FakeHandedFiles.make(Data("IPSW".utf8), named: "UniversalMac_27.0.1_26A434_Restore.ipsw")
        let (_, install) = try await stageMacOS(macOSRequest(), file: file)

        guard case .macOS(let boot) = install.boot else {
            Issue.record("expected a macOS boot")
            return
        }
        let staged = store.stagingBundle(for: install.id).restoreImage
        #expect(boot.restoreImage == staged, "the worker installs from the copy, never the person's file")
        #expect(await store.received[staged] == Data("IPSW".utf8))
        #expect(restoreImages.loaded == [staged])
        #expect(try await library.creations().first?.restoreImage?.build == "26A434", "the library shows its version")
        #expect(await images.requests.isEmpty, "nothing is downloaded")
    }

    // The framework loads an IPSW from a path, and osmatesd has none to the person's file until it copies it.
    @Test func leavesAnIPSWForItsCopy() async throws {
        let file = try FakeHandedFiles.make(Data("IPSW".utf8), named: "Restore.ipsw")

        let info = try await library.inspect(file, for: RestoreImage.catalogID)

        #expect(info == InstallationFileInfo(name: "Restore.ipsw", size: 4))
        #expect(restoreImages.loaded.isEmpty)
        #expect(await store.received.isEmpty)
    }

    @Test func refusesAFileThatIsNotARestoreImageOnceCopied() async throws {
        restoreImages.refuseFiles("The file is not a macOS restore image.")
        let file = try FakeHandedFiles.make(Data("garbage".utf8), named: "Restore.ipsw")

        await #expect(throws: ServiceError.imageUnavailable("Restore.ipsw: The file is not a macOS restore image.")) {
            try await stageMacOS(macOSRequest(), file: file)
        }
        #expect(await store.staged.isEmpty)
    }

    @Test func refusesAnUnsupportedIPSWBeforeInstalling() async throws {
        var demanding = FakeRestoreImageCatalog.latest
        demanding.minimumCPUCount = 8
        restoreImages.setFile(demanding)
        let file = try FakeHandedFiles.make(Data("IPSW".utf8), named: "Restore.ipsw")

        await #expect(
            throws: ServiceError.machineRequestRefused(MachineRequestProblem(.cpuCount, .tooFewCPUs(minimum: 8)))
        ) {
            try await stageMacOS(macOSRequest(), file: file)
        }
        #expect(await store.staged.isEmpty)
    }

    @Test func refusesLessThanMacOSNeeds() async throws {
        await #expect(throws: ServiceError.self) {
            try await library.beginCreation(macOSRequest(memory: 2 << 30), file: nil)
        }
        await #expect(throws: ServiceError.self) {
            try await library.beginCreation(macOSRequest(password: "abc"), file: nil)
        }
        #expect(try await library.creations().isEmpty)
        #expect(secrets.keys.isEmpty)
    }

    // ADR-0080: the set-up boot is the staged machine's own, with the account from the Keychain.
    @Test func givesTheSetUpBootTheAccountTheNetworkAndRemoteLogin() async throws {
        let creation = try await library.beginCreation(macOSRequest(), file: nil)
        let (staged, machine, install) = try await library.stageMacOS(creation) { _ in }

        let setUp = try #require(try await library.setUpSpec(for: staged, machine: machine))

        #expect(
            setUp.provisioning
                == GuestProvisioning(
                    fullName: "me", user: "me", password: "secret", enablesRemoteLogin: true,
                    locale: try Self.macLocale()))
        #expect(setUp.network == machine.network && setUp.network != nil, "the installer had none")
        #expect(setUp.display == machine.display)
        #expect(setUp.id == install.id && setUp.disks == install.disks)
        guard case .macOS(let boot) = setUp.boot else {
            Issue.record("expected a macOS boot")
            return
        }
        #expect(boot.restoreImage == nil)
        #expect(try await library.stagedMachine(of: staged) == machine)
        let setUpCreation = try await library.beginSetUp(staged)
        #expect(setUpCreation.phase == .setUp)
        #expect(await store.records[creation.id]?.phase == .setUp)
    }

    @Test func theSetUpBootLeavesRemoteLoginOffUnlessAsked() async throws {
        var request = macOSRequest()
        request.enablesRemoteLogin = false
        let creation = try await library.beginCreation(request, file: nil)
        let (staged, machine, _) = try await library.stageMacOS(creation) { _ in }

        let setUp = try #require(try await library.setUpSpec(for: staged, machine: machine))

        #expect(setUp.provisioning?.enablesRemoteLogin == false)
    }

    // A set-up's system is on its disk already: Resume needs no room for an install.
    @Test func resumesASetUpWithoutRoomForAnInstall() async throws {
        let creation = try await library.beginCreation(macOSRequest(), file: nil)
        let (staged, _, _) = try await library.stageMacOS(creation) { _ in }
        let setUp = try await library.beginSetUp(staged)
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 1 << 30, free: 1 << 30))

        try await library.checkSpace(for: setUp)

        await #expect(throws: ServiceError.self) { try await library.checkSpace(for: staged) }
    }

    // macOS before 27 ignores provisioning: Setup Assistant runs and the package is installed by hand (ADR-0019).
    @Test func noSetUpWithoutAnAccountImage() async throws {
        var older = FakeRestoreImageCatalog.latest
        older.version = "26.6"
        restoreImages.setFile(older)
        let file = try FakeHandedFiles.make(Data("IPSW".utf8), named: "UniversalMac_26.6.ipsw")
        var creation = try await library.beginCreation(macOSRequest(password: nil), file: file)
        creation = try await library.receiveInstallationFile(file, for: creation) { _ in }

        let (staged, machine, _) = try await library.stageMacOS(creation) { _ in }

        #expect(try await library.setUpSpec(for: staged, machine: machine) == nil)
    }

    // A handed IPSW of macOS 27 or later needs the password it could not be asked for before its copy.
    @Test func refusesAnIPSWOfMacOS27WithoutAPassword() async throws {
        let file = try FakeHandedFiles.make(Data("IPSW".utf8), named: "UniversalMac_27.0.1.ipsw")
        var creation = try await library.beginCreation(macOSRequest(password: nil), file: file)
        creation = try await library.receiveInstallationFile(file, for: creation) { _ in }

        await #expect(throws: ServiceError.machineRequestRefused(MachineRequestProblem(.password, .passwordRequired))) {
            try await library.stageMacOS(creation) { _ in }
        }
        #expect(await store.staged.isEmpty)
    }

    @Test func aLibraryMachineStartsWithoutProvisioning() async throws {
        let (machine, _) = try await stageMacOS(macOSRequest())
        try await library.commitStaged(machine)

        let spec = try await library.startSpec(for: machine)

        #expect(spec.provisioning == nil)
        #expect(try await library.password(of: machine) == "secret", "the password stays for signing in")
    }

    @Test func macOSMachinesHaveNoSeed() async throws {
        let (machine, _) = try await stageMacOS(macOSRequest())
        try await library.commitStaged(machine)

        try await library.refreshSeed(of: machine)

        #expect(await store.rewrittenSeeds[machine.id] == nil)
    }

    // MARK: - Windows

    static func media() throws -> HandedFile {
        try FakeHandedFiles.make(Data("ISO".utf8), named: "Win11_Arm64.iso")
    }

    // What the 26300 ISO installs for this repository's Mac: en_VN, which Windows lacks, gives Vietnamese formats.
    static let vietnamPro = WindowsSetup(
        imageIndex: 3, imageEditionID: "Professional", edition: "Professional", build: "26300.9457",
        language: "en-US", region: "vi-VN", regionSource: .macRegion, keyboards: ["0409:00000409"],
        keyboardSource: .mac, timeZone: "SE Asia Standard Time", timeZoneSource: .mac)

    func windowsRequest(name: String = "win", password: String? = "secret", memory: UInt64 = 8 << 30)
        -> MachineRequest
    {
        MachineRequest(
            name: name, image: WindowsInstallation.catalogID, cpuCount: 4, memorySize: memory, diskSize: 64 << 30,
            installationFileName: "Win11_Arm64.iso", password: password)
    }

    @Test func stagesHandedWindowsMedia() async throws {
        let (machine, install) = try await stageWindows(windowsRequest())

        #expect(machine.operatingSystem == .windows)
        #expect(machine.network != nil && install.network == nil, "Setup runs without the machine's network")
        #expect(machine.display == DisplaySpec(width: 2880, height: 1800, scale: 2))
        // Pro from the ISO's third image, with this Mac's region, keyboard and zone (ADR-0115).
        #expect(machine.source == ImageSource(image: "windows", build: "26300.9457", windows: Self.vietnamPro))
        #expect(await store.staged[machine.id] == machine)
        let bundle = store.stagingBundle(for: machine.id)
        #expect(await store.received[bundle.installationMedia] == Data("ISO".utf8))
        #expect(
            await store.answerFiles[machine.id]
                == WindowsAnswerFile(
                    computerName: "WIN", user: "me", password: "secret", scale: 2, setup: Self.vietnamPro))
        #expect(await store.clocks[machine.id] == RealTimeClockOffset(seconds: 25200))
        #expect(await images.requests == ["edk2-secure-boot"])
        #expect(
            install.boot
                == .firmware(
                    FirmwareBoot(
                        code: bundle.firmwareCode, variables: bundle.variableStore, tpmState: bundle.tpmState,
                        realTimeClock: bundle.realTimeClock, processor: .standard)))
        // The answer disc boots Setup from the first drive (ADR-0051), both drives OSMates' own (ADR-0152).
        #expect(install.disks == [DiskSpec(image: bundle.rootDisk)])
        #expect(
            install.discDrives == [
                DiscDrive(disc: bundle.answerFile, isRequired: true),
                DiscDrive(disc: bundle.installationMedia, isRequired: true),
            ])
        try install.validate()
        await #expect(throws: ServiceError.creationExists("win", interrupted: true)) {
            try await stageWindows(windowsRequest())
        }

        // The machine that joins the library has its disk alone; the Keychain keeps the password for signing in.
        try await library.commitStaged(machine)
        #expect(library.spec(for: machine).disks.count == 1)
        #expect(library.spec(for: machine).discDrives == [DiscDrive()], "an empty DVD drive")
        #expect(try secrets.secret(for: machine.id.description) == "secret")
    }

    // MARK: - A Windows ISO read before its copy (ADR-0115)

    @Test func inspectionReadsTheISOWithTheMacsDefaults() async throws {
        let info = try await library.inspect(try Self.media(), for: WindowsInstallation.catalogID)
        #expect(info.windows == .media(WindowsMediaSamples.microsoft26300))
        #expect(info.windowsDefaults == Self.vietnamPro)
        #expect(await images.windowsMediaReads == ["Win11_Arm64.iso"])
        await images.setWindowsReading(.unsuitable(.architecture(9, evaluation: false)))
        let refused = try await library.inspect(try Self.media(), for: WindowsInstallation.catalogID)
        #expect(refused.windows == .unsuitable(.architecture(9, evaluation: false)) && refused.windowsDefaults == nil)
    }

    // Before the name is kept, the record written or a byte copied.
    @Test func refusesMediaItCannotInstallBeforeAnythingIsRecorded() async throws {
        await images.setWindowsReading(.unsuitable(.architecture(9, evaluation: true)))
        await #expect(
            throws: ServiceError.installationMediaRefused(
                creation: nil, file: "Win11_Arm64.iso", .architecture(9, evaluation: true))
        ) {
            try await library.beginCreation(windowsRequest(), file: try Self.media())
        }
        #expect(try await library.creations().isEmpty)
        #expect(await store.received.isEmpty)
        #expect(secrets.keys.isEmpty)
        await images.setWindowsReading(.media(WindowsMediaSamples.microsoft26300))
        _ = try await library.beginCreation(windowsRequest(), file: try Self.media())
    }

    @Test func recordsTheSetupOnceAndKeepsTheKeyInTheKeychain() async throws {
        var request = windowsRequest()
        request.windows = WindowsChoices(edition: "home")
        request.productKey = "abcde-fghij-klmno-pqrst-uvwxy"
        let creation = try await library.beginCreation(request, file: try Self.media())
        let setup = try #require(creation.windowsSetup)
        #expect(setup.edition == "Core" && setup.imageIndex == 1 && setup.usesProductKey)
        #expect(try secrets.secret(for: "\(creation.id).product-key") == "ABCDE-FGHIJ-KLMNO-PQRST-UVWXY")
        let record = try #require(await store.records[creation.id])
        #expect(record.request.productKey == nil && record.windowsSetup == setup)
        #expect(!String(decoding: try record.encoded(), as: UTF8.self).contains("ABCDE"))
        #expect(creation.forClients.request.productKey == nil)

        // The Mac moved meanwhile: a resume installs what was recorded.
        hostLocale.set(HostLocale(timeZone: "Europe/Berlin", language: "de", region: "DE", keyboards: []))
        let received = try await library.receiveInstallationFile(try Self.media(), for: creation) { _ in }
        let (_, machine, _) = try await library.stageWindows(received)
        #expect(machine.source?.windows == setup)
        let answers = try #require(await store.answerFiles[machine.id])
        #expect(answers.productKey == "ABCDE-FGHIJ-KLMNO-PQRST-UVWXY" && answers.setup.region == "vi-VN")
        try await library.commitStaged(machine)
        #expect(try secrets.secret(for: "\(creation.id).product-key") == nil)
    }

    @Test func aDiscardedCreationTakesItsKey() async throws {
        var request = windowsRequest()
        request.windows = WindowsChoices(edition: "home")
        request.productKey = "ABCDE-FGHIJ-KLMNO-PQRST-UVWXY"
        let creation = try await library.beginCreation(request, file: try Self.media())
        await library.discardCreation(creation.id)
        #expect(secrets.keys.isEmpty)
    }

    // A file handed again holds the edition at another index, or lacks it and is refused, the creation waiting.
    @Test func aResumedFileIsReadAgain() async throws {
        var request = windowsRequest()
        request.windows = WindowsChoices(edition: "education")
        let creation = try await library.beginCreation(request, file: try Self.media())
        let moved = WindowsMedia(
            imageFile: .esd,
            images: [
                WindowsImage(index: 6, editionID: "Professional", build: 26300, revision: 9500, languages: ["en-US"])
            ])
        await images.setWindowsReading(.media(moved), for: "moved.iso")
        let again = try await library.receiveInstallationFile(
            try FakeHandedFiles.make(Data("ISO".utf8), named: "moved.iso"), for: creation
        ) { _ in }
        #expect(again.windowsSetup?.imageIndex == 6 && again.windowsSetup?.build == "26300.9500")
        #expect(again.windowsSetup?.upgradeKey == "NW6C2-QMPVW-D7KKK-3GKT6-VCFB2")
        await images.setWindowsReading(.media(WindowsMediaSamples.german26300), for: "german.iso")
        await #expect(
            throws: ServiceError.installationMediaRefused(
                creation: "win", file: "german.iso", .lacksEdition("Professional", language: "en-US"))
        ) {
            try await library.receiveInstallationFile(
                try FakeHandedFiles.make(Data("ISO".utf8), named: "german.iso"), for: again
            ) { _ in }
        }
    }

    // An agent's machine gets US, as it gets no clipboard (ADR-0077 point 4).
    @Test func anAgentsMachineTypesOnUS() async throws {
        hostLocale.set(
            HostLocale(
                timeZone: "Europe/Paris", language: "fr", region: "FR",
                keyboards: [
                    HostKeyboardLayout(id: "com.apple.keylayout.French", languages: ["fr"], isASCIICapable: true)
                ]))
        var request = windowsRequest()
        let person = try await library.beginCreation(request, file: try Self.media())
        #expect(person.windowsSetup?.keyboards == ["0409:0000040C"])
        request.name = "agents"
        request.creator = "claude"
        let agents = try await library.beginCreation(request, file: try Self.media())
        #expect(agents.windowsSetup?.keyboards == ["0409:00000409"] && agents.windowsSetup?.keyboardSource == .agent)
        #expect(agents.windowsSetup?.timeZone == "Romance Standard Time" && agents.windowsSetup?.region == "fr-FR")
    }

    // A Retina window of 1440 x 900 points, one guest pixel to a screen pixel, at 200% (ADR-0044).
    @Test func createsWindowsMachinesAt2880x1800Scale2() async throws {
        let (machine, _) = try await stageWindows(windowsRequest())
        #expect(machine.display == DisplaySpec(width: 2880, height: 1800, scale: 2))
        var request = windowsRequest(name: "small")
        request.display = DisplaySpec(width: 1920, height: 1200)
        let (small, _) = try await stageWindows(request)
        #expect(small.display == DisplaySpec(width: 1920, height: 1200))
        #expect(
            await store.answerFiles[small.id]
                == WindowsAnswerFile(
                    computerName: "SMALL", user: "me", password: "secret", scale: 1, setup: Self.vietnamPro))
    }

    @Test func setsTheDisplayOfAStoppedMachine() async throws {
        let (machine, _) = try await stageWindows(windowsRequest())
        try await library.commitStaged(machine)
        try await library.setDisplay(DisplaySpec(width: 1600, height: 1000), of: machine)
        #expect(try await library.machine(named: "win").display == DisplaySpec(width: 1600, height: 1000))
    }

    @Test func refusesADisplayOutsideTheRule() async throws {
        let (machine, _) = try await stageWindows(windowsRequest())
        try await library.commitStaged(machine)
        // A 6K screen's size is past the 64 MiB of framebuffer viogpudo takes (ADR-0206).
        for display in [DisplaySpec(width: 1600, height: 1000, scale: 2), DisplaySpec(width: 6016, height: 3384)] {
            await #expect(throws: ServiceError.self) { try await library.setDisplay(display, of: machine) }
        }
        #expect(try await library.machine(named: "win").display == DisplaySpec(width: 2880, height: 1800, scale: 2))
        // A Linux display at scale 2 is whole points, and its EDID holds 12 bits a side (ADR-0157).
        let linux = try await create(request())
        for display in [DisplaySpec(width: 1600, height: 1001, scale: 2), DisplaySpec(width: 4096, height: 2160)] {
            await #expect(throws: ServiceError.self) { try await library.setDisplay(display, of: linux) }
        }
        try await library.setDisplay(DisplaySpec(width: 1600, height: 1000, scale: 2), of: linux)
    }

    @Test func createsWindowsAndLinuxMachinesSharingByDefault() async throws {
        #expect(try await stageWindows(windowsRequest()).0.clipboard == .both)
        var off = windowsRequest(name: "quiet")
        off.clipboard = .off
        #expect(try await stageWindows(off).0.clipboard == .off)
        #expect(try await create(request()).clipboard == .both)
        var linux = request("shared")
        linux.clipboard = .toMac
        #expect(try await create(linux).clipboard == .toMac)
    }

    @Test func clonesKeepOrOverrideSharing() async throws {
        let (source, _) = try await stageWindows(windowsRequest())
        try await library.commitStaged(source)

        let kept = try await library.clone(
            source, files: nil, snapshot: nil, as: "kept", isEphemeral: false, owner: nil)
        let changed = try await library.clone(
            source, files: nil, snapshot: nil, as: "changed", isEphemeral: false, owner: nil, clipboard: .toGuest)

        #expect(kept.clipboard == .both && changed.clipboard == .toGuest)
        try await library.record(.clipboard(.toMac), for: kept)
        #expect(try await library.machine(named: "kept").clipboard == .toMac)
    }

    // Rosetta is the machine's setting, which every clone keeps, a throwaway run's and an agent's too (ADR-0134).
    @Test func clonesKeepRosetta() async throws {
        let source = try await create(request())
        #expect(source.rosetta == nil, "off for a new machine")
        try await library.record(.rosetta(true), for: source)
        let on = try await library.machine(named: source.name)

        let kept = try await library.clone(on, files: nil, snapshot: nil, as: "kept", isEphemeral: false, owner: nil)
        let run = try await library.clone(
            on, files: nil, snapshot: nil, as: "run", isEphemeral: true, owner: nil, creator: "claude-code")
        #expect(kept.rosetta == true && run.rosetta == true)
    }

    // Only a preset sets a clone's recording; an agent's clone of a recorded machine is recorded (ADR-0101 point 2).
    @Test func aCloneKeepsItsSourcesRecording() async throws {
        let (source, _) = try await stageWindows(windowsRequest())
        try await library.commitStaged(source)
        try await library.record(.recording(.on), for: source)
        let recorded = try await library.machine(named: source.name)

        let kept = try await library.clone(
            recorded, files: nil, snapshot: nil, as: "kept", isEphemeral: false, owner: nil)
        let off = try await library.clone(
            recorded, files: nil, snapshot: nil, as: "off", isEphemeral: false, owner: nil, recording: .off)
        #expect(kept.recording == .on && off.recording == nil)
        try await library.record(.recording(.off), for: source)
        let plain = try await library.machine(named: source.name)
        let sandbox = try await library.clone(
            plain, files: nil, snapshot: nil, as: "sbx", isEphemeral: true, owner: nil, recording: .on)
        #expect(plain.recording == nil && sandbox.recording == .on)
    }

    @Test func refusesAWindowsMachineThatCannotInstall() async throws {
        var withoutFile = windowsRequest()
        withoutFile.installationFileName = nil
        await #expect(throws: ServiceError.self) { try await library.beginCreation(withoutFile, file: nil) }
        // Windows takes the host name as its computer name (ADR-0235).
        var tooLong = windowsRequest()
        tooLong.hostName = "a-name-too-long1"
        var digits = windowsRequest()
        digits.hostName = "2026"
        for request in [
            windowsRequest(password: nil), windowsRequest(password: ""), windowsRequest(memory: 2 << 30), tooLong,
            digits,
        ] {
            let media = try Self.media()
            await #expect(throws: ServiceError.self) { try await library.beginCreation(request, file: media) }
        }
        #expect(try await library.creations().isEmpty)
        _ = try await stageWindows(windowsRequest())
    }

    // MARK: - Names, failures and lookups

    @Test func refusesUnknownImagesAndInvalidRequests() async throws {
        await #expect(throws: ServiceError.unknownImage("plan9")) { try await create(request(image: "plan9")) }
        await #expect(throws: ServiceError.self) { try await create(request("Not/A Name")) }
        await #expect(throws: ServiceError.self) { try await create(request(user: "Root User")) }
        #expect(await images.requests.isEmpty)
    }

    @Test func refusesASecondMachineWithTheSameName() async throws {
        _ = try await create(request())
        await #expect(throws: ServiceError.machineExists("dev")) { try await create(request()) }
    }

    @Test func reservesANameWhileItsImageDownloads() async throws {
        await images.holdRequests()
        let first = Task { try await create(request()) }
        while await images.requests.isEmpty { await Task.yield() }

        await #expect(throws: ServiceError.creationExists("dev", interrupted: true)) { try await create(request()) }
        // Other requests are served meanwhile.
        #expect(try await library.machines().isEmpty)

        await images.release()
        _ = try await first.value
        #expect(try await library.machines().map(\.name) == ["dev"])
    }

    @Test func reportsImageAndStorageFailures() async throws {
        await images.setFailure(TestFailure())
        await #expect(throws: ServiceError.imageUnavailable("simulated failure")) { try await create(request()) }
        #expect(try await library.creations().map(\.name) == ["dev"], "kept for Resume or Delete")
        await images.setFailure(nil)
        await store.setFailure(TestFailure())
        await #expect(throws: ServiceError.storageFailed("simulated failure")) { try await create(request("web")) }
    }

    @Test func findsMachinesByNameOrIdentifier() async throws {
        let machine = try await create(request())
        #expect(try await library.machine(named: "dev") == machine)
        #expect(try await library.machine(named: machine.id.description.lowercased()) == machine)
        await #expect(throws: ServiceError.noSuchMachine("web")) { try await library.machine(named: "web") }
    }

    // MARK: - Thumbnails

    @Test func savesAndReadsAThumbnail() async throws {
        let machine = try await create(request())

        await library.saveThumbnail(FakeMachineControl.png, for: machine.id)

        #expect(await library.thumbnail(of: machine.id)?.png == FakeMachineControl.png)
        #expect(await library.thumbnail(of: VirtualMachineID()) == nil)
    }

    // MARK: - Clones

    @Test func clonesWithANewIdentity() async throws {
        let source = try await create(request())
        try secrets.store("secret", for: source.id.description)
        let owner = MachineOwner(processIdentifier: 42, startedAt: Date(timeIntervalSince1970: 1000))

        let clone = try await library.clone(
            source, files: nil, snapshot: nil, as: "dev-copy", isEphemeral: true, owner: owner)

        #expect(clone.id != source.id && clone.name == "dev-copy")
        #expect(clone.network?.macAddress != source.network?.macAddress)
        #expect(clone.origin == MachineOrigin(machine: source.id, name: source.name))
        #expect(clone.isEphemeral && clone.owner == owner)
        #expect(clone.account == source.account && clone.diskSize == source.diskSize)
        #expect(await store.clones.first?.source == source.id)
        // cloud-init sees a new instance, so it sets the new host name and makes new host keys.
        #expect(await store.seeds[clone.id]?.instanceID == clone.id.description.lowercased())
        #expect(await store.seeds[clone.id]?.hostname == "dev-copy")
        #expect(try await library.password(of: clone) == "secret")
    }

    @Test func refusesACloneWithATakenName() async throws {
        let source = try await create(request())

        await #expect(throws: ServiceError.machineExists(source.name)) {
            try await library.clone(source, files: nil, snapshot: nil, as: source.name, isEphemeral: false, owner: nil)
        }
    }
}

// Limits, the policy of clones and retention (ADR-0079).
extension MachineLibraryTests {
    @Test func limitsCombineHostEngineAndRequirements() async throws {
        let linux = try await create(request())
        #expect(library.resourceLimits(of: linux).cpuCounts == 1...10)
        var windows = linux
        windows.operatingSystem = .windows
        #expect(library.resourceLimits(of: windows).cpuCounts == 2...10)
        #expect(library.resourceLimits(of: windows).memorySizes.lowerBound == 4 << 30)
    }

    @Test func macOSRecordsItsRequirements() async throws {
        let (machine, _) = try await stageMacOS(macOSRequest())
        #expect(machine.requirements == MachineRequirements(FakeRestoreImageCatalog.latest))
    }

    @Test func ephemeralClonesAndThrowawayRunsTakeNone() async throws {
        let source = try await create(request())
        let kept = try await library.clone(
            source, files: nil, snapshot: nil, as: "copy", isEphemeral: false, owner: nil)
        let throwaway = try await library.clone(
            source, files: nil, snapshot: nil, as: "scratch", isEphemeral: true, owner: nil)
        #expect(kept.snapshotPolicy == source.snapshotPolicy)
        #expect(throwaway.snapshotPolicy == .none)
    }

    // MARK: - Discs (ADR-0152)

    static let disc = URL(filePath: "/Users/me/osmdisc1.iso")
    static let otherDisc = URL(filePath: "/Users/me/osmdisc2.iso")

    func machine(withDisc disc: URL?) async throws -> MachineConfiguration {
        var source = try await create(request())
        source.disc = disc
        try await store.update(source)
        return source
    }

    func memorySnapshot(of machine: MachineConfiguration, disc: URL?) async throws -> SnapshotRecord {
        var snapshot = try await library.newSnapshot(named: "memory", hardware: machine.hardware, includingMemory: true)
        snapshot.networkPath = .direct
        snapshot.disc = disc
        try await library.stageSnapshot(snapshot, of: machine)
        try await library.commitSnapshot(snapshot, of: machine)
        return snapshot
    }

    @Test func aCloneKeepsTheDisc() async throws {
        let source = try await machine(withDisc: Self.disc)
        let clone = try await library.clone(
            source, files: nil, snapshot: nil, as: "copy", isEphemeral: false, owner: nil)
        #expect(clone.disc == Self.disc)
    }

    @Test func anAgentsCloneAndAThrowawayRunsCloneHaveNoDisc() async throws {
        let source = try await machine(withDisc: Self.disc)
        let agents = try await library.clone(
            source, files: nil, snapshot: nil, as: "agents", isEphemeral: false, owner: nil, creator: "claude-code")
        let run = try await library.clone(
            source, files: nil, snapshot: nil, as: "run", isEphemeral: true, owner: nil, keepsDisc: false)
        #expect(agents.disc == nil && run.disc == nil)
    }

    @Test func aCloneOfAMemorySnapshotTakesItsDisc() async throws {
        let source = try await machine(withDisc: Self.disc)
        let snapshot = try await memorySnapshot(of: source, disc: Self.otherDisc)
        let clone = try await library.clone(
            source, files: library.snapshotFiles(snapshot, of: source), snapshot: snapshot, as: "copy",
            isEphemeral: false, owner: nil)
        #expect(clone.disc == Self.otherDisc)
    }

    @Test func aMemoryRevertPutsTheSnapshotsDiscBack() async throws {
        let machine = try await machine(withDisc: Self.disc)
        let withOther = try await memorySnapshot(of: machine, disc: Self.otherDisc)
        #expect(try await library.revert(machine, to: withOther).disc == Self.otherDisc)
        var empty = try await library.newSnapshot(named: "empty", hardware: machine.hardware, includingMemory: true)
        empty.networkPath = .direct
        try await library.stageSnapshot(empty, of: machine)
        try await library.commitSnapshot(empty, of: machine)
        #expect(try await library.revert(machine, to: empty).disc == nil, "its drive was empty")
    }

    @Test func aDiskRevertKeepsTheDisc() async throws {
        let machine = try await machine(withDisc: Self.disc)
        let snapshot = try await snapshot(of: machine, in: library)
        #expect(try await library.revert(machine, to: snapshot).disc == Self.disc)
    }

    @Test func installAndSetUpSpecsHaveNoDiscDrives() async throws {
        _ = try await library.beginCreation(macOSRequest(), file: nil)
        let recorded = try #require(try await library.creations().first)
        let (staged, machine, install) = try await library.stageMacOS(recorded) { _ in }
        #expect(install.discDrives == nil && !install.takesDiscsWhileRunning)
        #expect(try await library.setUpSpec(for: staged, machine: machine)?.discDrives == nil)
        #expect(library.spec(for: machine).discDrives == [DiscDrive()], "the machine has its drive from then on")
    }

    @Test func checksAShutDownMachinesDiscByItsPathAlone() throws {
        try library.checkDisc(Self.disc)
        #expect(throws: ServiceError.discUnavailable(disc: "disk.img", reason: .protected)) {
            try library.checkDisc(library.protectedFolders[0].appending(path: "x.osmate/disk.img"))
        }
        #expect(throws: ServiceError.self) { try library.checkDisc(URL(string: "https://example.com/x.iso")!) }
    }

    @Test func aCloneOverTheLimitsIsRefused() async throws {
        var source = try await create(request())
        source.memorySize = 64 << 30
        try await store.update(source)
        await #expect(throws: ServiceError.self) {
            _ = try await library.clone(source, files: nil, snapshot: nil, as: "copy", isEphemeral: false, owner: nil)
        }
    }
}

// The build each library machine records: at its creation, a start, a revert and a clone of a snapshot (ADR-0094).
extension MachineLibraryTests {
    // This test's store, in a library that build A runs.
    func onA() -> MachineLibrary {
        .fake(
            store: store, images: images, restoreImages: restoreImages, secrets: secrets, hostNetwork: hostNetwork,
            defaultUser: "me", appBuild: FakeInstalledApp.a)
    }

    func machine(lastRanOn build: AppBuild?, isEphemeral: Bool = false, in library: MachineLibrary) async throws
        -> MachineConfiguration
    {
        let creation = try await library.beginCreation(request(), file: nil)
        var machine = try await library.finishLinuxCreation(creation) { _ in }
        machine.lastBuild = build
        machine.isEphemeral = isEphemeral
        try await store.update(machine)
        return machine
    }

    func snapshot(of machine: MachineConfiguration, in library: MachineLibrary) async throws -> SnapshotRecord {
        let snapshot = try await library.newSnapshot(named: "clean", hardware: machine.hardware, includingMemory: false)
        try await library.stageSnapshot(snapshot, of: machine)
        try await library.commitSnapshot(snapshot, of: machine)
        return snapshot
    }

    func lastBuild(of name: String) async throws -> AppBuild? {
        try await library.machine(named: name).lastBuild
    }

    @Test func aNewMachineRecordsTheBuildThatMadeIt() async throws {
        let library = onA()
        let creation = try await library.beginCreation(request(), file: nil)

        let machine = try await library.finishLinuxCreation(creation) { _ in }

        #expect(machine.lastBuild?.isIdentical(to: FakeInstalledApp.a) == true)
        #expect(try await lastBuild(of: "dev")?.isIdentical(to: FakeInstalledApp.a) == true)
    }

    // The clone holds the state its source last ran.
    @Test func aCloneKeepsItsSourcesBuild() async throws {
        let library = onA()
        let source = try await machine(lastRanOn: FakeInstalledApp.b, in: library)

        let clone = try await library.clone(
            source, files: nil, snapshot: nil, as: "copy", isEphemeral: false, owner: nil)

        #expect(clone.lastBuild?.isIdentical(to: FakeInstalledApp.b) == true)
        #expect(try await lastBuild(of: "copy")?.isIdentical(to: FakeInstalledApp.b) == true)
    }

    // The source's snapshot keeps the state the clone starts from, as after a revert.
    @Test func aCloneOfASnapshotRecordsTheBuildThatMadeIt() async throws {
        let library = onA()
        let source = try await machine(lastRanOn: FakeInstalledApp.b, in: library)
        let snapshot = try await snapshot(of: source, in: library)

        let clone = try await library.clone(
            source, files: library.snapshotFiles(snapshot, of: source), snapshot: snapshot, as: "copy",
            isEphemeral: false, owner: nil)

        #expect(clone.lastBuild?.isIdentical(to: FakeInstalledApp.a) == true)
    }

    @Test func aRevertRecordsTheRunningBuild() async throws {
        let library = onA()
        let machine = try await machine(lastRanOn: FakeInstalledApp.b, in: library)
        let snapshot = try await snapshot(of: machine, in: library)
        let writes = await store.configurationWrites

        let reverted = try await library.revert(machine, to: snapshot)

        #expect(reverted.lastBuild?.isIdentical(to: FakeInstalledApp.a) == true)
        #expect(try await lastBuild(of: "dev")?.isIdentical(to: FakeInstalledApp.a) == true)
        #expect(await store.configurationWrites == writes + 1)
    }

    // None, as in a bundle made before the record, is recorded; so are a rebuild of one version and a build of another
    // version that shares its signature, as unsigned builds do.
    @Test func recordsTheBuildOnlyWhenItChanges() async throws {
        let library = onA()
        let machine = try await machine(lastRanOn: FakeInstalledApp.a, in: library)
        let writes = await store.configurationWrites

        try await library.recordBuild(of: machine.id)
        #expect(await store.configurationWrites == writes)

        for earlier: AppBuild? in [
            nil,
            AppBuild(version: "0.2.0", signature: "cccc3333", engine: "e1"),
            AppBuild(version: "0.1.0", signature: FakeInstalledApp.a.signature, engine: "e1"),
        ] {
            var ran = try await library.machine(named: "dev")
            ran.lastBuild = earlier
            try await store.update(ran)
            let before = await store.configurationWrites
            try await library.recordBuild(of: machine.id)
            #expect(await store.configurationWrites == before + 1)
            #expect(
                try await lastBuild(of: "dev")?.isIdentical(to: FakeInstalledApp.a) == true,
                "\(String(describing: earlier))")
        }
    }

    @Test func aTemporaryMachineRecordsNothing() async throws {
        let library = onA()
        let machine = try await machine(lastRanOn: FakeInstalledApp.b, isEphemeral: true, in: library)
        let snapshot = try await snapshot(of: machine, in: library)

        try await library.recordBuild(of: machine.id)
        #expect(try await lastBuild(of: "dev")?.isIdentical(to: FakeInstalledApp.b) == true)
        _ = try await library.revert(machine, to: snapshot)
        #expect(try await lastBuild(of: "dev")?.isIdentical(to: FakeInstalledApp.b) == true)
        let clone = try await library.clone(
            machine, files: library.snapshotFiles(snapshot, of: machine), snapshot: snapshot, as: "scratch",
            isEphemeral: true, owner: nil)
        #expect(clone.lastBuild == nil)
        let run = try await library.clone(
            machine, files: nil, snapshot: nil, as: "run", isEphemeral: true, owner: nil)
        #expect(run.lastBuild == nil)
    }
}
