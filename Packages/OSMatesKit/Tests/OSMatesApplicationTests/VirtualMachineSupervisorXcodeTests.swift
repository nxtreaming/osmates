import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// ADR-0179: macos-xcode installs macOS, sets it up as any macOS creation does, then boots once more to copy the Mac's
// Xcode in and set it up, and joins the library as a template.
extension VirtualMachineSupervisorTests {
    static var xcodeRequest: MachineRequest {
        var request = MachineRequest(template: .macOSXcode, name: "xcode")
        request.password = "secret"
        request.xcode = XcodeRequest(agreesToLicense: true)
        return request
    }

    static let xcodeInGuest = "/Volumes/osmates/Xcode"

    // A worker of the Xcode boot whose agent answers each step with `respond`, with the share mounted and the account
    // at its desktop.
    static func xcodeControl(
        signedIn user: String? = "me",
        respond: @escaping FakeGuestAgent.Responder = { _ in GuestCommandResult(exitCode: 0) }
    ) -> FakeMachineControl {
        let control = FakeMachineControl(
            guest: FakeGuestAgent(identity: FakeGuestAgent.identity(system: .macOS), respond: respond))
        control.reportedShares = [
            ShareStatus(share: XcodeSetUp.share(of: FakeHostXcode.installed), guestPath: xcodeInGuest)
        ]
        if let user {
            control.guest.signIn(user)
        } else {
            control.guest.session = GuestSessionState(isGraphical: true, showsLoginScreen: true)
        }
        return control
    }

    // Install, set-up, and the Xcode boot's worker running, launched third as worker 11.
    func xcodeBoot(
        in supervisor: VirtualMachineSupervisor, control xcode: FakeMachineControl
    ) async throws -> (creation: Task<MachineConfiguration, any Error>, id: VirtualMachineID, MachineAssignment) {
        let creation = Task { try await supervisor.createMachine(Self.xcodeRequest) }
        let id = try await launchedWorker()
        _ = try await supervisor.checkIn(id, worker: 9, control: control)
        try await finishInstalling(id, in: supervisor)
        try await eventually(every: .milliseconds(5)) { launcher.launched.count == 2 }
        _ = try await supervisor.checkIn(id, worker: 10, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        try await supervisor.reportStep(.installingGuestAgent, for: id)
        try await supervisor.reportStep(.finishing, for: id)
        launcher.nextWorker = 11
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(10)
        try await eventually(every: .milliseconds(5)) { launcher.launched.count == 3 }
        let assignment = try await supervisor.checkIn(id, worker: 11, control: xcode)
        try await supervisor.report(.running, detail: nil, for: id)
        return (creation, id, assignment)
    }

    // What the worker does once osmatesd's stop reached it.
    func stopXcodeBoot(_ id: VirtualMachineID, control: FakeMachineControl, in supervisor: VirtualMachineSupervisor)
        async throws
    {
        try await eventually(every: .milliseconds(5)) { control.stopCount == 1 }
        try await supervisor.report(.stopping, detail: nil, for: id)
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(11)
    }

    @Test func theXcodeBootSharesXcodeReadOnlyWithoutAWindowOrProvisioning() async throws {
        let supervisor = makeSupervisor()
        let xcode = Self.xcodeControl()
        let (creation, id, assignment) = try await xcodeBoot(in: supervisor, control: xcode)

        #expect(assignment.spec.shares == [XcodeSetUp.share(of: FakeHostXcode.installed)])
        #expect(assignment.spec.provisioning == nil, "macOS read its account at the set-up's boot")
        #expect(assignment.installation == MachineAssignment.Installation(), "no macOS set-up runs in this boot")
        #expect(!assignment.opensWindow)
        #expect(assignment.lock == library.workerLock(of: id))
        guard case .macOS(let boot) = assignment.spec.boot else { throw TestFailure() }
        #expect(boot.restoreImage == nil)
        #expect(await store.records[id]?.phase == .xcode)
        try await stopXcodeBoot(id, control: xcode, in: supervisor)
        _ = try await creation.value
    }

    @Test func runsEachStepInOrderThenJoinsTheLibraryAsATemplate() async throws {
        let supervisor = makeSupervisor()
        let xcode = Self.xcodeControl()
        let (creation, id, _) = try await xcodeBoot(in: supervisor, control: xcode)

        try await stopXcodeBoot(id, control: xcode, in: supervisor)
        let template = try await creation.value

        let steps = try XcodeSetUp.steps(user: "me", source: Self.xcodeInGuest)
        #expect(xcode.guest.commands.map(\.arguments) == steps.map(\.command.arguments))
        #expect(xcode.guest.commands.map(\.timeout) == steps.map(\.command.timeout))
        #expect(template.isTemplate && template.templateSince != nil)
        #expect(template.source?.image == MachineTemplate.macOSXcodeID)
        #expect(template.source?.xcode == FakeHostXcode.installed)
        #expect(
            !(template.spec(in: store.bundle(for: id)).shares ?? []).contains { $0.name == XcodeSetUp.shareName },
            "the share was the Xcode boot's alone")
        #expect(await store.configurations[id] == template)
        #expect(await store.staged.isEmpty)
        let events = try await supervisor.events(after: nil, of: id.description, waiting: .zero).map(\.kind)
        #expect(events.last == .created)
        #expect(try await supervisor.library().templates.map(\.name) == ["xcode"])
    }

    @Test func aFailedStepFailsTheCreationWithItsNameAndTheGuestsWords() async throws {
        let supervisor = makeSupervisor(workerExit: .milliseconds(100))
        let xcode = Self.xcodeControl { command in
            command.arguments.last == "-runFirstLaunch"
                ? GuestCommandResult(exitCode: 70, standardError: Data("Install failed: no space".utf8))
                : GuestCommandResult(exitCode: 0)
        }
        let (creation, id, _) = try await xcodeBoot(in: supervisor, control: xcode)

        await #expect {
            _ = try await creation.value
        } throws: { error in
            let text = String(describing: error)
            return text.contains("Xcode's first launch failed") && text.contains("exited with 70")
                && text.contains("Install failed: no space")
        }
        #expect(!xcode.guest.commands.contains { $0.arguments.last == "-checkFirstLaunchStatus" }, "it stops there")
        #expect(xcode.stopCount == 0, "the creation's end turns the machine off")
        #expect(await store.records[id]?.phase == .xcode, "Resume runs the Xcode boot again")
        #expect(await store.configurations[id] == nil)
    }

    @Test func resumeRunsOnlyTheXcodeBootAgain() async throws {
        let supervisor = makeSupervisor(workerExit: .milliseconds(100))
        let failing = Self.xcodeControl { command in
            GuestCommandResult(exitCode: command.arguments.contains("-downloadPlatform") ? 1 : 0)
        }
        let (creation, id, _) = try await xcodeBoot(in: supervisor, control: failing)
        _ = try? await creation.value
        launcher.exit(11)
        launcher.nextWorker = 12

        let resumed = Task { try await supervisor.resumeCreation(named: "xcode") }
        try await eventually(every: .milliseconds(5)) { launcher.launched.count == 4 }
        let xcode = Self.xcodeControl()
        let assignment = try await supervisor.checkIn(id, worker: 12, control: xcode)
        try await supervisor.report(.running, detail: nil, for: id)
        try await eventually(every: .milliseconds(5)) { xcode.stopCount == 1 }
        try await supervisor.report(.stopping, detail: nil, for: id)
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(12)

        let template = try await resumed.value
        #expect(assignment.spec.shares == [XcodeSetUp.share(of: FakeHostXcode.installed)])
        #expect(launcher.launched.count == 4, "no installation and no set-up boot")
        #expect(
            xcode.guest.commands.first.map { Array($0.arguments.suffix(2)) } == [
                Self.xcodeInGuest, XcodeSetUp.guestApp,
            ])
        #expect(template.isTemplate)
    }

    @Test func aStopOfTheXcodeBootByAnyoneElseFailsIt() async throws {
        let supervisor = makeSupervisor()
        let xcode = Self.xcodeControl(signedIn: nil)
        let (creation, id, _) = try await xcodeBoot(in: supervisor, control: xcode)

        try await supervisor.report(.stopping, detail: nil, for: id)
        try await supervisor.report(.stopped, detail: nil, for: id)
        launcher.exit(11)

        await #expect(throws: ServiceError.installationFailed("macOS was stopped before Xcode was set up.")) {
            try await creation.value
        }
        #expect(xcode.guest.commands.isEmpty)
    }

    @Test func waitsForTheAccountToSignInByItself() async throws {
        let supervisor = makeSupervisor(workerExit: .milliseconds(100), xcodeBootWait: .milliseconds(300))
        let xcode = Self.xcodeControl(signedIn: nil)
        let (creation, _, _) = try await xcodeBoot(in: supervisor, control: xcode)

        await #expect {
            _ = try await creation.value
        } throws: { error in
            String(describing: error).contains("macOS did not sign me in by itself")
        }
        #expect(xcode.guest.commands.isEmpty, "no step runs before the account is at its desktop")
    }

    @Test func refusesAMissingXcodeBeforeAnythingIsRecorded() async throws {
        let none = FakeHostXcode([])
        let supervisor = makeSupervisor(
            library: .fake(store: store, images: images, secrets: secrets, bundleLock: bundleLock, hostXcode: none))

        await #expect(
            throws: ServiceError.machineRequestRefused(
                MachineRequestProblem(.xcode, .xcodeMissing("/Applications/Xcode.app")))
        ) {
            try await supervisor.createMachine(Self.xcodeRequest)
        }
        var unsigned = Self.xcodeRequest
        unsigned.xcode = XcodeRequest(app: URL(filePath: "/Users/me/Xcode.app"), agreesToLicense: true)
        none.refuse("/Users/me/Xcode.app", with: .xcodeNotApple("/Users/me/Xcode.app"))
        await #expect(
            throws: ServiceError.machineRequestRefused(
                MachineRequestProblem(.xcode, .xcodeNotApple("/Users/me/Xcode.app")))
        ) {
            try await supervisor.createMachine(unsigned)
        }
        #expect(await store.records.isEmpty)
        #expect(launcher.launched.isEmpty)
        #expect(secrets.keys.isEmpty)
    }

    @Test func refusesARequestThatDoesNotAgreeToXcodesLicense() async throws {
        let supervisor = makeSupervisor()
        var request = Self.xcodeRequest
        request.xcode = XcodeRequest()

        await #expect(
            throws: ServiceError.machineRequestRefused(MachineRequestProblem(.xcode, .xcodeLicenseNotAgreed))
        ) {
            try await supervisor.createMachine(request)
        }
        #expect(await store.records.isEmpty)
    }

    // Using a template is in every edition; making one is Pro's (ADR-0164).
    @Test func makingTemplatesNeedsTheEditionAndCloningOneDoesNot() async throws {
        let free = Entitlement.free(.account)
        let supervisor = makeSupervisor(editions: .over(FakeEditionSource(free)))
        let machine = try await createMachine("dev", in: supervisor)

        await #expect(throws: ServiceError.editionRequired(.templates, free)) {
            try await supervisor.createMachine(Self.xcodeRequest)
        }
        await #expect(throws: ServiceError.editionRequired(.templates, free)) {
            try await supervisor.makeTemplate(of: "dev")
        }
        #expect(await store.records.isEmpty)
        #expect(await store.configurations[machine.id]?.templateSince == nil)

        let template = try await library.makeTemplate(try await createMachine("base", in: supervisor))
        let clone = try await supervisor.cloneMachine(CloneRequest(source: "base", name: "work"))
        #expect(clone.origin?.machine == template.id)
    }
}
