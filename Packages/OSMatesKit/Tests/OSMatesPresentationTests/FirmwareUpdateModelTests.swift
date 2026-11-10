import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import Testing

// The Hardware pane's firmware update over the real supervisor and job queue with fakes (ADR-0172).
extension MachineSettingsModelTests {
    @Test func offersTheUpdateForAStoppedWindowsMachineOnly() async throws {
        let linux = try await machine("linux")
        #expect(!(try await model(linux).firmware.isOffered))

        let windows = try await windows("win", display: DisplaySpec(width: 1280, height: 800))
        let firmware = try await model(windows).firmware
        #expect(firmware.isOffered && firmware.availability == .canUpdate)
        #expect(firmware.current == nil)

        try await run(windows)
        #expect(try await model(windows).firmware.availability == .stopFirst)
    }

    @Test func asksToResumeAndShutDownASuspendedWindowsMachine() async throws {
        let windows = try await windows("win", display: DisplaySpec(width: 1280, height: 800))
        await store.suspend(
            windows.id,
            Suspension(
                savedAt: Date(timeIntervalSince1970: 1_790_000_100), hostBuild: "26A434", bytes: 1 << 30, flushed: true,
                networkPath: .direct))
        #expect(try await model(windows).firmware.availability == .suspended)
    }

    // The update without the agent boots nothing, so it runs here to its end over the fakes.
    @Test func updatesWithoutTheAgentAndFollowsTheJob() async throws {
        let windows = try await windows("win", display: DisplaySpec(width: 1280, height: 800))
        await store.setFirmware(
            FirmwareFile(size: FirmwareUpdate.codeSize, sha256: String(repeating: "a", count: 64)), of: windows.id)
        let model = try await model(windows)
        let firmware = model.firmware

        await firmware.start(withoutAgent: true)

        #expect(firmware.problem == nil)
        #expect(firmware.result?.updated == true && firmware.result?.bitLocker == .notAsked)
        #expect(!firmware.isUpdating && firmware.progress == nil)
        #expect(await model.load())
        #expect(model.firmware.current?.version == "1")
    }

    @Test func showsTheJobsFailure() async throws {
        let windows = try await windows("win", display: DisplaySpec(width: 1280, height: 800))
        await store.setFirmware(
            FirmwareFile(size: FirmwareUpdate.codeSize, sha256: String(repeating: "a", count: 64)), of: windows.id)
        await store.setReplaceFirmwareFailure(ServiceError.storageFailed("the clone of firmware.fd failed"))
        let firmware = try await model(windows).firmware

        await firmware.start(withoutAgent: true)

        #expect(firmware.explanation?.problem.description.contains("the clone of firmware.fd failed") == true)
        #expect(firmware.result == nil && !firmware.isUpdating)
    }
}
