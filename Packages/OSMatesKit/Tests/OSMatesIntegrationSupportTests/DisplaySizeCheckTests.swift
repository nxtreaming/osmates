import Foundation
import OSMatesDomain
import OSMatesIntegrationSupport
import Testing

// The displays phase's comparison of each source's size with the window's points times the scale, apart from any
// machine (ADR-0245).
struct DisplaySizeCheckTests {
    typealias Check = DisplaySizeCheck

    static func reading(
        _ machine: Check.Machine = .linuxEngine, step: Check.Step = .resize, scale: Int, asked: Check.Size,
        window: (width: Double, height: Double)?, shownScale: Int? = nil, sizes: [Check.Source: Check.Size]? = nil
    ) -> Check.Reading {
        let all = Dictionary(uniqueKeysWithValues: Check.Source.allCases.map { ($0, asked) })
        return Check.Reading(
            machine: machine, step: step, scale: scale, asked: asked,
            window: window.map {
                DisplayWindowReading(
                    display: 0, width: $0.width, height: $0.height, screenScale: 2,
                    shown: DisplaySpec(width: asked.width, height: asked.height, scale: shownScale ?? scale))
            }, sizes: sizes ?? all)
    }

    @Test func aWindowAtTheGuestsSizeTimesTheScalePasses() {
        for (scale, window) in [(1, (1432.0, 888.0)), (2, (716.0, 444.0))] {
            let judged = Check.judge(
                Self.reading(scale: scale, asked: Check.Size(width: 1432, height: 888), window: window))
            #expect(judged.findings.isEmpty, "\(judged.findings)")
            #expect(judged.pairs.map(\.source) == Check.Source.allCases)
            #expect(judged.pairs.allSatisfy { $0.matches && $0.expected == Check.Size(width: 1432, height: 888) })
        }
    }

    // Window sizes are whole points of a Retina backing store, so half a point at scale 2 is a pixel.
    @Test func halfAPointAtScaleTwoIsAPixel() {
        let judged = Check.judge(
            Self.reading(scale: 2, asked: Check.Size(width: 2264, height: 1497), window: (1132, 748.5)))
        #expect(judged.findings.isEmpty, "\(judged.findings)")
        #expect(judged.pairs.first?.expected == Check.Size(width: 2264, height: 1497))
    }

    // The deliberate fault of a Debug worker: the window gives a scale 2 display one pixel a point, twice its size.
    @Test func aWindowAtTheWrongScaleFailsEverySource() {
        let judged = Check.judge(
            Self.reading(.windowsEngine, scale: 2, asked: Check.Size(width: 2264, height: 1496), window: (2264, 1496)))
        #expect(judged.pairs.count == 4, "Windows has no preferred mode")
        #expect(judged.pairs.allSatisfy { !$0.matches && $0.expected == Check.Size(width: 4528, height: 2992) })
        #expect(judged.findings.count == 5, "\(judged.findings)")
        #expect(judged.findings.allSatisfy { $0.check == .displaySize })
        #expect(
            judged.findings.first?.detail
                == "windows-engine at scale 2 after vm resize: the window of 2264 x 1496 points makes 4528 x 2992 "
                + "where 2264 x 1496 was asked")
        #expect(
            judged.findings.contains {
                $0.detail.hasSuffix(
                    "the guest uses 2264 x 1496 where the window of 2264 x 1496 points makes 4528 x 2992")
            })
    }

    @Test func aGuestThatRoundsIsNamedAtAStandardResolution() {
        var sizes = Dictionary(
            uniqueKeysWithValues: Check.Source.allCases.map { ($0, Check.Size(width: 1432, height: 888)) })
        sizes[.guest] = Check.Size(width: 1440, height: 900)
        let judged = Check.judge(
            Self.reading(
                step: .displayChange, scale: 1, asked: Check.Size(width: 1432, height: 888), window: (1432, 888),
                sizes: sizes))
        #expect(
            judged.findings.map(\.detail) == [
                "linux-engine at scale 1 after a display change: the guest uses 1440 x 900, a standard resolution, "
                    + "where the window of 1432 x 888 points makes 1432 x 888"
            ])
        #expect(judged.pairs.filter { !$0.matches }.map(\.source) == [.guest])
    }

    @Test func whatWasNotReadFails() {
        let asked = Check.Size(width: 1432, height: 888)
        let unlogged = Check.judge(Self.reading(scale: 1, asked: asked, window: nil))
        #expect(
            unlogged.findings.map(\.detail).first
                == "linux-engine at scale 1 after vm resize: the worker logged no window for the display")
        #expect(unlogged.findings.count == 1)
        #expect(unlogged.pairs.allSatisfy { !$0.matches && $0.expected == nil })

        var sizes = Dictionary(uniqueKeysWithValues: Check.Source.allCases.map { ($0, asked) })
        sizes[.preferredMode] = nil
        let unread = Check.judge(Self.reading(scale: 1, asked: asked, window: (1432, 888), sizes: sizes))
        #expect(
            unread.findings.map(\.detail) == [
                "linux-engine at scale 1 after vm resize: preferred-mode could not be read"
            ])
    }

    @Test func aWindowShowingAnotherScaleFails() {
        let judged = Check.judge(
            Self.reading(scale: 2, asked: Check.Size(width: 1432, height: 888), window: (716, 444), shownScale: 1))
        #expect(
            judged.findings.map(\.detail) == [
                "linux-engine at scale 2 after vm resize: the window shows its display at scale 1"
            ])
    }

    @Test func eachMachineHasItsEngineAndSystem() {
        #expect(Check.Machine(engine: .hypervisor, system: .windows) == .windowsEngine)
        #expect(Check.Machine(engine: .hypervisor, system: .linux) == .linuxEngine)
        #expect(Check.Machine(engine: .virtualization, system: .linux) == .linuxVirtualization)
        #expect(Check.Machine(engine: .virtualization, system: .macOS) == nil)
        #expect(Check.Machine(engine: .virtualization, system: .windows) == nil)
        for machine in Check.Machine.allCases {
            #expect(Check.Machine(engine: machine.engine, system: machine.system) == machine)
        }
    }

    // 70% of the screen in points at scale 1 and 60% at scale 2, times the scale, within the rule and off the standard
    // list.
    @Test func picksASizeOffTheStandardListThatTheScreenHolds() {
        #expect(
            Check.size(scale: 1, screen: (2058, 1286), machine: .linuxEngine) == Check.Size(width: 1432, height: 900))
        #expect(
            Check.size(scale: 2, screen: (2058, 1286), machine: .linuxEngine) == Check.Size(width: 2464, height: 1542))
        #expect(
            Check.size(scale: 2, screen: (2400, 1500), machine: .linuxEngine) == Check.Size(width: 2872, height: 1800))
        // Windows takes at least 1024 x 720 points.
        #expect(
            Check.size(scale: 2, screen: (1470, 956), machine: .windowsEngine) == Check.Size(width: 2208, height: 1440))
        for machine in Check.Machine.allCases {
            for scale in DisplaySpec.scales {
                for screen in [(1470.0, 956.0), (1728, 1117), (2560, 1440), (3008, 1692)] {
                    let size = Check.size(scale: scale, screen: screen, machine: machine)
                    #expect(!Check.isStandard(size), "\(size)")
                    #expect(
                        DisplaySpec.limits(engine: machine.engine, system: machine.system, scale: scale)
                            .contains(width: size.width, height: size.height), "\(machine) \(size)")
                    #expect(
                        Double(size.width) / Double(scale) <= screen.0 * 0.8
                            && Double(size.height) / Double(scale) <= screen.1 * 0.8, "\(machine) \(size)")
                }
            }
        }
    }
}
