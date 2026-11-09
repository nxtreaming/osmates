import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import OSMatesTesting
import SwiftUI
import Testing

@testable import OSMatesInterface

// The inspector state is new: it has no before image.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(5)))
struct SnapshotsScreenshots {
    let screenshots = Screenshots()
    // The library's detail at its default size, and at its narrowest beside the sidebar (ADR-0155 point 2).
    static let size = CGSize(width: 820, height: 640)
    static let narrow = CGSize(width: 460, height: 470)

    func expect(_ view: some View, _ surface: String, _ state: String, size: CGSize? = nil, small: CGSize? = nil)
        async throws
    {
        let shots = LibraryShots(screenshots: screenshots, surface: surface)
        try await shots.expect(view, state, size: size ?? Self.size)
        try await shots.expect(view, state, small: true, size: small ?? Self.narrow)
    }

    // At its narrowest the table has the detail's width, which the inspector takes most of when it shows.
    func expect(_ model: SnapshotsModel, _ state: String, inspectorWhenNarrow: Bool = false) async throws {
        let shots = LibraryShots(screenshots: screenshots, surface: "snapshots")
        try await shots.expect(snapshots(model, inspector: true), state, size: Self.size)
        try await shots.expect(snapshots(model, inspector: inspectorWhenNarrow), state, small: true, size: Self.narrow)
    }

    func snapshots(_ model: SnapshotsModel, inspector: Bool) -> some View {
        SnapshotsView(
            model: model, showsTakeSheet: .constant(false), isInspectorShown: .constant(inspector),
            host: SnapshotsHost())
    }

    @Test func snapshots() async throws {
        let fixture = try await SnapshotsFixture()
        let empty = try await fixture.model(of: fixture.empty)
        try await expect(empty, "empty")

        let model = try await fixture.model()
        try await expect(model, "list")

        let crash = try #require(model.snapshots.first { $0.record.isCrashConsistent })
        model.selection = crash.id
        try await expect(model, "crash-consistent", inspectorWhenNarrow: true)
        model.selection = model.snapshots.first?.id
        try await expect(model, "inspector", inspectorWhenNarrow: true)
        model.selection = nil

        let fresh = try #require(model.snapshots.last)
        try await expect(
            RenameSnapshotSheet(model: model, snapshot: fresh.record), "snapshots", "rename",
            size: CGSize(width: 440, height: 120), small: CGSize(width: 380, height: 120))

        try await fixture.pending(in: model) {
            try await expect(model, "pending")
        }
    }

    @Test func revertAlert() async throws {
        let fixture = try await SnapshotsFixture()
        let model = try await fixture.model()
        let target = try #require(model.snapshots.last?.record)
        let plan = try #require(model.revertPlan(for: target))
        try await shootAlert(SnapshotWords.revert(plan), isDefault: plan.revertIsDefault, state: "saved-first")
        try await fixture.turnOffSavingFirst()
        let unsaved = try #require(try await fixture.model().revertPlan(for: target))
        try await shootAlert(SnapshotWords.revert(unsaved), isDefault: unsaved.revertIsDefault, state: "nothing-saved")
    }

    @Test func takeSnapshot() async throws {
        let fixture = try await SnapshotsFixture()
        let stopped = try await fixture.model()
        let size = CGSize(width: 440, height: 220)
        let small = CGSize(width: 380, height: 240)
        try await expect(TakeSnapshotSheet(model: stopped), "take-snapshot", "stopped", size: size, small: small)
        try await fixture.run()
        let running = try await fixture.model()
        try await expect(TakeSnapshotSheet(model: running), "take-snapshot", "running", size: size, small: small)
    }

    // As the app's Confirmation builds it, drawn without its sheet.
    func shootAlert(_ words: ConfirmationWords, isDefault: Bool, state: String) async throws {
        for small in [false, true] {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = words.title
            alert.informativeText = words.message
            let action = alert.addButton(withTitle: words.action)
            if !isDefault {
                action.keyEquivalent = ""
            }
            alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
            alert.layout()
            let content = try #require(alert.window.contentView)
            let size = content.frame.size
            let shots = try await screenshots.shoot(
                { content }, surface: "revert-alert", state: state, size: size, small: small)
            for shot in shots {
                #expect(!shot.windowWasShown)
                #expect(shot.png.count > 1_000)
            }
        }
    }
}

// A synthetic Debian machine and snapshots keep personal data out of screenshots.
@MainActor
final class SnapshotsFixture {
    static let gib: UInt64 = 1 << 30
    let store = FakeMachineStore()
    let launcher = FakeWorkerLauncher()
    let control = FakeMachineControl(display: DisplaySpec(width: 1280, height: 800))
    let supervisor: VirtualMachineSupervisor
    let jobs: JobQueue
    var machine: MachineConfiguration
    var empty: MachineConfiguration

    init() async throws {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: .fake(store: store),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(running: [4242]), processIdentifier: 1,
            version: "1")
        jobs = JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem())
        machine = try await supervisor.createMachine(
            MachineRequest(
                name: "debian", image: "debian-13", cpuCount: 4, memorySize: 8 * Self.gib, diskSize: 64 * Self.gib))
        machine.display = DisplaySpec(width: 1280, height: 800)
        try await store.update(machine)
        empty = try await supervisor.createMachine(
            MachineRequest(
                name: "ubuntu", image: "debian-13", cpuCount: 2, memorySize: 4 * Self.gib, diskSize: 32 * Self.gib))
        try await snapshots()
    }

    func model(of machine: MachineConfiguration? = nil) async throws -> SnapshotsModel {
        let model = SnapshotsModel(
            machine: (machine ?? self.machine).id, service: supervisor, jobs: jobs, files: FakeHostFileSystem(),
            quickLookFolder: URL(filePath: "/tmp/Snapshot Screens"))
        try #require(await model.load())
        for details in model.snapshots where details.hasScreen {
            _ = await model.screen(of: details.id)
        }
        return model
    }

    func run() async throws {
        _ = try await supervisor.startMachine(named: machine.name)
        _ = try await supervisor.checkIn(machine.id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: machine.id)
    }

    func turnOffSavingFirst() async throws {
        var policy = SnapshotPolicy.standard
        policy.beforeReverting = false
        _ = try await supervisor.change(.snapshotPolicy(SnapshotPolicyEdit(policy)), of: machine.name)
    }

    // A snapshot being taken shows while its staging waits.
    func pending(in model: SnapshotsModel, _ shoot: () async throws -> Void) async throws {
        await store.holdStaging()
        let taking = Task { await model.takeSnapshot(named: "Before the upgrade", includingMemory: false) }
        var tries = 0
        while await store.heldStagingCount == 0, tries < 500 {
            try await Task.sleep(for: .milliseconds(10))
            tries += 1
        }
        try #require(model.pending != nil)
        try await shoot()
        await store.releaseStaging()
        await taking.value
    }

    private func snapshots() async throws {
        let now = Date.now
        let hour: TimeInterval = 3600
        let screen = Self.screen()
        let agent = AgentSessionMark(
            clientKey: "claude-code", clientName: "Claude Code",
            session: .process(MachineOwner(processIdentifier: 4242, startedAt: now)),
            startedAt: now.addingTimeInterval(-3 * hour), endedAt: now.addingTimeInterval(-2 * hour))
        let records: [(SnapshotRecord, Data?, UInt64, UInt64)] = [
            (
                record("Fresh install", at: now.addingTimeInterval(-5 * 24 * hour), kept: true), screen,
                2_150_000_000, 310_000_000
            ),
            (
                record(
                    SnapshotRecord.guestName(account: "alex", at: now.addingTimeInterval(-30 * hour)),
                    at: now.addingTimeInterval(-30 * hour), origin: .guest(account: "alex")), nil, 1_620_000_000,
                120_000_000
            ),
            (
                record("Daily snapshot", at: now.addingTimeInterval(-26 * hour), origin: .schedule(.daily)), screen,
                1_480_000_000, 220_000_000
            ),
            (
                record(
                    SnapshotRecord.sessionName(for: "Claude Code", at: agent.startedAt), at: agent.startedAt,
                    origin: .agentSession(agent)), screen, 1_510_000_000, 95_000_000
            ),
            (
                record("Before migration", at: now.addingTimeInterval(-90 * 60), origin: .agent(client: "Claude Code")),
                screen, 1_520_000_000, 70_000_000
            ),
            (
                record("Mid-build", at: now.addingTimeInterval(-50 * 60), crashConsistent: true), screen,
                1_530_000_000, 60_000_000
            ),
            (
                record("Working session", at: now.addingTimeInterval(-10 * 60), memory: true), screen,
                9_870_000_000, 8_400_000_000
            ),
        ]
        var spaces: [SnapshotSpace] = []
        for (record, screen, allocated, frees) in records {
            try await store.commitSnapshot(record, screen: screen, of: machine.id)
            spaces.append(SnapshotSpace(id: record.id, usage: SpaceUsage(logical: allocated * 3, allocated: allocated)))
            await store.setReclaimable(frees, of: record.id)
        }
        await store.setSpace(
            MachineSpace(bundle: SpaceUsage(logical: 70 * Self.gib, allocated: 24 * Self.gib), snapshots: spaces),
            of: machine.id)
    }

    private func record(
        _ name: String, at date: Date, origin: SnapshotOrigin = .manual, memory: Bool = false,
        crashConsistent: Bool = false, kept: Bool = false
    ) -> SnapshotRecord {
        SnapshotRecord(
            name: name, createdAt: date, includesMemory: memory, isCrashConsistent: crashConsistent, origin: origin,
            hardware: machine.hardware, isKept: kept, networkPath: memory ? .direct : nil)
    }

    // A desktop with one window and no words.
    static func screen() -> Data {
        let width = 1280
        let height = 800
        guard
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return Data() }
        context.setFillColor(CGColor(srgbRed: 0.18, green: 0.32, blue: 0.45, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(srgbRed: 0.12, green: 0.12, blue: 0.14, alpha: 1))
        context.fill(CGRect(x: 0, y: height - 28, width: width, height: 28))
        context.setFillColor(CGColor(srgbRed: 0.94, green: 0.94, blue: 0.95, alpha: 1))
        context.fill(CGRect(x: 220, y: 160, width: 760, height: 460))
        context.setFillColor(CGColor(srgbRed: 0.82, green: 0.83, blue: 0.86, alpha: 1))
        context.fill(CGRect(x: 220, y: 590, width: 760, height: 30))
        guard let image = context.makeImage() else { return Data() }
        let rep = NSBitmapImageRep(cgImage: image)
        return rep.representation(using: .png, properties: [:]) ?? Data()
    }
}
