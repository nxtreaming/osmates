import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesMCP

// ADR-0104: an error result says the explanation and how to run each action, and carries both as `error`.
@Suite(.timeLimit(.minutes(1))) struct MCPRecoveryTests {
    @Test func everyActionIsCallsOrAskingThePerson() {
        for action in RecoveryActionSamples.all + RecoveryActionSamples.variants {
            let (calls, needs) = MCPRecovery.calls(for: action)
            let sentence = MCPRecovery.sentence(for: action)
            switch action {
            case .listImages:
                #expect(calls.isEmpty && sentence == nil)
            // The agent's own call again, whose other arguments the refusal does not keep (ADR-0053).
            case .goAheadWhileRunning(_, .clone):
                let again = "To \(action.purpose), call vm_clone again with the same arguments and force true."
                #expect(calls.isEmpty && sentence == again)
            case .setPassword, .renewHostKey, .openPage, .openLoginItems, .changeDiscAnyway, .insertDisc,
                .accountSettings, .updateFirmwareWithoutAgent, .compactDisk, .goAheadWhileRunning(_, .deleteSnapshot):
                #expect(calls.isEmpty && sentence?.hasPrefix("Ask the person to ") == true, "\(action)")
            default:
                #expect(!calls.isEmpty && sentence?.hasPrefix("To \(action.purpose), call ") == true, "\(action)")
            }
            for call in calls {
                #expect(!"\(call.arguments)".contains("<"), "no placeholder values")
            }
            #expect(needs.allSatisfy { !$0.isEmpty })
        }
    }

    // A disc is the person's, so the agent asks for one (ADR-0152, ADR-0204).
    @Test func anISOToStartFromIsThePersonsToInsert() {
        let action = RecoveryAction.insertDisc(machine: "ubuntu")
        #expect(MCPRecovery.calls(for: action).calls.isEmpty)
        #expect(
            MCPRecovery.sentence(for: action)
                == "Ask the person to insert an ISO into ubuntu's disc drive, in its window or the library.")
    }

    @Test func aStartFromTheDiskIsTwoCallsThatSayWhatTheyDiscard() {
        let action = RecoveryAction.startFromDisk(machine: "debian")
        let (calls, _) = MCPRecovery.calls(for: action)
        #expect(calls.map(\.tool) == ["vm_stop", "vm_start"])
        #expect(calls[0].arguments == ["vm": "debian", "discard_memory": true])
        #expect(
            MCPRecovery.sentence(for: action)
                == "To start debian from its disk, discarding its saved memory, call vm_stop with "
                + #"{"discard_memory":true,"vm":"debian"}, then vm_start with {"name":"debian"}, which discards "#
                + "debian's saved memory.")
        let recovery = MCPRecovery.calls(for: .startFromDisk(machine: "mac", inRecovery: true)).calls
        #expect(
            recovery.map(\.arguments) == [["vm": "mac", "discard_memory": true], ["name": "mac", "recovery": true]])
        #expect(MCPRecovery.calls(for: .pushWorkspace(machine: "debian")).needs == ["host_path"])
        #expect(
            MCPRecovery.calls(for: .signIn(machine: "mac", locked: true)).calls.map(\.arguments) == [
                ["vm": "mac", "locked": true]
            ])
        #expect(
            MCPRecovery.calls(for: .signIn(machine: "win", locked: false)).calls.map(\.arguments) == [["vm": "win"]])
        #expect(MCPRecovery.calls(for: .resumeCreation(name: "win", file: .iso)).needs == ["installation_media"])
        #expect(MCPRecovery.calls(for: .resumeCreation(name: "win", file: nil)).needs.isEmpty)
    }

    // A frame the display left: the screenshot to take, and what the call did not do after the failure (ADR-0108).
    @Test func anOutdatedFrameCallsForAScreenshotAndKeepsTheTrail() throws {
        let frame = FrameID(epoch: DisplayEpoch(rawValue: 0x5e0c_9b21), number: 1287)
        let error = ServiceError.frameOutdated(
            machine: "dev", frame: frame, width: 1920, height: 1200, isResizing: false)
        #expect(
            MCPRecovery.calls(for: .captureScreen(machine: "dev")).calls == [
                .init(tool: "screen_capture", arguments: ["vm": "dev"])
            ])

        let result = MCPRecovery.result(
            error.explanation, lead: "Action 1 of 2 failed:", trail: "Actions 2 to 2: Not executed.")

        guard case .text(let text)? = result.content.first else { throw Unexpected() }
        #expect(
            text
                == "Action 1 of 2 failed: dev's display is not as it was at frame 5e0c9b21-1287: it has shown another "
                + "size since, or the machine started again. It shows 1920 x 1200 now. Take a new screenshot and read "
                + "the coordinates from it. To see what dev's display shows now, call screen_capture with "
                + #"{"vm":"dev"}. Actions 2 to 2: Not executed."#)
        let structured = try #require(result.structuredContent?["error"])
        #expect(structured["code"] == "frameOutdated" && structured["kind"] == "wrongInput")
        #expect(structured["actions"]?.arrayValue?.first?["destructive"] == false)
    }

    @Test func theResultCarriesTheWordsAndTheErrorsActions() throws {
        let error = ServiceError.machineSuspended("debian")
        let result = MCPRecovery.result(error.explanation)

        #expect(result.isError)
        guard case .text(let text)? = result.content.first else { throw Unexpected() }
        #expect(text.hasPrefix(error.explanation.description))
        #expect(text.contains("To start debian, call vm_start with {\"name\":\"debian\"}."))
        let structured = try #require(result.structuredContent?["error"])
        #expect(structured["code"] == "machineSuspended" && structured["kind"] == "failed")
        #expect(structured["message"] == .string(error.explanation.description))
        let actions = try #require(structured["actions"]?.arrayValue)
        #expect(actions.map { $0["destructive"] } == [false, true])
        #expect(actions[1]["calls"]?.arrayValue?.count == 2)
    }

    // ADR-0132: nothing an agent can call fixes it.
    @Test func aModelThisMacDoesNotRunIsAnErrorWithNoActions() throws {
        let error = ServiceError.hardwareModelUnsupported(
            machine: "mac3", installedOn: nil, runningOn: "27.0.1 (26A434)")
        let result = MCPRecovery.result(error.explanation)

        #expect(result.isError)
        guard case .text(let text)? = result.content.first else { throw Unexpected() }
        #expect(text == error.explanation.description && !text.contains("call "))
        let structured = try #require(result.structuredContent?["error"])
        #expect(structured["code"] == "hardwareModelUnsupported" && structured["kind"] == "failed")
        #expect(structured["actions"]?.arrayValue?.isEmpty ?? true)
    }

    // ADR-0102: a client that shows its model one form or the other reads the guest's words marked in it, and bounded.
    @Test func aFailureThatQuotesTheGuestIsMarkedInBothForms() throws {
        let error = ServiceError.guestScreenLocked(machine: "win", user: HostileGuest.hostile)
        let result = MCPRecovery.result(error.explanation)

        let message = try #require(StdioTransport.encoded(result.json))
        let problems = GuestMarkupScan.problems(inResult: try JSONSerialization.jsonObject(with: message))
        #expect(problems.isEmpty, "\(problems)")
        guard case .text(let text)? = result.content.first else { throw Unexpected() }
        let words = try #require(result.structuredContent?["error"]?["message"]?.stringValue)
        for form in [text, words] {
            #expect(form.contains("win's screen is locked with <guest-data>"), "\(form)")
            #expect(form.count <= GuestMarkup.errorLimit)
        }
        #expect(text.contains(#"call vm_sign_in with {"locked":true,"vm":"win"}"#))
    }

    @Test func aFailedStartJobKeepsItsJobAndStateAndOffersTheNetworkActionOnce() async throws {
        let harness = Harness()
        let problem = HostNetworkProblem(step: .startMachine, cause: .noAnswer(afterMilliseconds: 15_000))
        let failed = JobStatus(
            id: JobID(), kind: .startMachine, summary: "Start dev", machine: "dev", state: .failed,
            failure: ServiceFailure(explanation: ServiceError.networkUnavailable(machine: "dev", problem).explanation))
        let toolbox = VirtualMachineToolbox(
            service: harness.supervisor, jobs: harness.jobs, recognizer: FakeTextRecognizer(), profile: .full,
            openFile: { _ in throw Unexpected() }, openSource: { _ in throw Unexpected() })

        let result = try await toolbox.render(failed)

        guard case .text(let text)? = result.content.first else { throw Unexpected() }
        #expect(text.components(separatedBy: "vm_start").count == 2, "\(text)")
        #expect(result.structuredContent?["job"] == .string(failed.id.description))
        #expect(result.structuredContent?["state"] == "failed")
        #expect(result.structuredContent?["error"]?["code"] == "networkUnavailable")
    }

    @Test func vmStartWaitsInLineUnlessAskedNotTo() async throws {
        let harness = Harness()
        let toolbox = VirtualMachineToolbox(
            service: harness.supervisor, jobs: harness.jobs, recognizer: FakeTextRecognizer(), profile: .full,
            openFile: { _ in throw Unexpected() }, openSource: { _ in throw Unexpected() })

        guard case .startMachine(_, _, let waits) = try toolbox.startRequest(["name": "mac3"]),
            case .startMachine(_, _, let refused) = try toolbox.startRequest(["name": "mac3", "queue": false])
        else { throw Unexpected() }

        #expect(waits.queue && !refused.queue)
        #expect(try toolbox.runRequest(["source": "mac", "argv": ["true"]]).queue)
        #expect(!(try toolbox.runRequest(["source": "mac", "argv": ["true"], "queue": false]).queue))
    }

    @Test func vmStartAndVmRunDeclareQueue() throws {
        for name in ["vm_start", "vm_run"] {
            let tool = try #require(VirtualMachineToolbox.allTools.first { $0.name == name })
            #expect(tool.inputSchema["properties"]?["queue"]?["type"] == "boolean", "\(name)")
        }
        #expect(VirtualMachineToolbox.allTools.count == 45)
    }
}
private struct Unexpected: Error {}

// ADR-0104: vm_info says how to recover a failed machine as an error result does, and what a waiting one waits for.
@Suite struct MachineInfoRecoveryTests {
    @Test func aFailedMachineNamesTheCallsThatRecoverIt() throws {
        let problem = HostNetworkProblem(step: .startMachine, cause: .noAnswer(afterMilliseconds: 15000))
        let failure = ServiceError.networkUnavailable(machine: "dev", problem).explanation
        let status = VirtualMachineStatus(id: VirtualMachineID(), name: "dev", state: .failed, failure: failure)

        let result = try VirtualMachineToolbox.infoResult(MachineInfo(status: status))

        let text = try #require(result.content.first.flatMap { if case .text(let text) = $0 { text } else { nil } })
        #expect(text.contains("Its last start failed: "))
        #expect(
            text.contains(
                #"To start dev once without its network, call vm_start with {"name":"dev","network":false}."#))
        #expect(result.structuredContent?["failure"] == nil)
        let error = try #require(result.structuredContent?["status"]?["failure"])
        #expect(error["code"] == "networkUnavailable" && error["kind"] == "failed")
        let action = try #require(error["actions"]?.arrayValue?.first)
        #expect(action["calls"]?.arrayValue?.first?["tool"] == "vm_start")
        #expect(action["destructive"] == false)
        #expect(!result.isError)
    }

    @Test func aWaitingMachineSaysWhatItWaitsForAndCarriesNoFailure() throws {
        let status = VirtualMachineStatus(
            id: VirtualMachineID(), name: "mac3", state: .starting,
            startWait: StartWait(running: ["mac1", "mac2"], place: 2))

        let result = try VirtualMachineToolbox.infoResult(MachineInfo(status: status))

        let text = try #require(result.content.first.flatMap { if case .text(let text) = $0 { text } else { nil } })
        #expect(
            text.contains(
                "Waiting for mac1 or mac2 to stop: Apple Virtualization runs at most two macOS machines at once, "
                    + "second in line."))
        #expect(result.structuredContent?["failure"] == nil)
    }
}
