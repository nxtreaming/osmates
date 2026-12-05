import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// The ISO is read when it is chosen or dropped: its editions and language, the Mac's region, keyboards and zone, and
// a refusal under its row instead of an alert (ADR-0115).
extension MachineCreatorModelTests {
    func windowsModel() async throws -> MachineCreatorModel {
        let model = try await makeModel()
        try choose("windows", in: model)
        model.password = "secret"
        model.passwordConfirmation = "secret"
        return model
    }

    @Test func fillsTheChoicesFromTheISOAndTheMac() async throws {
        let model = try await windowsModel()
        await model.chooseFile(try FakeHandedFiles.make(Data("ISO".utf8), named: "Win11_Arm64.iso"))

        #expect(model.windowsMedia == WindowsMediaSamples.microsoft26300)
        #expect(model.edition == "Professional" && model.language == "en-US")
        #expect(model.region == "vi-VN" && model.regionSource == .macRegion)
        #expect(model.timeZone == "SE Asia Standard Time" && model.keyboard == .mac)
        #expect(model.macKeyboards.map(\.identifier) == ["00000409"])
        #expect(model.editions.first?.name == "Windows 11 Pro")
        #expect(model.editions.map(\.name).contains("Windows 11 Education"))
        #expect(model.takesProductKey && !model.needsProductKey)
        let request = try #require(model.request)
        #expect(request.windows == WindowsChoices(edition: "Professional"))
        #expect(
            request.locale
                == LocaleChoices(
                    languages: ["en-US"], region: "vi-VN", keyboards: ["0409:00000409"],
                    timeZone: "SE Asia Standard Time"))
        #expect(request.productKey == nil)
        try await eventually(timeout: .seconds(3)) { model.canCreate }
    }

    @Test func homeNeedsAKeyAndAnUpgradeTakesNone() async throws {
        let model = try await windowsModel()
        await model.chooseFile(try FakeHandedFiles.make(Data("ISO".utf8), named: "Win11_Arm64.iso"))
        model.edition = "Core"
        #expect(model.needsProductKey)
        #expect(model.problems(for: .productKey) == [MachineRequestProblem(.productKey, .productKeyRequired)])
        model.productKey = "abcde-fghij-klmno-pqrst-uvwxy"
        #expect(model.problems(for: .productKey).isEmpty)
        #expect(model.request?.productKey == "abcde-fghij-klmno-pqrst-uvwxy")
        model.edition = "Education"
        #expect(!model.takesProductKey && model.productKey.isEmpty && model.request?.productKey == nil)
        model.keyboard = .single("0000040C")
        #expect(model.request?.locale?.keyboards == ["0000040C"])
    }

    // A Mac zone CLDR does not map gives UTC, and the creator says why.
    @Test func saysWhenTheZoneFallsBackToUTC() async throws {
        let mac = FakeHostLocale(HostLocale(timeZone: "Mars/Base", language: "en", region: "US", keyboards: []))
        let mars = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(),
            library: .fake(
                store: FakeMachineStore(), images: FakeImageProvider(), restoreImages: FakeRestoreImageCatalog(),
                hostLocale: mac),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(
                workerExit: .milliseconds(200), powerOffTimeout: .milliseconds(100),
                forceQuitTimeout: .milliseconds(100)))
        let model = MachineCreatorModel(
            service: ForwardingService(mars),
            jobs: JobQueue(service: mars, output: FakeJobOutputStore(), host: FakeHostFileSystem()),
            templates: try await mars.templates(), host: .fake, taken: MachineNameIndex(taken: []), defaultUser: "me",
            availableKeys: [],
            timing: MachineCreatorModel.Timing(estimateDelay: .milliseconds(10)))
        try choose("windows", in: model)
        await model.chooseFile(try FakeHandedFiles.make(Data("ISO".utf8), named: "Win11_Arm64.iso"))
        #expect(model.windowsDefaults?.timeZone == "UTC" && model.timeZoneSource == .unmapped)
        model.timeZone = "Tokyo Standard Time"
        #expect(model.timeZoneSource == .chosen)
    }

    @Test func showsARefusalUnderTheFileRow() async throws {
        let model = try await windowsModel()
        await images.setWindowsReading(.unsuitable(.architecture(9, evaluation: false)))
        await model.chooseFile(try FakeHandedFiles.make(Data("ISO".utf8), named: "Win11_x64.iso"))

        #expect(model.failure == nil, "no alert")
        #expect(model.installationFile?.name == "Win11_x64.iso")
        #expect(
            model.problems(for: .installationFile) == [
                MachineRequestProblem(.installationFile, .unsuitableMedia(.architecture(9, evaluation: false)))
            ])
        #expect(!model.canCreate && model.windowsMedia == nil)
    }

    @Test func aDroppedFileIsReadAsAChosenOne() async throws {
        let model = try await windowsModel()
        let file = try FakeHandedFiles.make(Data("ISO".utf8), named: "Win11_Arm64.iso")
        await model.chooseFile(OpenedFile(name: file.name, content: .installationFile(file, .iso)))
        #expect(await images.windowsMediaReads == ["Win11_Arm64.iso"])
        #expect(model.installationFile?.name == "Win11_Arm64.iso" && model.windowsMedia != nil)
        #expect(OSMatesLink.windowsArm64Download.url.host() == "www.microsoft.com")
    }
}
