import Foundation
import OSMatesDomain
import Testing

// FX-26: a Windows machine's real-time clock keeps local time in the zone the agent reports, in its bundle's `clock`,
// and the agent's first answer of every run and after each restart sets Windows' time (ADR-0065).
extension IntegrationTests.Windows {
    // A System record: its number, provider, id and when Windows logged it, as a FILETIME in UTC. Kernel-General 1
    // adds how far it moved the clock in milliseconds and the process; Kernel-Boot 238 its message; Service Control
    // Manager 7045 the service's name.
    struct ClockRecord: Equatable {
        var id: Int64
        var provider: String
        var event: Int
        var time: Date
        var detail: String

        var isClockChange: Bool { provider == "Microsoft-Windows-Kernel-General" && event == 1 }
        var isStart: Bool { provider == "Microsoft-Windows-Kernel-General" && event == 12 }
        var isShutdown: Bool { provider == "Microsoft-Windows-Kernel-General" && event == 13 }
        var isFirmwareTime: Bool { provider == "Microsoft-Windows-Kernel-Boot" && event == 238 }
        var isAgentInstalled: Bool {
            provider == "Service Control Manager" && event == 7045 && detail == "OSMates Agent"
        }
        // Kernel-General 1's change in milliseconds.
        var change: Int64? { isClockChange ? detail.split(separator: " ").first.flatMap { Int64($0) } : nil }

        init?(_ line: Substring) {
            let fields = line.split(separator: "\t", maxSplits: 4, omittingEmptySubsequences: false)
            guard fields.count == 5, let id = Int64(fields[0]), let event = Int(fields[2]),
                let fileTime = Int64(fields[3])
            else { return nil }
            self.id = id
            provider = String(fields[1])
            self.event = event
            time = Date(timeIntervalSince1970: Double(fileTime - 116_444_736_000_000_000) / 10_000_000)
            detail = String(fields[4]).trimmingCharacters(in: .whitespaces)
        }
    }

    static func clockRecords(_ selection: String) -> String {
        """
        \(selection) | ForEach-Object { $e = $_; $x = ''; \
        if ($e.ProviderName -eq 'Microsoft-Windows-Kernel-General' -and $e.Id -eq 1) { \
        $x = [string][long]($e.Properties[0].Value - $e.Properties[1].Value).TotalMilliseconds + ' ' + \
        [regex]::Match($e.Message, "Process: '([^']*)'").Groups[1].Value } \
        elseif ($e.ProviderName -eq 'Microsoft-Windows-Kernel-Boot' -and $e.Id -eq 238) { \
        $x = $e.Message -replace '\\s+', ' ' } \
        elseif ($e.ProviderName -eq 'Service Control Manager' -and $e.Id -eq 7045) { $x = [string]$e.Properties[0].Value }; \
        "$($e.RecordId)`t$($e.ProviderName)`t$($e.Id)`t$($e.TimeCreated.ToFileTimeUtc())`t$x" }
        """
    }

    // The oldest records: Setup's, which a new machine or a base's clone keeps.
    static let setupRecords = clockRecords("Get-WinEvent -LogName System -Oldest -MaxEvents 5000")

    // The clock's changes and the firmware's time since the newest start, after it.
    static let recordsOfTheBoot = clockRecords(
        "$k = Get-WinEvent -FilterHashtable @{LogName='System';ProviderName='Microsoft-Windows-Kernel-General';Id=1,12} "
            + "-MaxEvents 100; $s = ($k | Where-Object Id -eq 12 | Select-Object -First 1).RecordId; "
            + "@($k | Where-Object { $_.RecordId -ge $s }) + @(Get-WinEvent -FilterHashtable @{LogName='System';"
            + "ProviderName='Microsoft-Windows-Kernel-Boot';Id=238} -MaxEvents 1)")

    func clockRecords(_ script: String, of name: String, in environment: IntegrationEnvironment) throws
        -> [ClockRecord]
    {
        try powerLog(script, of: name, in: environment).split(whereSeparator: \.isNewline).compactMap(ClockRecord.init)
            .sorted { $0.id < $1.id }
    }

    // The zone, its offset from UTC now, and W32Time's start type.
    struct GuestZone: Equatable {
        var zone: String
        var offset: Int64
        var w32Time: String
    }

    static let guestZone = """
        "$(tzutil.exe /g)`t$([long][TimeZoneInfo]::Local.GetUtcOffset([DateTime]::UtcNow).TotalSeconds)`t\
        $((Get-Service W32Time).StartType)"
        """

    func guestZone(of name: String, in environment: IntegrationEnvironment) throws -> GuestZone {
        let fields = try powerLog(Self.guestZone, of: name, in: environment).split(separator: "\t").map(String.init)
        let offset = try #require(fields.count == 3 ? Int64(fields[1]) : nil, "\(fields)")
        return GuestZone(zone: fields[0], offset: offset, w32Time: fields[2])
    }

    // Windows' UTC against the Mac's, half the call's round trip allowed besides the 2 s.
    func expectsTheMacsTime(_ name: String, in environment: IntegrationEnvironment, after event: String) throws {
        let before = Date.now.timeIntervalSince1970
        let guest = try powerLog("[DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()", of: name, in: environment)
        let after = Date.now.timeIntervalSince1970
        let seconds = try #require(Double(guest), "\(guest)") / 1000
        let difference = seconds - (before + after) / 2
        print("FX-26 clock: Windows' UTC is \(difference) s from the Mac's \(event).")
        #expect(abs(difference) <= 2 + (after - before) / 2, "\(difference) s \(event)")
    }

    static func clock(at file: URL) throws -> Int64 {
        try #require(RealTimeClockOffset(Data(contentsOf: file))?.seconds, "\(file.path) holds no clock")
    }

    // Stops the machine and reads its `clock`, which the worker writes before it reports the stop.
    func expectsTheKeptClock(_ run: WindowsRun, _ expected: Int64, after event: String) async throws {
        try await run.stops()
        let kept = try Self.clock(at: try run.bundle.realTimeClock)
        print("FX-26 clock: the bundle's clock is \(kept) s \(event).")
        #expect(abs(kept - expected) <= 2, "\(kept), not \(expected) \(event)")
    }

    // Starts the machine, then checks the clock's changes since the boot: the agent's first set is among them, and none
    // moves the clock by more than 2.5 s.
    func startsOnTime(_ run: WindowsRun, after event: String) async throws {
        try run.environment.run(run.environment.cli, "vm", "start", run.name, "--wait", "agent")
        try await bootsOnTime(run, after: event)
    }

    // A boot after the one `previous` started, if given.
    func bootsOnTime(_ run: WindowsRun, after event: String, since previous: Int64? = nil) async throws {
        let (environment, name) = (run.environment, run.name)
        var records: [ClockRecord] = []
        #expect(
            try await environment.eventually(timeout: .seconds(300)) {
                guard let found = try? clockRecords(Self.recordsOfTheBoot, of: name, in: environment),
                    let start = found.first(where: \.isStart), start.id > previous ?? 0
                else { return false }
                records = found
                return records.contains(where: \.isClockChange)
            }, "no clock/set since the boot \(event): \(records)")
        for record in records where record.isClockChange || record.isFirmwareTime {
            print("FX-26 clock: \(event): \(record.provider) \(record.event) \(record.detail)")
        }
        let changes = records.compactMap(\.change)
        #expect(changes.allSatisfy { abs($0) <= 2500 }, "\(event): \(changes) ms")
        try expectsTheMacsTime(name, in: environment, after: event)
    }

    // Setup's records end with the shutdown that follows the agent's installation; until specialize's time zone step
    // Windows runs in Pacific time, after it in the machine's zone (ADR-0065).
    func checksSetupsClock(_ run: WindowsRun) throws {
        guard let installedAt = run.installedAt else {
            run.note("Setup's clock is checked from the ISO or a base's clone, not on a kept clone")
            return
        }
        let records = try clockRecords(Self.setupRecords, of: run.name, in: run.environment)
        let agentInstalled = records.firstIndex(where: \.isAgentInstalled)
        let agent = try #require(agentInstalled, "no 7045 for OSMates Agent")
        let shutdownAfter = records[agent...].first(where: \.isShutdown)
        let shutdown = try #require(shutdownAfter, "no shutdown after the agent's installation")
        // Windows numbers the next start's EventLog records before the kernel's records of that shutdown.
        let setup = records.filter { record in
            record.id <= shutdown.id
                && !(record.provider == "EventLog" && record.id > records[agent].id && record.time > shutdown.time)
        }
        let installed = setup.firstIndex(where: \.isAgentInstalled) ?? agent
        func boot(_ index: Int) -> Int { setup[..<index].count(where: \.isStart) }
        let jumps = setup.indices.filter { abs(setup[$0].change ?? 0) > 60_000 }
        #expect(jumps.count <= 1, "\(jumps.map { setup[$0] })")
        if let jump = jumps.first {
            #expect(boot(jump) < boot(installed), "the jump is in the first logon's boot: \(setup[jump])")
        }
        let start = jumps.first ?? setup.startIndex
        let window = installedAt.addingTimeInterval(-7200)...installedAt.addingTimeInterval(5)
        let outside = setup[start...].filter { !window.contains($0.time) }
        #expect(outside.isEmpty, "\(outside.prefix(5))")
        let last = try #require(setup.last)
        #expect(
            installedAt.timeIntervalSince(last.time) <= 120, "Setup's last record \(last), installed \(installedAt)")
        let firmware = setup.filter(\.isFirmwareTime)
        #expect(firmware.allSatisfy { $0.detail.contains("bias: 2047") }, "\(firmware)")

        let earlier = setup[..<start]
        let offset = earlier.first.map { $0.time.timeIntervalSince(installedAt) }
        print(
            "FX-26 clock: Setup ran \(boot(setup.endIndex)) boots; "
                + (jumps.first.map {
                    "the clock moved \(setup[$0].detail) ms in boot \(boot($0)), \(earlier.count) records before it, "
                        + "the first \(offset.map { String(format: "%.0f", $0) } ?? "-") s from the installation's end"
                } ?? "no clock change over a minute") + ".")
        for record in firmware {
            print("FX-26 clock: Setup's boot \(boot(setup.firstIndex(of: record) ?? 0)): \(record.detail)")
        }
    }

    // Records the zone and W32Time and puts both back, also when a check throws; the machine is left stopped, its clock
    // at the zone's offset.
    func checksTheRealTimeClock(_ run: WindowsRun) async throws {
        let (environment, name) = (run.environment, run.name)
        let found = try guestZone(of: name, in: environment)
        print("FX-26 clock: \(name) is in \(found.zone), \(found.offset) s from UTC, W32Time \(found.w32Time).")
        let outcome = await Result { try await checksTheRealTimeClock(run, from: found) }
        try await run.answers()
        _ = try powerLog(
            "tzutil.exe /s \"\(found.zone)\"; Set-Service W32Time -StartupType \(found.w32Time)", of: name,
            in: environment)
        try await expectsTheKeptClock(run, found.offset, after: "with \(found.zone) back")
        try outcome.get()
    }

    private func checksTheRealTimeClock(_ run: WindowsRun, from found: GuestZone) async throws {
        let (environment, name) = (run.environment, run.name)
        try checksSetupsClock(run)

        // A cold start, with nothing but the agent to set the time.
        _ = try powerLog(
            "Set-Service W32Time -StartupType Disabled; Stop-Service W32Time -Force", of: name, in: environment)
        try await run.stops()
        try await startsOnTime(run, after: "a cold start")
        try await expectsTheKeptClock(run, found.offset, after: "a cold start")

        // Another zone: Windows keeps its UTC, and the clock takes the zone the agent reports while Windows runs.
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        let zone = "SE Asia Standard Time"
        _ = try powerLog("tzutil.exe /s \"\(zone)\"", of: name, in: environment)
        #expect(try guestZone(of: name, in: environment).offset == 25200)
        try expectsTheMacsTime(name, in: environment, after: "the change to \(zone)")
        let bundle = try run.bundle
        let changed = Date.now
        #expect(
            try await environment.eventually(timeout: .seconds(30)) {
                (try? Self.clock(at: bundle.realTimeClock)) == 25200
            }, "the bundle's clock in \(zone) while Windows runs")
        print("FX-26 clock: the bundle's clock took \(zone) within \(Date.now.timeIntervalSince(changed)) s.")

        // A restart in the same run: Windows boots from the clock, and the agent's next answer sets its time.
        let previous = try #require(
            try clockRecords(Self.recordsOfTheBoot, of: name, in: environment).first(where: \.isStart))
        _ = try? environment.exec(name, ["shutdown.exe", "/r", "/t", "0"])
        try await bootsOnTime(run, after: "a restart in \(zone)", since: previous.id)
        #expect(try guestZone(of: name, in: environment).offset == 25200)

        try await expectsTheKeptClock(run, 25200, after: "a stop in \(zone)")
        try await startsOnTime(run, after: "a start in \(zone)")
        #expect(try guestZone(of: name, in: environment).offset == 25200)
    }
}
