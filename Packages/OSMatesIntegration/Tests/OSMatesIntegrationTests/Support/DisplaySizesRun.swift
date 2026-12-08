import CoreGraphics
import Foundation
import OSMatesDomain
import OSMatesIntegrationSupport

// The display check of the release soak's displays phase (ADR-0245): one machine at a time with its window on the Mac's
// screen, at scale 1 and 2, `vm resize` to a size off the standard list and then the display gone and back through a
// stop and a start, each read as numbers and judged by DisplaySizeCheck.
final class DisplaySizesRun {
    typealias Check = DisplaySizeCheck

    let environment: IntegrationEnvironment
    private(set) var pairs: [Check.Pair] = []
    private(set) var findings: [ReleaseSoakPlan.Finding] = []
    private(set) var notes: [String] = []

    // The catalog's Xfce desktop, which the soak makes on each engine (ADR-0136).
    static let image = "debian-13-desktop"
    static let account = "osmates"
    static let password = "osmates-desktop"
    static let windowScaleKey = "TestWindowScale"
    static let worker = "com.osmates.OSMates.Worker"

    init(environment: IntegrationEnvironment) {
        self.environment = environment
    }

    // The smallest of the Mac's screens in points, so that a step's window fits whichever it opens on.
    static var screen: (width: Double, height: Double) {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &displays, &count)
        let sizes = displays.prefix(Int(count)).map { CGDisplayBounds($0).size }
        let smallest = sizes.min { $0.width * $0.height < $1.width * $1.height } ?? CGSize(width: 1440, height: 900)
        return (smallest.width, smallest.height)
    }

    // A Linux desktop from the catalog on `engine`, stopped; the caller deletes it.
    func makesADesktop(_ name: String, on engine: VirtualMachineEngineKind) throws {
        let started = ContinuousClock.now
        try IntegrationEnvironment.run(
            environment.cli,
            [
                "vm", "create", name, "--image", Self.image, "--engine", engine.rawValue, "--user", Self.account,
                "--password-stdin",
            ], input: Self.password + "\n", timeout: .seconds(2700))
        let seconds = (ContinuousClock.now - started).components.seconds
        notes.append("made \(name) from \(Self.image) on \(engine.rawValue) in \(seconds) s")
    }

    // Each scale's resize and display change on a machine that may run; it ends stopped, at the display it had when it
    // was not the run's own. A step that cannot go on is a finding of its machine, and the next machine still runs.
    func checks(_ machine: Check.Machine, named name: String, restoring: Bool) async {
        do {
            try await stops(name)
            let before = try environment.info(of: name).configuration?.display
            try await starts(machine, name)
            for scale in DisplaySpec.scales {
                let asked = Check.size(scale: scale, screen: Self.screen, machine: machine)
                try resizes(name, to: asked, scale: scale)
                try await judges(machine, name, step: .resize, scale: scale, asked: asked)
                try await stops(name)
                try await starts(machine, name)
                try await judges(machine, name, step: .displayChange, scale: scale, asked: asked)
            }
            if restoring, let before {
                try resizes(name, to: Check.Size(before), scale: before.scale)
            }
            try await stops(name)
        } catch {
            findings.append(ReleaseSoakPlan.Finding(.displaySize, "\(machine): the check of \(name) stopped: \(error)"))
            _ = try? await stops(name)
        }
    }

    // A Debug worker's fault for one machine, which the display check must fail on (ADR-0245).
    func feignsTheWindowScale(_ scale: Int?, of name: String) throws {
        let id = try environment.info(of: name).status.id.description
        if let scale {
            try environment.run(
                URL(filePath: "/usr/bin/defaults"), "write", Self.worker, Self.windowScaleKey, "-dict-add", id, "-int",
                String(scale))
        } else {
            environment.deleteDefault(Self.worker, Self.windowScaleKey)
        }
    }

    private func stops(_ name: String) async throws {
        guard let state = try environment.virtualMachines().first(where: { $0.name == name })?.state, !state.isFinal
        else { return }
        try await environment.stopsAndWaits(name)
    }

    // With its window, and its desktop up: Windows signed in, so that its agent sets the mode; X11 in its session.
    private func starts(_ machine: Check.Machine, _ name: String) async throws {
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent", timeout: .seconds(600))
        switch machine.system {
        case .windows:
            let windows = WindowsRun(environment: environment, mode: .machine, iso: nil, inputs: nil, name: name)
            try await windows.showsTheDesktop(within: .seconds(600))
        default:
            guard
                try await environment.eventually(
                    timeout: .seconds(120), every: .seconds(2),
                    {
                        (try? xrandr(name)) != nil
                    })
            else { throw UnmetNeed(description: "\(name)'s X11 session did not answer xrandr within 120 s") }
        }
    }

    private func resizes(_ name: String, to size: Check.Size, scale: Int) throws {
        let json = try environment.run(
            environment.cli, "vm", "resize", name, "\(size.width)x\(size.height)", "--scale", String(scale), "--json")
        let result = try PublishedJSON.decoder().decode(DisplayResizeResult.self, from: Data(json.utf8))
        if result.outcome != .shown {
            notes.append("\(name) at \(size) scale \(scale): \(result.verification.description)")
        }
    }

    private func judges(
        _ machine: Check.Machine, _ name: String, step: Check.Step, scale: Int, asked: Check.Size
    ) async throws {
        let window = try await settles(name, at: asked)
        var sizes: [Check.Source: Check.Size] = [:]
        let info = try environment.info(of: name)
        sizes[.info] = info.display.map { Check.Size(width: $0.width, height: $0.height) }
        sizes[.configuration] = info.configuration?.display.map { Check.Size($0) }
        sizes[.guest] = try? guestMode(machine, name)
        if machine.sources.contains(.preferredMode) {
            sizes[.preferredMode] = try? preferredMode(name)
        }
        let judged = Check.judge(
            Check.Reading(
                machine: machine, step: step, scale: scale, asked: asked, window: window, sizes: sizes))
        pairs += judged.pairs
        findings += judged.findings
        let shown = judged.pairs.map { "\($0.source.rawValue) \($0.actual?.description ?? "unread")" }
        print(
            "Display sizes \(machine) scale \(scale) \(step): window \(window.map(\.description) ?? "unlogged"); "
                + shown.joined(separator: ", ") + (judged.findings.isEmpty ? "; passed" : "; failed"))
    }

    // The window's last line once it shows `asked` and nothing changed for 2 s, or the last line after 60 s: Windows
    // takes the size again at its sign-in.
    private func settles(_ name: String, at asked: Check.Size) async throws -> DisplayWindowReading? {
        var last: DisplayWindowReading?
        var since = ContinuousClock.now
        _ = try await environment.eventually(timeout: .seconds(60), every: .milliseconds(500)) {
            let read = try windowReading(name)
            if read != last {
                (last, since) = (read, .now)
            }
            return last.map { Check.Size($0.shown) == asked } == true && ContinuousClock.now - since >= .seconds(2)
        }
        return last
    }

    private func windowReading(_ name: String) throws -> DisplayWindowReading? {
        try environment.run(environment.cli, "vm", "logs", name, "--source", "worker").split(separator: "\n")
            .compactMap { DisplayWindowReading(line: $0) }.last { $0.display == 0 }
    }

    // Windows' mode as its virtio GPU's video controller has it; X11's screen.
    private func guestMode(_ machine: Check.Machine, _ name: String) throws -> Check.Size? {
        guard machine.system == .windows else { return try xrandr(name) }
        let output = try environment.guestOutput(
            name, "powershell.exe", "-NoProfile", "-Command",
            "$c=Get-CimInstance Win32_VideoController | ? { $_.PNPDeviceID -like 'PCI\\VEN_1AF4&DEV_1050*' } | "
                + "Select-Object -First 1; \"$($c.CurrentHorizontalResolution)x$($c.CurrentVerticalResolution)\"")
        return Self.size(in: output, pattern: /(\d+)x(\d+)/)
    }

    private func xrandr(_ name: String) throws -> Check.Size? {
        let output = try environment.guestOutput(name, options: ["--desktop"], "sh", "-c", "xrandr --current | head -1")
        return Self.size(in: output, pattern: /current (\d+) x (\d+)/)
    }

    // The first mode the connected connector lists, which DRM puts first when the EDID prefers it.
    private func preferredMode(_ name: String) throws -> Check.Size? {
        let output = try environment.guestOutput(
            name, "sh", "-c",
            "for c in /sys/class/drm/card*-*; do if [ \"$(cat \"$c/status\" 2>/dev/null)\" = connected ]; then "
                + "head -1 \"$c/modes\"; break; fi; done")
        return Self.size(in: output, pattern: /(\d+)x(\d+)/)
    }

    static func size(in output: String, pattern: Regex<(Substring, Substring, Substring)>) -> Check.Size? {
        guard let match = output.firstMatch(of: pattern), let width = Int(match.output.1),
            let height = Int(match.output.2)
        else { return nil }
        return Check.Size(width: width, height: height)
    }
}
