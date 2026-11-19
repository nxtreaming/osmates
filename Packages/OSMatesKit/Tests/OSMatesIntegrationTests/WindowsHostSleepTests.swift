import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0109: Windows on the engine through the Mac's sleep, feigned with the Debug worker's TestHostSleep
// default: five holds of 30 s with the guest's counter standing still, its clock set and its network up after each,
// the last after its default route was deleted, the keep-awake assertion, and a stop that waits through a hold.
extension IntegrationTests.Windows {
    // powershell.exe reads every argument after -Command as part of the command, so the date goes into the script.
    static func hostSleepEvents(since date: Date) -> String {
        """
        $s = [DateTime]::Parse('\(date.ISO8601Format())').ToUniversalTime(); \
        @(Get-WinEvent -FilterHashtable @{LogName='System';StartTime=$s} -ErrorAction SilentlyContinue | \
        Where-Object { ($_.ProviderName -eq 'Microsoft-Windows-Kernel-Power' -and $_.Id -eq 41) -or \
        ($_.ProviderName -eq 'stornvme' -and $_.Id -eq 129) -or ($_.ProviderName -eq 'disk' -and $_.Id -eq 153) } \
        ).Count
        """
    }

    func checksTheHostSleep(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let id = try run.configuration().id
        let sleep = IntegrationTests.HostSleep()
        defer { sleep.forget(in: environment) }
        let began = Date.now
        func feign(_ state: String) throws {
            try sleep.feign(state, for: id, in: environment)
        }
        func system(_ script: String) throws -> String {
            try environment.guestOutput(name, ["powershell.exe", "-NoProfile", "-Command", script])
        }

        let evidence = WindowsNetworkEvidence(machine: name, environment: environment)
        var evidenceFinished = false
        defer { if !evidenceFinished { evidence.finish(keeping: true) } }
        let stream = try GuestStream(machine: name, GuestStream.windows, in: environment)
        defer { stream.stop() }
        try await Task.sleep(for: .seconds(5))
        for cycle in 1...5 {
            if cycle == 5 {
                evidence.start()
                _ = try environment.guestOutput(name, "route.exe", "delete", "0.0.0.0")
                evidence.snapshot("after-route-deletion")
            }
            let asked = Date.now
            try feign("asleep")
            #expect(
                try await environment.eventually(timeout: .seconds(5), every: .milliseconds(100)) {
                    try sleep.isPausedAsleep(name, in: environment)
                }, "cycle \(cycle): paused, the Mac is asleep")
            try await Task.sleep(for: .seconds(30))
            let woke = Date.now
            try feign("awake")
            #expect(
                try await environment.eventually(timeout: .seconds(2), every: .milliseconds(100)) {
                    try sleep.isRunning(name, in: environment)
                }, "cycle \(cycle): running within 2 s of the wake")
            #expect(
                try await environment.eventually(timeout: .seconds(10), every: .milliseconds(250)) {
                    let readiness = try environment.info(of: name).agent?.readiness
                    // The last cycle's route went before the sleep; its join is checked below.
                    guard let readiness, readiness.clock.isSynced, cycle == 5 || readiness.network == .connected,
                        sleep.isChecked(readiness, since: woke), let last = stream.lines.last, last.arrived > woke
                    else { return false }
                    return abs(last.utc - last.arrived.timeIntervalSince1970) < 1
                }, "cycle \(cycle): within 10 s the clock is synced, the stream within 1 s and the network up")
            let during = stream.lines.filter { $0.arrived > asked.addingTimeInterval(1) && $0.arrived < woke }
            #expect(during.isEmpty, "cycle \(cycle): \(during.count) lines while held")
            if let before = stream.lines.last(where: { $0.arrived <= asked }),
                let after = stream.lines.first(where: { $0.arrived >= woke })
            {
                let growth =
                    (after.uptime - before.uptime) - after.arrived.timeIntervalSince(woke)
                    - asked.timeIntervalSince(before.arrived)
                print("HOST-SLEEP cycle \(cycle): TickCount grew \(growth) s over the hold")
                #expect(growth < 1, "cycle \(cycle): the engine's counter stands still")
            }
        }
        let joined = try await environment.eventually(timeout: .seconds(40)) {
            let events = try environment.events(of: name).joined(separator: "\n")
            return events.contains("The network did not come back after the Mac woke")
                && events.contains("Joined the network again.")
        }
        #expect(joined, "the last cycle's join")
        let joinedAt = ContinuousClock.now
        let connected = try await environment.eventually(timeout: .seconds(60)) {
            try environment.info(of: name).agent?.readiness?.network == .connected
        }
        #expect(connected, "connected within 60 s of the join")
        if !connected {
            // Windows' DHCP renew can time out after the join: the addresses and routes 60 and 120 s after it, and
            // whether a later retry of Windows' own brings the route back.
            evidence.snapshot("60-s-after-the-join")
            let later = try await environment.eventually(timeout: .seconds(60), every: .seconds(5)) {
                try environment.info(of: name).agent?.readiness?.network == .connected
            }
            let after = ContinuousClock.now - joinedAt
            evidence.record("later-retry") { later ? "connected \(after) after the join" : "not connected in \(after)" }
            if later { try await Task.sleep(until: joinedAt + .seconds(120)) }
            evidence.snapshot("120-s-after-the-join")
        }
        let route = try system("@(Get-NetRoute -DestinationPrefix 0.0.0.0/0 -ErrorAction SilentlyContinue).Count")
        let hasRoute = (Int(route) ?? 0) > 0
        #expect(hasRoute, "Windows has its default route again: \(route)")
        evidence.finish(keeping: !joined || !connected || !hasRoute)
        evidenceFinished = true
        let answers = try sleep.answers(of: name, since: began, in: environment)
        #expect(answers.count == 5 && answers.allSatisfy { $0.milliseconds < 5000 && $0.outcome == "held" })
        #expect(stream.isUnbroken, "the stream is unbroken: \(stream.summary)")
        let faults = try system(Self.hostSleepEvents(since: began))
        #expect(faults == "0", "Kernel-Power 41, stornvme 129 or disk 153 since the step began")
        stream.stop()

        // The clone is muted, so coreaudiod holds nothing for its worker.
        let pid = try sleep.worker(of: name, in: environment)
        try environment.run(environment.cli, "vm", "set", name, "--keep-awake")
        #expect(
            try await environment.eventually(timeout: .seconds(2), every: .milliseconds(200)) {
                try sleep.keepsAwake(pid, in: environment)
            }, "the worker keeps the Mac awake")
        try environment.run(environment.cli, "vm", "set", name, "--no-keep-awake")
        #expect(
            try await environment.eventually(timeout: .seconds(2), every: .milliseconds(200)) {
                try !sleep.keepsAwake(pid, in: environment)
            }, "and lets it sleep again")

        try environment.run(environment.cli, "vm", "stop", name)
        try feign("asleep")
        try await Task.sleep(for: .seconds(30))
        #expect(try environment.info(of: name).status.state == .stopping, "still stopping while held")
        try feign("awake")
        #expect(
            try await environment.eventually(timeout: .seconds(300)) {
                try environment.info(of: name).status.state == .stopped
            }, "stopped through Windows")
        let detail = try environment.info(of: name).status.detail ?? ""
        #expect(!detail.contains("power cut"), "\(detail)")
        try await run.start()
    }
}
