import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// Compact Disk… for a stopped machine, its progress with Cancel, and what the alert says it needs (ADR-0053).
extension LibraryModelTests {
    @Test func compactsTheSelectedMachine() async throws {
        let dev = try await machine("dev")
        let model = makeModel()
        let running = try await run(model)
        model.selection = dev.id
        let entry = try #require(item(model, "dev"))

        await model.compact(entry)

        try await eventually(timeout: .seconds(3)) { await store.compactions == [dev.id] }
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.compaction == nil }
        #expect(model.failure == nil)
        #expect(try await jobs.jobs().map(\.kind) == [.compactDisk])
        running.cancel()
    }

    @Test func showsCompactionProgress() async throws {
        let dev = try await machine("dev")
        let model = makeModel()
        let running = try await run(model)
        await store.holdCompactions()

        await model.compact(try #require(item(model, "dev")))

        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.compaction?.fraction == 0.5 }
        #expect(item(model, "dev")?.canDelete == false)
        await model.cancelCompaction(try #require(item(model, "dev")))
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.compaction == nil }
        #expect(model.failure == nil, "a cancel is no failure")
        #expect(await store.compactions == [dev.id])
        running.cancel()
    }

    @Test func offersCompactOnlyWhenStopped() async throws {
        let desk = try await machine("desk", display: DisplaySpec(width: 1280, height: 800))
        _ = try await machine("dev")
        let model = makeModel()
        let running = try await run(model)
        try await runMachine(desk)

        try await eventually(timeout: .seconds(3)) { item(model, "desk")?.state == .running }
        #expect(item(model, "desk")?.canCompact == false)
        #expect(item(model, "dev")?.canCompact == true)
        await model.compact(try #require(item(model, "desk")))
        #expect(await store.compactions.isEmpty)
        running.cancel()
    }

    @Test func disablesStartWhileCompacting() async throws {
        _ = try await machine("dev")
        let model = makeModel()
        let running = try await run(model)
        await store.holdCompactions()

        await model.compact(try #require(item(model, "dev")))

        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.compaction != nil }
        let compacting = try #require(item(model, "dev"))
        #expect(!compacting.canStart && !compacting.canCompact && compacting.primaryAction == nil)
        await store.releaseCompactions()
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.canStart == true }
        running.cancel()
    }

    // The room osmatesd checks for: the units with data and a margin, once the disk is counted.
    @Test func saysWhatACompactionNeeds() async throws {
        let dev = try await machine("dev")
        let model = makeModel()
        let running = try await run(model)
        await store.setDiskUsage(DiskUsage(size: 64 << 30, allocated: 50 << 30), of: dev.id)
        await store.setLayout(DiskLayout(extents: 300_000, compactedSize: 52 << 30), of: dev.id)
        let entry = try #require(item(model, "dev"))

        try await eventually(timeout: .seconds(3)) { await model.compactionPlan(for: entry)?.neededSpace != nil }
        #expect(
            await model.compactionPlan(for: entry)
                == LibraryModel.CompactionPlan(neededSpace: (52 << 30) + (1 << 30), keptByCopies: nil))
        _ = try await supervisor.cloneMachine(CloneRequest(source: "dev", name: "copy"))
        try await eventually(timeout: .seconds(3)) { item(model, "copy") != nil }
        #expect(await model.compactionPlan(for: entry)?.keptByCopies == 50 << 30)
        running.cancel()
    }

    // With less than 20 GiB left once the copy is written, the copy takes the volume's small pieces.
    @Test func saysWhenTooLittleRoomWouldStayAfterTheCopy() async throws {
        let dev = try await machine("dev")
        let model = makeModel()
        let running = try await run(model)
        await store.setDiskUsage(DiskUsage(size: 64 << 30, allocated: 50 << 30), of: dev.id)
        await store.setLayout(DiskLayout(extents: 300_000, compactedSize: 52 << 30), of: dev.id)
        let entry = try #require(item(model, "dev"))
        try await eventually(timeout: .seconds(3)) { await model.compactionPlan(for: entry)?.neededSpace != nil }
        #expect(await model.compactionPlan(for: entry)?.littleRoomLeft == nil, "a volume with 1 TiB free")

        await store.setVolume(
            LibraryVolume(name: "Macintosh HD", available: (52 << 30) + (12 << 30), free: (52 << 30) + (12 << 30)))
        #expect(await model.compactionPlan(for: entry)?.littleRoomLeft == 12 << 30)
        await store.setVolume(
            LibraryVolume(name: "Macintosh HD", available: (52 << 30) + (20 << 30), free: (52 << 30) + (20 << 30)))
        #expect(await model.compactionPlan(for: entry)?.littleRoomLeft == nil)
        running.cancel()
    }

    // As `osmates vm compact` starts it, or this app before it was opened again.
    @Test func showsACompactionStartedElsewhere() async throws {
        let dev = try await machine("dev")
        let model = makeModel()
        let running = try await run(model)
        await store.holdCompactions()

        let job = try await jobs.startJob(.compactDisk(machine: "dev"))

        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.compaction?.job == job.id }
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.compaction?.fraction == 0.5 }
        let compacting = try #require(item(model, "dev"))
        #expect(!compacting.canStart && !compacting.canCompact && !compacting.canDelete)
        await store.releaseCompactions()
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.compaction == nil }
        #expect(item(model, "dev")?.canStart == true)
        #expect(await store.compactions == [dev.id])
        running.cancel()
    }

    // osmatesd counts a stopped machine's disk once its info is first asked for; the detail shows what the count found
    // as soon as it lands, without another selection.
    @Test func showsAFragmentedDiskOnceItIsCounted() async throws {
        let dev = try await machine("dev")
        await store.setDiskUsage(DiskUsage(size: 64 << 30, allocated: 50 << 30), of: dev.id)
        await store.setLayout(DiskLayout(extents: 300_000, compactedSize: 52 << 30), of: dev.id)
        await store.holdCountings()
        let model = makeModel()
        let running = try await run(model)

        model.selection = dev.id
        try await eventually(timeout: .seconds(3)) { model.selectedInfo?.disk != nil }
        #expect(model.selectedInfo?.disk?.isFragmented == false, "not counted yet")
        try await eventually(timeout: .seconds(3)) { await store.countings[dev.id] == 1 }
        await store.releaseCountings()

        try await eventually(timeout: .seconds(3)) { model.selectedInfo?.disk?.isFragmented == true }
        #expect(item(model, "dev")?.canCompact == true)
        running.cancel()
    }

    @Test func reportsAFailedCompaction() async throws {
        _ = try await machine("dev")
        let model = makeModel()
        let running = try await run(model)
        let refusal = ServiceError.insufficientSpace(
            needed: 51 << 30, available: 40 << 30, volume: "Macintosh HD", purpose: .compaction)
        await store.setCompactionFailure(refusal)

        await model.compact(try #require(item(model, "dev")))

        try await eventually(timeout: .seconds(3)) { model.failure != nil }
        #expect(model.failure?.action == .compact && model.failure?.machine == "dev")
        #expect(String(describing: try #require(model.failure?.error)) == refusal.description)
        try await eventually(timeout: .seconds(3)) { item(model, "dev")?.compaction == nil }
        running.cancel()
    }
}
