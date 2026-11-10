import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// osmatesd's view of the Mac's memory pressure and thermal state, from the two ports (ADR-0170).
@Suite(.timeLimit(.minutes(1))) struct HostConditionsTests {
    let memory = FakeHostMemoryPressure()
    let thermal = FakeHostThermalState()
    let lines = Locked<[String]>([])

    func conditions() -> HostConditions {
        let lines = lines
        return HostConditions(memory: memory, thermal: thermal, log: { line in lines.withLock { $0.append(line) } })
    }

    func eventually(_ condition: () async -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(10)
        while !(await condition()), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(await condition())
    }

    @Test func startsCalmAndFollowsBothSources() async {
        let conditions = conditions()
        #expect(await conditions.current == .calm)
        let running = Task { await conditions.run() }
        defer { running.cancel() }

        memory.send(.critical)
        await eventually { await conditions.current == HostCondition(memory: .critical) }
        thermal.send(.serious)
        await eventually { await conditions.current == HostCondition(memory: .critical, thermal: .serious) }
        memory.send(.normal)
        await eventually { await conditions.current == HostCondition(thermal: .serious) }
        #expect(
            lines.value == [
                "The Mac's memory pressure critical, thermal state nominal",
                "The Mac's memory pressure critical, thermal state serious",
                "The Mac's memory pressure normal, thermal state serious",
            ], "the first nominal is no change")
    }

    @Test func tellsEachFollowerTheConditionThenEachChangeOnce() async {
        let conditions = conditions()
        let running = Task { await conditions.run() }
        defer { running.cancel() }
        let changes = await conditions.changes()
        var iterator = changes.makeAsyncIterator()
        #expect(await iterator.next() == .calm)

        thermal.send(.nominal)
        thermal.send(.critical)
        #expect(await iterator.next() == HostCondition(thermal: .critical), "a level it had already is no change")
        memory.send(.warning)
        #expect(await iterator.next() == HostCondition(memory: .warning, thermal: .critical))
    }

    @Test func endsItsFollowersWhenBothSourcesEnd() async {
        let conditions = conditions()
        let changes = await conditions.changes()
        let running = Task { await conditions.run() }
        memory.finish()
        thermal.finish()
        await running.value
        var seen: [HostCondition] = []
        for await change in changes {
            seen.append(change)
        }
        #expect(seen == [.calm])
    }
}
