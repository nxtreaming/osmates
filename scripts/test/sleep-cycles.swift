// Usage: swift scripts/test/sleep-cycles.swift [--injected | --dry-run] [--cycles N] [--keep-awake-from K] [--osmates PATH]
//        <machine>...
// Sleeps the Mac with machines running, one machine at a time, and judges each wake (ADR-0109). Real sleeps need the
// night's wakes that `sudo scripts/test/schedule-wakes.sh HH:MM` scheduled. Each machine gets N short sleeps and one long
// one: the script sleeps the Mac with `pmset sleepnow` 30 s before a short slot, skipping a slot less than 35 s away,
// and for the first slot of a block, which ends a long sleep, once every wake scheduled before it has passed; 15 s into
// each wake `caffeinate -u -t 2` makes it a full wake. --injected holds each machine for 30 s through the Debug worker's
// TestHostSleep default instead, while the Mac is in use or not. --dry-run reads `pmset -g sched` lines from its input,
// as `sh scripts/test/schedule-wakes.sh --dry-run HH:MM` prints them, and prints when each cycle would sleep and wake, with
// each wake's checks taking 40 s and each change of machine 3 minutes; it runs nothing. Each cycle streams a numbered
// line every second from the guest and reads the worker's answer, hold and release, `pmset -g log` and
// `pmset -g assertions`. The first 3 real cycles are calibration: one that did not sleep, wake at its slot or reach a
// full wake stops the run before the long sleep. A real run stops when a person uses the Mac. A CSV row per cycle goes
// to ~/Library/Logs/OSMates/sleep-cycles-<date>.csv, and one summary line to the output. Run it in the background: the
// session that starts it loses its connection at each sleep.

import Foundation

struct Options {
    var injected = false
    var dryRun = false
    var cycles = 50
    var keepAwakeFrom: Int?
    var osmates = "osmates"
    var machines: [String] = []
}

func fail(_ message: String, status: Int32 = 1) -> Never {
    FileHandle.standardError.write(Data("sleep-cycles: \(message)\n".utf8))
    exit(status)
}

func say(_ message: String) {
    print("\(Date.now.formatted(.iso8601)) \(message)")
    fflush(stdout)
}

// Set while parsing, before any other thread starts; the stream's handler and the exit handlers only read it.
nonisolated(unsafe) var options = Options()
var arguments = CommandLine.arguments.dropFirst()
while let argument = arguments.popFirst() {
    switch argument {
    case "--injected": options.injected = true
    case "--dry-run": options.dryRun = true
    case "--cycles":
        guard let count = arguments.popFirst().flatMap(Int.init), count > 0 else { fail("--cycles takes a count") }
        options.cycles = count
    case "--keep-awake-from":
        guard let cycle = arguments.popFirst().flatMap(Int.init), cycle > 0 else {
            fail("--keep-awake-from takes a cycle")
        }
        options.keepAwakeFrom = cycle
    case "--osmates":
        guard let path = arguments.popFirst() else { fail("--osmates takes a path") }
        options.osmates = path
    case "-h", "--help":
        print(
            "usage: swift scripts/test/sleep-cycles.swift [--injected | --dry-run] [--cycles N] [--keep-awake-from K] "
                + "[--osmates PATH] <machine>...")
        exit(0)
    default:
        guard !argument.hasPrefix("-") else { fail("unknown option \(argument)", status: 64) }
        options.machines.append(argument)
    }
}
guard !options.machines.isEmpty else { fail("name at least one machine", status: 64) }
guard !(options.injected && options.dryRun) else { fail("--injected and --dry-run do not go together", status: 64) }

// fail(), the end, SIGINT, SIGTERM and SIGHUP leave the worker's defaults as they were.
func forgetTestHostSleep() {
    guard options.injected else { return }
    let process = Process()
    process.executableURL = URL(filePath: "/usr/bin/defaults")
    process.arguments = ["delete", "com.osmates.OSMates.Worker", "TestHostSleep"]
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    if (try? process.run()) != nil {
        process.waitUntilExit()
    }
}
atexit { forgetTestHostSleep() }
signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
var endingSignals = [SIGINT, SIGTERM]
// A dispatch source fires even for an ignored signal, so SIGHUP gets one only at its default action (nil), not under
// nohup.
if options.injected, signal(SIGHUP, SIG_IGN) == nil {
    endingSignals.append(SIGHUP)
}
let signalSources = endingSignals.map { number in
    let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
    source.setEventHandler { exit(128 + number) }
    source.resume()
    return source
}

// pmset's log, the worker's log and `vm info` date what they say in whole seconds.
func wholeSecond(_ date: Date) -> Date {
    Date(timeIntervalSince1970: date.timeIntervalSince1970.rounded(.down))
}

// MARK: - Slots

// The wakes of osmates-sleep-check that a `pmset -g sched` listing names, in order. The listing gives the year in four
// digits; `pmset schedule` takes two.
func scheduledWakes(in listing: String) -> [Date] {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = .current
    formatter.dateFormat = "MM/dd/yyyy HH:mm:ss"
    return listing.split(separator: "\n").compactMap { line -> Date? in
        guard line.contains("osmates-sleep-check"),
            let match = line.firstMatch(of: #/wake at (\d\d\/\d\d\/\d{4} \d\d:\d\d:\d\d)/#)
        else { return nil }
        return formatter.date(from: String(match.output.1))
    }.sorted()
}

// Blocks of slots, split where two are more than 10 minutes apart: the first slot of every block but the first ends
// a long sleep.
func blocks(of slots: [Date]) -> [[Date]] {
    var blocks: [[Date]] = []
    for slot in slots {
        if let last = blocks.last?.last, slot.timeIntervalSince(last) <= 600 {
            blocks[blocks.count - 1].append(slot)
        } else {
            blocks.append([slot])
        }
    }
    return blocks
}

struct MachinePlan {
    var slots: [Date] = []
    var long: Date?
    var calibration: Set<Date> = []

    // N short sleeps, and the long one.
    var cycles: Int { options.cycles + (long == nil ? 0 : 1) }

    func kind(of slot: Date) -> String {
        slot == long ? "long" : calibration.contains(slot) ? "calibration" : "short"
    }
}

// The first machine takes the calibration block, when there is one, and the next block; every other machine the block
// after. A machine's block starts with its long slot.
func machinePlans(_ wakes: [Date], machines: Int) -> [MachinePlan] {
    var slotBlocks = blocks(of: wakes)
    let calibration = !slotBlocks.isEmpty && slotBlocks[0].count <= 3 ? slotBlocks.removeFirst() : []
    return (0..<machines).map { index in
        let block = slotBlocks.isEmpty ? [] : slotBlocks.removeFirst()
        return MachinePlan(
            slots: (index == 0 ? calibration : []) + block, long: block.first,
            calibration: index == 0 ? Set(calibration) : [])
    }
}

// When the Mac sleeps for `slot`: 30 s before a short slot, and at once for a long one, but never before every wake
// scheduled ahead of the slot has passed, so that none cuts the sleep. Nil for a short slot it is too late for.
func sleepTime(for slot: Date, isLong: Bool, scheduled: [Date], now: Date) -> Date? {
    guard isLong || slot.timeIntervalSince(now) >= 35 else { return nil }
    let earlier = scheduled.filter { $0 > now && $0 < slot }.max()
    let sleepAt = max(isLong ? now : slot.addingTimeInterval(-30), earlier?.addingTimeInterval(20) ?? now)
    return isLong || slot.timeIntervalSince(sleepAt) >= 30 ? sleepAt : nil
}

// The next slot of the plan and when to sleep for it; the slots it is too late for are dropped.
func nextSleep(
    _ slots: inout [Date], of plan: MachinePlan, scheduled: [Date], now: Date
) -> (slot: Date, sleepAt: Date)? {
    while !slots.isEmpty {
        let slot = slots.removeFirst()
        if let sleepAt = sleepTime(for: slot, isLong: slot == plan.long, scheduled: scheduled, now: now) {
            return (slot, sleepAt)
        }
    }
    return nil
}

if options.dryRun {
    let listing = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
    let wakes = scheduledWakes(in: listing).filter { $0 > .now.addingTimeInterval(35) }
    guard !wakes.isEmpty else { fail("no wake of osmates-sleep-check to come on the input") }
    let time = Date.FormatStyle(date: .omitted, time: .standard)
    var now = Date.now
    for (index, plan) in machinePlans(wakes, machines: options.machines.count).enumerated() {
        let machine = options.machines[index]
        if index > 0 {
            now += 180
        }
        var slots = plan.slots
        var kinds: [String: Int] = [:]
        for number in 1...plan.cycles {
            guard let (slot, sleepAt) = nextSleep(&slots, of: plan, scheduled: wakes, now: now) else {
                print("\(machine): no slot left after \(number - 1) cycles")
                break
            }
            let kind = plan.kind(of: slot)
            kinds[kind, default: 0] += 1
            let minutes = String(format: "%.1f", slot.timeIntervalSince(sleepAt) / 60)
            print(
                "\(machine) cycle \(number) \(kind): sleeps \(sleepAt.formatted(time)), wakes \(slot.formatted(time)), "
                    + "\(minutes) min")
            now = slot.addingTimeInterval(40)
        }
        print("\(machine): " + kinds.sorted { $0.key < $1.key }.map { "\($0.value) \($0.key)" }.joined(separator: ", "))
    }
    exit(0)
}

// MARK: - Commands

struct Finished {
    var status: Int32
    var output: String
}

@discardableResult
func run(_ executable: String, _ arguments: [String], checked: Bool = true) -> Finished {
    let process = Process()
    process.executableURL =
        executable.hasPrefix("/")
        ? URL(filePath: executable) : URL(filePath: "/usr/bin/env")
    process.arguments = executable.hasPrefix("/") ? arguments : [executable] + arguments
    let output = Pipe()
    process.standardOutput = output
    process.standardError = output
    do {
        try process.run()
    } catch {
        fail("cannot run \(executable): \(error)")
    }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    let finished = Finished(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    if checked, finished.status != 0 {
        fail("\(executable) \(arguments.joined(separator: " ")) ended \(finished.status): \(finished.output)")
    }
    return finished
}

@discardableResult
func osmates(_ arguments: String...) -> String {
    run(options.osmates, arguments).output
}

func info(of machine: String) -> [String: Any] {
    let data = Data(osmates("vm", "info", machine, "--json").utf8)
    return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
}

func status(of machine: String) -> [String: Any] {
    info(of: machine)["status"] as? [String: Any] ?? [:]
}

// The guest's readiness once a check since `release` wrote it; before that it is the verdict from before the sleep.
func readiness(of machine: String, since release: Date) -> [String: Any]? {
    guard let readiness = (info(of: machine)["agent"] as? [String: Any])?["readiness"] as? [String: Any],
        let stamp = readiness["checkedAt"] as? String, let checked = try? Date(stamp, strategy: .iso8601),
        checked >= wholeSecond(release)
    else { return nil }
    return readiness
}

// The Mac's idle time from IOHIDSystem, which a key, a click and `caffeinate -u` reset.
func idleTime() -> TimeInterval {
    let listing = run("/usr/sbin/ioreg", ["-c", "IOHIDSystem", "-d", "4", "-r", "-k", "HIDIdleTime"]).output
    guard let match = listing.firstMatch(of: #/"HIDIdleTime" = (\d+)/#), let nanoseconds = Double(match.output.1) else {
        return 0
    }
    return nanoseconds / 1e9
}

nonisolated(unsafe) var lastUserActivity = Date.now

func declareUserActivity() {
    run("/usr/bin/caffeinate", ["-u", "-t", "2"])
    lastUserActivity = .now
}

// Only the script's own `caffeinate -u` and the wakes may reset the idle time; a person's key or click ends the run.
func checkNobodyUsesTheMac() {
    let since = Date.now.timeIntervalSince(lastUserActivity)
    if idleTime() < since - 3 {
        stopEverything("a person used the Mac \(Int(idleTime())) s ago")
    }
}

// The Mac does not sleep on its own meanwhile, which before a long sleep can be most of an hour.
func stayAwake(until date: Date) {
    let seconds = Int(date.timeIntervalSinceNow.rounded(.up))
    guard seconds > 0 else { return }
    run("/usr/bin/caffeinate", ["-i", "-t", String(seconds)])
}

// MARK: - pmset

struct PowerEvent {
    var date: Date
    var kind: String
    var detail: String
}

let pmsetDate: DateFormatter = {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
    return formatter
}()

// From the second `start` falls in: powerd logs the sleep a moment after `pmset sleepnow`, often in the same second.
func powerEvents(since start: Date) -> [PowerEvent] {
    let from = wholeSecond(start)
    let log = run("/usr/bin/pmset", ["-g", "log"]).output
    return log.split(separator: "\n").suffix(4000).compactMap { line in
        guard
            let match = line.firstMatch(
                of: #/^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d [+-]\d{4}) (Sleep|Wake|DarkWake)\s+(.*)$/#),
            let date = pmsetDate.date(from: String(match.output.1)), date >= from
        else { return nil }
        return PowerEvent(date: date, kind: String(match.output.2), detail: String(match.output.3))
    }
}

func scheduledWakes() -> [Date] {
    scheduledWakes(in: run("/usr/bin/pmset", ["-g", "sched"]).output)
}

func assertions() -> String {
    run("/usr/bin/pmset", ["-g", "assertions"]).output
}

func keepsAwake(_ worker: Int32) -> Bool {
    assertions().split(separator: "\n").contains {
        $0.contains("pid \(worker)(") && $0.contains("PreventUserIdleSystemSleep named: \"OSMates keeps the Mac awake")
    }
}

// MARK: - The guest's stream

struct StreamLine {
    var arrived: Date
    var sequence: Int
    var uptime: Double
    var utc: Double
}

final class GuestStream: @unchecked Sendable {
    private let process = Process()
    private let lock = NSLock()
    private var buffer = Data()
    private var received: [StreamLine] = []
    private var unparsedTail = ""

    init(machine: String, system: String, osmates: String) {
        let script =
            switch system {
            // Windows PowerShell's .NET has no TickCount64; TickCount's 32 bits hold 24 days of uptime.
            case "windows":
                ["powershell.exe", "-NoProfile", "-Command",
                    "$i = 0; while ($true) { $i++; [Console]::Out.WriteLine(\"$i "
                        + "$(([Environment]::TickCount -band 0xFFFFFFFFL) / 1000) "
                        + "$([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() / 1000)\"); [Console]::Out.Flush(); "
                        + "Start-Sleep -Seconds 1 }"]
            // macOS has neither /proc/uptime nor date's %N: uptime is the clock less kern.boottime, read each round
            // because setting the clock moves kern.boottime by the same step.
            case "macOS":
                ["/bin/zsh", "-c",
                    #"zmodload zsh/datetime; i=0; while :; do i=$((i+1)); b=$(/usr/sbin/sysctl -n kern.boottime); "#
                        + #"s=${${b#*sec = }%%,*}; u=${${b#*usec = }%% *}; t=$EPOCHREALTIME; "#
                        + #"printf '%d %.3f %s\n' $i $((t - s - u / 1000000.0)) $t; sleep 1; done"#]
            default:
                ["sh", "-c",
                    #"i=0; while :; do i=$((i+1)); echo "$i $(cut -d' ' -f1 /proc/uptime) $(date -u +%s.%N)"; sleep 1; done"#]
            }
        process.executableURL = URL(filePath: "/usr/bin/env")
        process.arguments = [osmates, "vm", "exec", machine, "--"] + script
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            }
            self?.receive(data)
        }
        do {
            try process.run()
        } catch {
            fail("cannot stream from \(machine): \(error)")
        }
    }

    private func receive(_ data: Data) {
        let now = Date.now
        lock.lock()
        defer { lock.unlock() }
        buffer += data
        while let end = buffer.firstIndex(of: UInt8(ascii: "\n")) {
            var content = buffer[..<end]
            // Windows PowerShell's WriteLine ends a line with CRLF.
            if content.last == UInt8(ascii: "\r") {
                content.removeLast()
            }
            let line = String(decoding: content, as: UTF8.self)
            let fields = line.split(separator: " ")
            buffer.removeSubrange(...end)
            // Int(_:) also takes a sign, which the loop never prints.
            if fields.count == 3, fields[0].utf8.allSatisfy({ (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }),
                let sequence = Int(fields[0]), let uptime = Double(fields[1]),
                let utc = Double(fields[2])
            {
                received.append(StreamLine(arrived: now, sequence: sequence, uptime: uptime, utc: utc))
            } else {
                unparsedTail = String((unparsedTail + line + "\n").suffix(400))
            }
        }
    }

    var lines: [StreamLine] {
        lock.lock()
        defer { lock.unlock() }
        return received
    }

    // What the stream printed that is not three numbers, standard error included.
    var unparsed: String {
        lock.lock()
        defer { lock.unlock() }
        return unparsedTail
    }

    var isRunning: Bool { process.isRunning }

    func stop() {
        if process.isRunning { process.terminate() }
    }
}

// MARK: - The worker's lines

struct WorkerLines {
    var answers: [(date: Date, milliseconds: Int, outcome: String)] = []
    var releases: [Date] = []
}

func workerLines(of machine: String, since start: Date) -> WorkerLines {
    var lines = WorkerLines()
    for line in osmates("vm", "logs", machine, "--source", "worker").split(separator: "\n") {
        guard let date = try? Date(String(line.prefix { $0 != " " }), strategy: .iso8601),
            date >= start.addingTimeInterval(-1)
        else { continue }
        if let match = line.firstMatch(of: #/Answered the Mac's sleep after (\d+) ms: (.*)$/#) {
            lines.answers.append((date, Int(match.output.1) ?? .max, String(match.output.2)))
        } else if line.contains("The Mac woke after") {
            lines.releases.append(date)
        }
    }
    return lines
}

// MARK: - The run

struct Cycle {
    var machine: String
    var number: Int
    var kind: String
    var asked = Date.now
    var answerMilliseconds: Int?
    var outcome = ""
    var slept = false
    var heldSeconds: Double?
    var linesWhileHeld = 0
    var uptimeGrowth: Double?
    var runningAfter: Double?
    var clockSynced = false
    var streamOffset: Double?
    var connectedAfter: Double?
    var darkWakes = 0
    var darkWakesOutside = 0
    var keepAwake = "off"
    var passed = false

    static let header =
        "machine,cycle,kind,asked,answer_ms,outcome,slept,held_s,lines_while_held,uptime_growth_s,running_after_s,"
        + "clock_synced,stream_offset_s,connected_after_s,dark_wakes,dark_wakes_outside_hold,keep_awake,passed"

    var row: String {
        func value(_ number: Double?) -> String { number.map { String(format: "%.3f", $0) } ?? "" }
        return [
            machine, String(number), kind, asked.formatted(.iso8601), answerMilliseconds.map(String.init) ?? "",
            outcome.replacingOccurrences(of: ",", with: ";"), String(slept), value(heldSeconds),
            String(linesWhileHeld), value(uptimeGrowth), value(runningAfter), String(clockSynced),
            value(streamOffset), value(connectedAfter), String(darkWakes), String(darkWakesOutside), keepAwake,
            String(passed),
        ].joined(separator: ",")
    }
}

let logs = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library/Logs/OSMates")
try? FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
let csv = logs.appending(path: "sleep-cycles-\(Date.now.formatted(.iso8601.year().month().day())).csv")
if !FileManager.default.fileExists(atPath: csv.path) {
    try? Data((Cycle.header + "\n").utf8).write(to: csv)
}
nonisolated(unsafe) var results: [Cycle] = []
nonisolated(unsafe) var running: String?

func record(_ cycle: Cycle) {
    results.append(cycle)
    if let handle = try? FileHandle(forWritingTo: csv) {
        handle.seekToEndOfFile()
        handle.write(Data((cycle.row + "\n").utf8))
        try? handle.close()
    }
    say("cycle \(cycle.number) of \(cycle.machine): \(cycle.passed ? "passed" : "FAILED") \(cycle.row)")
}

func summary() -> String {
    let failed = results.filter { !$0.passed }
    let dark = results.reduce(0) { $0 + $1.darkWakes }
    let outside = results.reduce(0) { $0 + $1.darkWakesOutside }
    let slowest = results.compactMap(\.answerMilliseconds).max() ?? 0
    let offsets = results.compactMap(\.streamOffset).map(abs).max() ?? 0
    return "sleep-cycles: \(results.count) cycles, \(failed.count) failed; answers at most \(slowest) ms; "
        + "stream offset at most \(String(format: "%.3f", offsets)) s; "
        + (dark == 0 ? "no DarkWake recorded" : "\(dark) DarkWakes, \(outside) outside a hold") + "; CSV \(csv.path)"
}

func stopEverything(_ reason: String) -> Never {
    say("stopping: \(reason)")
    if let running {
        _ = run(options.osmates, ["vm", "stop", running], checked: false)
    }
    print(summary())
    run("/usr/bin/pmset", ["displaysleepnow"], checked: false)
    exit(results.allSatisfy(\.passed) && !reason.hasPrefix("a person") ? 0 : 1)
}

// Before anything runs: an idle Mac, no machine running, and no other process keeping the Mac awake.
if !options.injected {
    guard idleTime() >= 600 else { fail("the Mac was used in the last 10 minutes") }
    let listing = assertions()
    let others = listing.split(separator: "\n").filter {
        $0.contains(" PreventSystemSleep named:") && !$0.contains("pid \(getpid())(")
    }
    guard others.isEmpty else { fail("another process keeps the Mac from sleeping: \(others.joined(separator: "; "))") }
}
func busyMachines() -> [String] {
    let listed = (try? JSONSerialization.jsonObject(with: Data(osmates("vm", "list", "--json").utf8))) as? [String: Any]
    return ((listed?["machines"] as? [[String: Any]]) ?? []).compactMap { machine -> String? in
        let status = machine["status"] as? [String: Any]
        let state = status?["state"] as? String
        return state == "running" || state == "paused" || state == "starting" ? status?["name"] as? String : nil
    }
}
do {
    let busy = busyMachines()
    guard busy.isEmpty else { fail("machines run already: \(busy.joined(separator: ", "))") }
}
for machine in options.machines {
    osmates("snapshot", "auto", machine, "--every", "never")
}

let plans =
    options.injected
    ? options.machines.map { _ in MachinePlan() }
    : machinePlans(scheduledWakes().filter { $0 > .now.addingTimeInterval(35) }, machines: options.machines.count)
if !options.injected {
    guard plans.contains(where: { !$0.slots.isEmpty }) else {
        fail("no wake of osmates-sleep-check is scheduled: run sudo scripts/test/schedule-wakes.sh HH:MM first")
    }
    lastUserActivity = Date.now.addingTimeInterval(-idleTime())
}

for (index, machine) in options.machines.enumerated() {
    let plan = plans[index]
    let system = (info(of: machine)["configuration"] as? [String: Any])?["operatingSystem"] as? String ?? "linux"
    let windows = system == "windows"
    osmates("vm", "start", machine, "--no-window", "--wait", "agent")
    running = machine
    let id = status(of: machine)["id"] as? String ?? machine
    let worker = Int32(status(of: machine)["workerProcessIdentifier"] as? Int ?? 0)
    let stream = GuestStream(machine: machine, system: system, osmates: options.osmates)
    Thread.sleep(forTimeInterval: 5)
    var slots = plan.slots

    for number in 1...plan.cycles {
        if !options.injected {
            checkNobodyUsesTheMac()
        }
        var cycle = Cycle(machine: machine, number: number, kind: options.injected ? "injected" : "short")
        if let from = options.keepAwakeFrom, number >= from {
            if number == from {
                osmates("vm", "set", machine, "--keep-awake")
            }
            cycle.keepAwake = "on"
        }
        let before = stream.lines.last
        if options.injected {
            cycle.asked = .now
            run("/usr/bin/defaults", ["write", "com.osmates.OSMates.Worker", "TestHostSleep", "-dict-add", id, "asleep"])
            Thread.sleep(forTimeInterval: 30)
            run("/usr/bin/defaults", ["write", "com.osmates.OSMates.Worker", "TestHostSleep", "-dict-add", id, "awake"])
        } else {
            guard let (slot, sleepAt) = nextSleep(&slots, of: plan, scheduled: scheduledWakes(), now: .now) else {
                say("no slot left for \(machine) after \(number - 1) cycles")
                break
            }
            cycle.kind = plan.kind(of: slot)
            stayAwake(until: sleepAt)
            checkNobodyUsesTheMac()
            cycle.asked = .now
            run("/usr/bin/pmset", ["sleepnow"])
            // The script runs again in the wake; 15 s in, it makes it a full wake.
            while Date.now < slot.addingTimeInterval(1) {
                Thread.sleep(forTimeInterval: 1)
            }
            Thread.sleep(forTimeInterval: 15)
            declareUserActivity()
        }
        let woke = Date.now
        // The worker's release says the full wake came.
        var lines = workerLines(of: machine, since: cycle.asked)
        let released = Date.now.addingTimeInterval(30)
        while lines.releases.isEmpty, Date.now < released {
            Thread.sleep(forTimeInterval: 0.5)
            lines = workerLines(of: machine, since: cycle.asked)
        }
        let answer = lines.answers.first
        cycle.answerMilliseconds = answer?.milliseconds
        cycle.outcome = answer?.outcome ?? "no answer logged"
        let release = lines.releases.first ?? woke
        if let held = answer?.date {
            cycle.heldSeconds = release.timeIntervalSince(held)
            cycle.linesWhileHeld = stream.lines.filter {
                $0.arrived > held.addingTimeInterval(1) && $0.arrived < release
            }.count
        }
        let readied = Date.now.addingTimeInterval(30)
        while (status(of: machine)["state"] as? String) != "running", Date.now < readied {
            Thread.sleep(forTimeInterval: 0.25)
        }
        cycle.runningAfter = (status(of: machine)["state"] as? String) == "running" ? Date.now.timeIntervalSince(release) : nil
        let clocked = Date.now.addingTimeInterval(10)
        while Date.now < clocked {
            if let clock = readiness(of: machine, since: release)?["clock"] as? [String: Any], clock["synced"] != nil {
                cycle.clockSynced = true
            }
            if let last = stream.lines.last, last.arrived > release {
                cycle.streamOffset = last.utc - last.arrived.timeIntervalSince1970
            }
            if cycle.clockSynced, let offset = cycle.streamOffset, abs(offset) < 1 { break }
            Thread.sleep(forTimeInterval: 0.5)
        }
        let connected = Date.now.addingTimeInterval(60)
        while Date.now < connected {
            if (readiness(of: machine, since: release)?["network"] as? [String: Any])?["connected"] != nil {
                cycle.connectedAfter = Date.now.timeIntervalSince(release)
                break
            }
            Thread.sleep(forTimeInterval: 1)
        }
        if let before, let after = stream.lines.first(where: { $0.arrived >= release }) {
            cycle.uptimeGrowth =
                (after.uptime - before.uptime) - (after.arrived.timeIntervalSince(before.arrived) - (cycle.heldSeconds ?? 0))
        }
        if !options.injected {
            let events = powerEvents(since: cycle.asked)
            cycle.slept = events.contains { $0.kind == "Sleep" }
            let darkWakes = events.filter { $0.kind == "DarkWake" }
            cycle.darkWakes = darkWakes.count
            // In whole seconds, as pmset logs them: the release's second runs a second past its stamp.
            let held = wholeSecond(answer?.date ?? cycle.asked)
            let ended = wholeSecond(release).addingTimeInterval(1)
            cycle.darkWakesOutside = darkWakes.filter { $0.date < held || $0.date > ended }.count
        }
        if cycle.keepAwake == "on" {
            cycle.keepAwake = keepsAwake(worker) ? "on, held after the wake" : "on, NOT held after the wake"
        }
        // Numbered from the first without a gap; a stream that printed no line is broken too.
        let numbers = stream.lines.map(\.sequence)
        let unbroken = (numbers.first.map { numbers == Array($0..<$0 + numbers.count) } ?? false) && stream.isRunning
        cycle.passed =
            (cycle.answerMilliseconds ?? .max) < 5000 && cycle.outcome == "held" && cycle.linesWhileHeld == 0
            && (cycle.runningAfter ?? .infinity) <= 10 && cycle.clockSynced && abs(cycle.streamOffset ?? 99) < 1
            && (cycle.connectedAfter ?? .infinity) <= 60 && cycle.darkWakesOutside == 0 && unbroken
            && (options.injected || cycle.slept) && !cycle.keepAwake.contains("NOT")
            && (!windows || (cycle.uptimeGrowth ?? 99) < 1)
        record(cycle)
        if cycle.kind == "calibration", !cycle.passed {
            stopEverything("calibration cycle \(number) did not pass, so the long sleep does not start")
        }
    }
    stream.stop()
    if stream.lines.isEmpty {
        say("\(machine)'s stream printed no line: \(stream.unparsed.debugDescription)")
    }
    let events = osmates("vm", "events", machine)
    if events.contains("stopped answering") || events.contains("is not responding") {
        say("\(machine)'s events say its agent stopped answering or its guest did not respond")
    }
    osmates("vm", "stop", machine)
    let stopped = Date.now.addingTimeInterval(180)
    while (status(of: machine)["state"] as? String) != "stopped", Date.now < stopped {
        Thread.sleep(forTimeInterval: 1)
    }
    running = nil
    if keepsAwake(worker) {
        say("an OSMates assertion is left for worker \(worker)")
    }
}
print(summary())
run("/usr/bin/pmset", ["displaysleepnow"], checked: false)
exit(results.allSatisfy(\.passed) ? 0 : 1)
