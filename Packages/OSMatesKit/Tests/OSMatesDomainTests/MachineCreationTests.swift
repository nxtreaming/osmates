import Foundation
import OSMatesDomain
import Testing

struct MachineCreationTests {
    // The record keeps neither the password nor the person's user-data, and clients see URLs without their query
    // (ADR-0090).
    @Test func keepsNoUserDataAndShowsURLsWithoutTheirQuery() throws {
        var request = MachineRequest(template: .linuxImage, name: "web")
        request.imageURL = URL(string: "https://images.example/os.qcow2?X-Amz-Signature=secret#part")
        request.checksum = .list(try #require(URL(string: "https://images.example/os.qcow2.sha256?token=t")))
        request.userData = try GuestUserData(Data("#cloud-config\n".utf8))
        request.password = "secret"
        let creation = MachineCreation(request: request)
        #expect(creation.request.userData == nil && creation.request.password == nil)
        var decoded = try MachineCreation.decode(try creation.encoded())
        #expect(decoded.request.userData == nil)
        #expect(decoded.request.imageURL?.query() == "X-Amz-Signature=secret")
        decoded = decoded.forClients
        #expect(decoded.request.imageURL?.absoluteString == "https://images.example/os.qcow2")
        #expect(decoded.request.checksum == .list(try #require(URL(string: "https://images.example/os.qcow2.sha256"))))
        var leaked = creation
        leaked.request.userData = request.userData
        #expect(!String(decoding: try leaked.encoded(), as: UTF8.self).contains("cloud-config"))
    }

    @Test func recordRoundTripsWithoutThePassword() throws {
        var request = MachineRequest(template: .windows, name: "win")
        request.password = "secret"
        request.installationFileName = "Win11_Arm64.iso"
        let creation = MachineCreation(
            request: request, phase: .copy, installationFile: InstallationFileRecord(name: "Win11_Arm64.iso", size: 7))

        let data = try creation.encoded()

        #expect(!String(decoding: data, as: UTF8.self).contains("secret"))
        #expect(try MachineCreation.decode(data) == creation)
        #expect(creation.request.password == nil)
    }

    // ADR-0232: the start once ready is the record's, so a restarted osmatesd still makes it.
    @Test func recordKeepsTheStartOnceReady() throws {
        var request = MachineRequest(template: .linuxImage, name: "desk")
        request.start = CreationStart(opensWindow: false)
        let creation = MachineCreation(request: request)

        let decoded = try MachineCreation.decode(try creation.encoded())

        #expect(decoded.request.start == CreationStart(opensWindow: false))
        #expect(decoded.forClients.request.start == CreationStart(opensWindow: false))
        let without = MachineCreation(request: MachineRequest(template: .linuxImage, name: "web"))
        #expect(try MachineCreation.decode(try without.encoded()).request.start == nil)
    }

    @Test func stepsEncodeTheirBytesAndFractions() throws {
        let steps: [CreationStep] = [
            .preparing, .downloading(received: 50, total: 200), .downloading(received: 10, total: nil), .verifying,
            .unpacking, .copyingInstallationFile(copied: 3, total: 4), .installingMacOS(fraction: 0.4),
            .installingWindows, .finishing,
        ]
        let decoded = try JSONDecoder().decode([CreationStep].self, from: JSONEncoder().encode(steps))
        #expect(decoded == steps)
        #expect(steps.map(\.fraction) == [nil, 0.25, nil, nil, nil, 0.75, 0.4, nil, nil])
        #expect(JobProgress(.downloading(received: 50, total: 200)).fraction == 0.25)
        #expect(JobProgress(.installingWindows).step == .installingWindows)
    }

    @Test func aRecordWithoutACompleteCopyNeedsTheFile() {
        var creation = MachineCreation(
            request: MachineRequest(template: .windows, name: "win"), phase: .copy,
            installationFile: InstallationFileRecord(name: "Win11_Arm64.iso", size: 7))
        #expect(creation.needsInstallationFile)
        creation.mediaStaged = true
        #expect(!creation.needsInstallationFile)
        #expect(!MachineCreation(request: MachineRequest(template: .macOS, name: "mac")).needsInstallationFile)
    }

    @Test func interruptionsSayWhy() {
        #expect(CreationInterruption.installationFileNeeded("Win11.iso").description.contains("Win11.iso"))
        #expect(CreationInterruption.setUpStopped.description.contains("Resume starts it again"))
    }

    // A macOS creation's set-up boot shows its own steps, which only its worker reports (ADR-0080).
    @Test func describesTheSetUpSteps() throws {
        #expect(CreationStep.startingMacOS.description == "Starting macOS for the first time")
        #expect(CreationStep.installingGuestAgent.description == "Installing the guest agent")
        #expect(
            [CreationStep.startingMacOS, .installingGuestAgent, .finishing, .installingMacOS(fraction: 1), .stopping]
                .map(\.isMacOSSetUp) == [true, true, true, false, false])
        #expect([CreationPhase.download, .copy, .install, .setUp].map(\.hasWorker) == [false, false, true, true])
        let steps: [CreationStep] = [.startingMacOS, .installingGuestAgent]
        #expect(try JSONDecoder().decode([CreationStep].self, from: JSONEncoder().encode(steps)) == steps)
    }

    // Nil before the set-up's first progress line, then what it said (ADR-0136).
    @Test func installingDesktop() throws {
        #expect(CreationStep.installingDesktop(fraction: nil).fraction == nil)
        #expect(CreationStep.installingDesktop(fraction: nil).description == "Installing the desktop")
        #expect(CreationStep.installingDesktop(fraction: 0.42).fraction == 0.42)
        #expect(CreationStep.installingDesktop(fraction: 0.42).description == "Installing the desktop, 42%")
        #expect(CreationStep.installingDesktop(fraction: 0.29).description == "Installing the desktop, 29%")
        #expect(CreationStep.installingDesktop(fraction: .nan).description == "Installing the desktop")
        #expect(CreationStep.installingDesktop(fraction: 0.5).encodedCase == .installingDesktop)
        let steps: [CreationStep] = [.installingDesktop(fraction: nil), .installingDesktop(fraction: 0.6)]
        #expect(try JSONDecoder().decode([CreationStep].self, from: JSONEncoder().encode(steps)) == steps)
    }

    // An installer's own run says nothing to measure it by (ADR-0156).
    @Test func installingLinux() throws {
        let step = CreationStep.installingLinux(installer: .omarchy)
        #expect(step.fraction == nil && step.description == "Installing Omarchy")
        #expect(step.encodedCase == .installingLinux)
        let json = String(decoding: try JSONEncoder().encode(step), as: UTF8.self)
        #expect(json == #"{"installingLinux":{"installer":"omarchy"}}"#)
        #expect(try JSONDecoder().decode(CreationStep.self, from: Data(json.utf8)) == step)
    }

    // A worker can send any number; one that is not a fraction counts as none.
    @Test func aStepWithoutAFiniteFractionHasNone() {
        #expect(CreationStep.installingMacOS(fraction: .nan).fraction == nil)
        #expect(CreationStep.installingMacOS(fraction: .infinity).description == "Installing macOS, 0%")
        #expect(CreationStep.installingMacOS(fraction: 1.5).fraction == 1)
    }
}

struct StorageEstimateTests {
    @Test func neededAddsTheDownloadTheCopyAndTheSystem() {
        let estimate = StorageEstimate(
            volumeName: "Macintosh HD", available: 100, download: 10, mediaCopy: 20, system: 30, diskSize: 1000)
        #expect(estimate.needed == 60 && estimate.isEnough)
    }

    @Test func shortWhenAvailableIsBelowNeeded() {
        let estimate = StorageEstimate(
            volumeName: "Macintosh HD", available: 59, download: 10, mediaCopy: 20, system: 30, diskSize: 1)
        #expect(!estimate.isEnough)
    }
}
