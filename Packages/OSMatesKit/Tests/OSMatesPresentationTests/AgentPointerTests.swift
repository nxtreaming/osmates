import CoreGraphics
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import Testing

// How the agent's pointer moves, where it points, and the window's rules while an agent drives (ADR-0085).
@Suite struct AgentPointerMotionTests {
    let click = AgentPointerCue(point: DisplayPoint(x: 1, y: 1), kind: .press(.left, count: 1), width: 10, height: 10)

    func cue(_ kind: AgentPointerCue.Kind, animated: Bool = true) -> AgentPointerCue {
        AgentPointerCue(point: DisplayPoint(x: 1, y: 1), kind: kind, width: 10, height: 10, animated: animated)
    }

    func motion(
        _ distance: Double?, reduceMotion: Bool = false, onScreen: Bool = true, animated: Bool = true
    ) -> AgentPointerMotion.Motion {
        AgentPointerMotion.motion(
            distance: distance, reduceMotion: reduceMotion, onScreen: onScreen, animated: animated)
    }

    @Test func noGlideUnderTwoPoints() {
        #expect(motion(1.9) == .jump)
    }

    @Test func glideGrowsWithDistanceWithinItsBounds() {
        #expect(motion(200) == .glide(.milliseconds(220)))
        #expect(motion(2000) == .glide(.milliseconds(400)))
        #expect(motion(2) == .glide(.milliseconds(121)))
    }

    @Test func thePointerFadesInWhereItFirstShows() {
        #expect(motion(nil) == .fade(.milliseconds(100)))
    }

    @Test func restsBeforeAPressOnly() {
        for kind: AgentPointerCue.Kind in [
            .press(.left, count: 1), .drag(path: []), .element(ElementBox(x: 0, y: 0, width: 4, height: 4)),
        ] {
            #expect(AgentPointerMotion.rest(for: cue(kind), onScreen: true) == .milliseconds(150))
        }
        for kind: AgentPointerCue.Kind in [.move, .release(.left), .scroll] {
            #expect(AgentPointerMotion.rest(for: cue(kind), onScreen: true) == .zero)
        }
    }

    @Test func reduceMotionFadesAndStillRests() {
        #expect(motion(500, reduceMotion: true) == .fade(.milliseconds(100)))
        #expect(AgentPointerMotion.rest(for: click, onScreen: true) == .milliseconds(150))
    }

    @Test func nothingWaitsOffScreenOrOnceTheBudgetIsSpent() {
        #expect(motion(500, onScreen: false) == .jump)
        #expect(motion(nil, onScreen: false) == .jump)
        #expect(motion(500, animated: false) == .jump)
        #expect(motion(500, reduceMotion: true, animated: false) == .jump)
        #expect(AgentPointerMotion.rest(for: click, onScreen: false) == .zero)
        #expect(AgentPointerMotion.rest(for: cue(.press(.left, count: 1), animated: false), onScreen: true) == .zero)
    }
}

@Suite struct AgentPointerCueTests {
    @Test func everyPointerActionHasACueAndKeysHaveNone() {
        let point = DisplayPoint(x: 5, y: 6)
        #expect(
            AgentPointerCue(action: .click(at: point, button: .right, count: 2, modifiers: []), width: 9, height: 9)?
                .kind == .press(.right, count: 2))
        #expect(AgentPointerCue(action: .buttonUp(.left, at: point), width: 9, height: 9)?.kind == .release(.left))
        #expect(
            AgentPointerCue(action: .drag(path: [point, point], button: .left, modifiers: []), width: 9, height: 9)?
                .kind == .drag(path: [point, point]))
        #expect(AgentPointerCue(action: .type("a"), width: 9, height: 9) == nil)
        #expect(AgentPointerCue(action: .paste("a"), width: 9, height: 9) == nil)
    }

    // A box the guest reported is clamped to the display, and one wholly off it shows nothing.
    @Test func anElementsBoxIsClampedToTheDisplay() {
        let cue = AgentPointerCue(element: ElementBox(x: -10, y: 90, width: 30, height: 30), width: 100, height: 100)
        #expect(cue?.kind == .element(ElementBox(x: 0, y: 90, width: 20, height: 10)))
        #expect(cue?.point == DisplayPoint(x: 10, y: 95))
        #expect(AgentPointerCue(element: ElementBox(x: 200, y: 0, width: 5, height: 5), width: 100, height: 100) == nil)
    }
}

extension DisplayLayoutTests {
    // Pixels (0, 0) and (width-1, height-1) of a letterboxed display land at their pixels' centres, y up.
    @Test(arguments: [CGFloat(1), 2]) func placesAGuestPixelOnTheView(scale: CGFloat) {
        let bounds = CGRect(x: 0, y: 0, width: 1280, height: 800)
        let frame = DisplayLayout.frame(width: 1024, height: 768, in: bounds, backingScale: scale)
        let pixel = frame.width / 1024

        let first = DisplayLayout.point(
            ofPixel: DisplayPoint(x: 0, y: 0), width: 1024, height: 768, in: bounds, backingScale: scale)
        let last = DisplayLayout.point(
            ofPixel: DisplayPoint(x: 1023, y: 767), width: 1024, height: 768, in: bounds, backingScale: scale)

        #expect(abs(first.x - (frame.minX + pixel / 2)) < 0.001)
        #expect(abs(first.y - (frame.maxY - pixel / 2)) < 0.001)
        #expect(abs(last.x - (frame.maxX - pixel / 2)) < 0.001)
        #expect(abs(last.y - (frame.minY + pixel / 2)) < 0.001)
    }
}

extension CaptureStateTests {
    @Test func noCaptureAnnouncementWhileWatching() {
        var state = CaptureState()
        _ = state.machineChanged(takesInput: true)
        #expect(state.watchingBegan() == .none)

        #expect(state.keyChanged(windowIsKey: true) == .none)
        #expect(state.focusChanged(displayHasFocus: true) == .captured(announces: false))
        _ = state.personReleases()
        #expect(state.watchingEnded() == .none)
        #expect(state.focusChanged(displayHasFocus: true) == .captured(announces: true), "due after the takeover")
    }
}

extension MachineCommandsTests {
    static let lease = MachineLease(
        machine: VirtualMachineID(),
        holder: LeaseHolder(
            session: .process(MachineOwner(processIdentifier: 500, startedAt: Date(timeIntervalSince1970: 100))),
            clientKey: "claude", name: "claude-code", displayName: "“claude-code” by Anthropic PBC"),
        acquiredAt: Date(timeIntervalSince1970: 2_000_000_000))

    func commands(control lease: MachineLease?) -> MachineCommands {
        MachineCommands(MachineReport(state: .running, control: lease.map { ControlState($0) }), traits: windows)
    }

    @Test func commandsFollowTheControlState() {
        let driving = commands(control: Self.lease)
        #expect(driving.canTakeControl && !driving.canResumeAgent && driving.canEndAgentSession && driving.agentDrives)
        var lease = Self.lease
        lease.pausedSince = .now
        let paused = commands(control: lease)
        #expect(!paused.canTakeControl && paused.canResumeAgent && paused.canEndAgentSession && !paused.agentDrives)
        let none = commands(control: nil)
        #expect(!none.canTakeControl && !none.canResumeAgent && !none.canEndAgentSession && !none.agentDrives)
    }
}
