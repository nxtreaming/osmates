import AppKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import Testing

@testable import OSMatesInterface

// The machine window's title bar, state page, accessory, toolbar and Dock tile (ADR-0048, ADR-0009).
@Suite struct MachineWindowSubtitleTests {
    static let lease = MachineLease(
        machine: VirtualMachineID(),
        holder: LeaseHolder(
            session: .process(MachineOwner(processIdentifier: 500, startedAt: Date(timeIntervalSince1970: 100))),
            clientKey: "claude", name: "claude-code", displayName: "“claude-code” by Anthropic PBC"),
        acquiredAt: Date(timeIntervalSince1970: 2_000_000_000))

    func subtitle(
        _ report: MachineReport, network: Bool = true, capture: CaptureState.Cue? = nil, chord: Bool = true,
        transfer: String? = nil
    ) -> String {
        MachineWindowWords.subtitle(
            report, showsNetwork: network, capture: capture, releasesWithChord: chord, transfer: transfer)
    }

    @Test func aMachineThatSimplyRunsHasNone() {
        #expect(subtitle(MachineReport(state: .running)) == "")
    }

    // Full screen keeps it on screen while the machine holds the keyboard.
    @Test func saysHowToReleaseWhileTheKeyboardIsHeldOverAnyStatus() {
        let offline = MachineReport(state: .running, network: .off)
        #expect(subtitle(offline) == "No Network")
        #expect(subtitle(offline, capture: .keyboard) == "Press ⌃⌥ to release the keyboard")
        #expect(
            subtitle(MachineReport(state: .running), capture: .pointer)
                == "Keep the mouse still and press ⌃⌥ to release the pointer and keyboard")
    }

    // VoiceOver keeps Control-Option for itself.
    @Test func namesTheMenuWhileVoiceOverRuns() {
        #expect(
            subtitle(MachineReport(state: .running), capture: .keyboard, chord: false)
                == "Choose I/O > Release Keyboard to release the keyboard")
        #expect(
            subtitle(MachineReport(state: .running), capture: .pointer, chord: false)
                == "Choose I/O > Release Pointer to release the pointer")
    }

    @Test func theStatusComesBeforeTheAgentAndTheAgentBeforeClickToType() {
        let paused = MachineReport(state: .paused, pauseReason: .volumeFull(path: "/Volumes/Data"))
        #expect(subtitle(paused, capture: .clickToType) == "Paused: the Mac’s disk is full")
        let driven = MachineReport(state: .running, control: ControlState(Self.lease))
        #expect(subtitle(driven, capture: .clickToType) == "claude-code is using it")
        #expect(subtitle(MachineReport(state: .running), capture: .clickToType) == "Click to type")
        #expect(subtitle(MachineReport(state: .stopped)) == "Stopped")
    }

    @Test func theNetworkShowsOnlyWithTheModelsNotice() {
        #expect(subtitle(MachineReport(state: .running, network: .off), network: false) == "")
    }

    // A copy is never hidden behind the status.
    @Test func aCopyJoinsAsASecondClause() {
        let snapshot = MachineReport(state: .running, isTakingSnapshot: true)
        #expect(
            subtitle(snapshot, transfer: "Copying to the guest 40%") == "Taking Snapshot, Copying to the guest 40%")
        #expect(
            subtitle(MachineReport(state: .running), transfer: "Copying from the guest") == "Copying from the guest")
    }

    @Test func theAnnouncementAndTheHelpTagSayWhatStaysWithTheMac() {
        #expect(
            MachineWindowWords.announcement(.keyboard, releasesWithChord: true, staysWithMac: .systemShortcuts)
                == "Press ⌃⌥ to release the keyboard. ⌘Tab, ⌘Space and Mission Control stay with the Mac. "
                + "I/O > Keyboard Shortcuts > Allow System Shortcuts…")
        #expect(
            MachineWindowWords.announcement(.keyboard, releasesWithChord: true, staysWithMac: .nothing)
                == "Press ⌃⌥ to release the keyboard")
        #expect(
            MachineWindowWords.captureHelp(releasesWithChord: false, staysWithMac: .nothing)
                == "Capture or release the keyboard. Choose I/O > Release Keyboard to release it.")
    }

    @Test func theDisplaysHelpFollowsVoiceOver() {
        let chord = MachineWindowWords.displayHelp(releasesWithChord: true, offersCapturePointer: false)
        let menu = MachineWindowWords.displayHelp(releasesWithChord: false, offersCapturePointer: true)
        #expect(chord.contains("Press Control-Option to release the keyboard."))
        #expect(!menu.contains("Control-Option"))
        #expect(menu.contains("Choose I/O > Release Keyboard to release the keyboard."))
        #expect(menu.hasSuffix("Choose I/O > Capture Pointer (⌃⌘P) for games that read the mouse."))
    }
}

@Suite struct MachineStatePageTests {
    static let library = MachineTraits(engine: .virtualization, system: .linux, origin: .library(isEphemeral: false))

    func page(
        _ report: MachineReport, traits: MachineTraits = library, isStarting: Bool = false, wait: StartWait? = nil
    ) -> MachineStatePage.Content? {
        MachineStatePage.Content(report, traits: traits, machine: "ubuntu", isStarting: isStarting, wait: wait)
    }

    @Test func noPageWhileTheMachineStartsRunsOrShutsDown() {
        for state in [VirtualMachineState.starting, .running, .stopping] {
            #expect(page(MachineReport(state: state)) == nil)
        }
    }

    @Test func thePersonsPauseHasResume() throws {
        let paused = try #require(page(MachineReport(state: .paused, pauseReason: .person)))
        #expect(paused.title == "Paused")
        #expect(paused.symbol == "pause.circle")
        #expect(paused.description == nil)
        #expect(paused.action == .resume)
    }

    // The host's hold says why and what it waits for, and leaves Resume out (ADR-0073).
    @Test func aFullDiskSaysWhyWithoutResume() throws {
        let full = try #require(page(MachineReport(state: .paused, pauseReason: .volumeFull(path: "/Volumes/Data"))))
        #expect(
            full.description
                == "The Mac’s disk is full. It continues by itself once the Mac’s disk has room. Force Stop is in the Machine menu."
        )
        #expect(full.action == nil)
    }

    // The person may lift the Mac's sleep (ADR-0109).
    @Test func theMacsSleepHasResume() throws {
        let asleep = try #require(page(MachineReport(state: .paused, pauseReason: .hostAsleep)))
        #expect(asleep.description == "The Mac is asleep. It continues by itself once the Mac is awake.")
        #expect(asleep.action == .resume)
    }

    @Test func aStoppedLibraryMachineStartsAgain() throws {
        let stopped = try #require(page(MachineReport(state: .stopped)))
        #expect(stopped.title == "“ubuntu” Is Stopped")
        #expect(stopped.symbol == "stop.circle")
        #expect(stopped.action == .start)
        let specFile = MachineTraits(engine: .virtualization, system: .linux, origin: .specFile)
        #expect(page(MachineReport(state: .stopped), traits: specFile)?.action == .start)
    }

    // osmatesd deleted a stopped throwaway clone; an unknown origin keeps no Start until osmatesd says (ADR-0048).
    @Test func noStartWithoutAMachineToStart() {
        let temporary = MachineTraits(engine: .virtualization, system: .linux, origin: .library(isEphemeral: true))
        #expect(page(MachineReport(state: .stopped), traits: temporary)?.action == nil)
        let unknown = MachineTraits(engine: .virtualization, system: .linux)
        #expect(page(MachineReport(state: .stopped), traits: unknown)?.action == nil)
    }

    @Test func aFailureSaysWhy() throws {
        let failed = try #require(
            page(MachineReport(state: .failed, detail: "The guest stopped: its kernel panicked.")))
        #expect(failed.title == "Failed")
        #expect(failed.description == "The guest stopped: its kernel panicked.")
        #expect(failed.action == .start)
    }

    @Test func aSuspendedMachineResumes() throws {
        let suspended = try #require(page(MachineReport(state: .suspended)))
        #expect(suspended.title == "“ubuntu” Is Suspended")
        #expect(suspended.symbol == "moon.zzz")
        #expect(suspended.action == .resume)
    }

    // Start stays, disabled, while it waits; a macOS start in line says why, with Cancel Start in its place (ADR-0104).
    @Test func aStartInFlightAndAWaitInLine() throws {
        let starting = try #require(page(MachineReport(state: .stopped), isStarting: true))
        #expect(starting.action == .start)
        #expect(starting.isStarting)
        let wait = StartWait(running: ["sequoia", "tahoe"], place: 1)
        let waiting = try #require(page(MachineReport(state: .stopped), isStarting: true, wait: wait))
        #expect(waiting.wait == "\(wait.description).")
    }

    // Without sizingOptions the hosting view shrank the window to the page.
    @MainActor
    @Test(.timeLimit(.minutes(1))) func theWindowKeepsItsFrameAndSubtitle() async throws {
        let content = try #require(page(MachineReport(state: .paused, pauseReason: .person)))
        let view = MachineStatePage.hostingView(MachineStatePage(content) { _ in })
        #expect(view.sizingOptions.isEmpty)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 620), styleMask: [.titled, .resizable],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.title = "ubuntu"
        window.subtitle = "Paused"
        window.contentView = view
        for _ in 0..<3 {
            window.layoutIfNeeded()
            await Task.yield()
        }
        #expect(window.contentRect(forFrameRect: window.frame).size == NSSize(width: 900, height: 620))
        #expect(window.subtitle == "Paused", "the window keeps its subtitle")
        #expect(!window.isVisible)
    }
}

@MainActor
@Suite(.timeLimit(.minutes(1))) struct MachineWindowChromeViewsTests {
    // A window that is never ordered on screen, at `width` points.
    func window(width: CGFloat) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: width, height: 400),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    // The smallest windows the sizing rules give a machine: 320 points for Linux, 160 for macOS on a Retina screen.
    nonisolated static let smallest: [CGSize] = [
        DisplayWindowSizing(display: DisplaySpec(width: 1024, height: 768), engine: .virtualization, system: .linux),
        DisplayWindowSizing(
            display: DisplaySpec(width: 1920, height: 1200, scale: 2), engine: .virtualization, system: .macOS,
            screenScale: 2),
    ].map { CGSize(width: $0.minimumContentSize.width, height: $0.minimumContentSize.height) }

    static let driving = ControlState(MachineWindowSubtitleTests.lease, recorded: true)
    static var paused: ControlState {
        var lease = MachineWindowSubtitleTests.lease
        lease.pausedSince = Date(timeIntervalSince1970: 2_000_000_100)
        return ControlState(lease, canUndo: true)
    }

    func pausedLease(width: CGFloat) -> (NSWindow, ControlAccessory) {
        accessory(Self.paused, width: width)
    }

    func accessory(_ control: ControlState, width: CGFloat) -> (NSWindow, ControlAccessory) {
        let window = window(width: width)
        let accessory = ControlAccessory(target: window)
        accessory.show(control)
        window.addTitlebarAccessoryViewController(accessory)
        for _ in 0..<4 {
            window.layoutIfNeeded()
            accessory.view.layoutSubtreeIfNeeded()
        }
        return (window, accessory)
    }

    func shownButtons(_ accessory: ControlAccessory) -> [NSButton] {
        accessory.view.subviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
    }

    @Test func theViewedAccessorySaysWhoViews() throws {
        let window = window(width: 700)
        defer { window.close() }
        let accessory = ViewedAccessory()
        accessory.show(["Studio", "iPhone"])
        window.addTitlebarAccessoryViewController(accessory)
        window.layoutIfNeeded()
        let label = try #require(accessory.view.subviews.compactMap { $0 as? NSTextField }.first)
        #expect(label.stringValue == "Viewed from “Studio” and “iPhone”")
        #expect(accessory.view.accessibilityLabel() == label.stringValue)
        #expect(accessory.view.subviews.contains { ($0 as? NSImageView)?.image != nil })
        #expect(accessory.layoutAttribute == .bottom && accessory.view.frame.height >= label.fittingSize.height)
        accessory.show(["iPhone"])
        #expect(label.stringValue == "Viewed from “iPhone”" && accessory.viewers == ["iPhone"])
    }

    // Wide, the paused lease offers its three buttons beside the sentence.
    @Test func thePausedLeaseOffersItsButtons() {
        let (window, accessory) = pausedLease(width: 900)
        defer { window.close() }
        #expect(shownButtons(accessory).map(\.title) == ["Resume Agent", "End Agent Session", "Undo Agent Session…"])
    }

    // At 600 points the sentence wraps whole and the buttons that do not fit stay in the Machine menu, Resume Agent
    // first to stay; none is cut.
    @Test func aNarrowPausedLeaseNeverTruncatesItsSentence() throws {
        let (window, accessory) = pausedLease(width: 600)
        defer { window.close() }
        let buttons = shownButtons(accessory)
        #expect(buttons.first?.title == "Resume Agent")
        #expect(!buttons.map(\.title).contains("Undo Agent Session…"))
        for button in buttons {
            #expect(button.frame.width + 0.5 >= button.intrinsicContentSize.width, "\(button.title)")
            #expect(button.frame.maxX <= accessory.view.bounds.maxX + 0.5, "\(button.title)")
        }
        let headline = try #require(
            accessory.view.subviews.compactMap { $0 as? NSTextField }.first { $0.stringValue.hasPrefix("You have") })
        let needed = try #require(headline.cell).cellSize(
            forBounds: NSRect(x: 0, y: 0, width: headline.frame.width, height: .greatestFiniteMagnitude))
        #expect(headline.frame.height + 0.5 >= needed.height, "the whole sentence shows")
        #expect(headline.frame.width >= 150)
        #expect(accessory.fullScreenMinHeight >= accessory.view.fittingSize.height - 0.5)
    }

    // The sentence shows whole within the row the title bar gives, and no button is cut: Recorded keeps its symbol,
    // and Take Control or Resume Agent stays while the sentence has room beside it, else the Machine menu has it.
    @Test(arguments: smallest.map(\.width))
    func theNarrowestWindowsKeepTheSentenceWholeAndCutNoButton(width: CGFloat) throws {
        for control in [Self.driving, Self.paused] {
            let (window, accessory) = accessory(control, width: width)
            defer { window.close() }
            let row = accessory.view
            #expect(abs(row.bounds.width - width) < 0.5)
            let buttons = shownButtons(accessory)
            if width >= 320 {
                #expect(buttons.map(\.title) == [control.isPaused ? "Resume Agent" : "Take Control"])
            }
            for button in buttons {
                #expect(button.frame.width + 0.5 >= button.intrinsicContentSize.width, "\(button.title)")
                #expect(button.frame.minX >= -0.5 && button.frame.maxX <= row.bounds.maxX + 0.5, "\(button.title)")
            }
            let headline = try #require(
                row.subviews.compactMap { $0 as? NSTextField }.first {
                    $0.stringValue == MachineWindowWords.control(control)
                })
            let needed = try #require(headline.cell).cellSize(
                forBounds: NSRect(x: 0, y: 0, width: headline.frame.width, height: .greatestFiniteMagnitude))
            #expect(headline.frame.height + 0.5 >= needed.height, "the whole sentence shows")
            #expect(headline.frame.minY >= -0.5 && headline.frame.maxY <= row.bounds.maxY + 0.5, "within the row")
            #expect(headline.frame.maxX <= row.bounds.maxX + 0.5)
            if control.recorded {
                let recorded = try #require(row.subviews.first { $0.accessibilityIdentifier() == "control.recorded" })
                #expect(!recorded.isHidden && recorded.frame.maxX <= row.bounds.maxX + 0.5)
            }
        }
    }

    // The row grows with its sentence's lines within one layout pass, so that the window can keep its content's size as
    // the person takes control (MachineWindowController.keepingContentSize).
    @Test func theRowTakesItsNewHeightInOneLayoutPass() throws {
        let width = try #require(Self.smallest.map(\.width).min())
        let (window, accessory) = accessory(Self.driving, width: width)
        defer { window.close() }
        let content = try #require(window.contentView)
        let before = (row: accessory.view.frame.height, content: content.frame.height)
        accessory.show(Self.paused)
        window.layoutIfNeeded()
        let after = (row: accessory.view.frame.height, content: content.frame.height)
        #expect(after.row != before.row, "the paused sentence takes another number of lines")
        #expect(after.row == max(36, accessory.view.fittingSize.height.rounded(.up)))
        #expect(abs((after.content - before.content) + (after.row - before.row)) < 0.5)
        #expect(accessory.fullScreenMinHeight == after.row)
    }

    // In the smallest window a machine takes, the page shows whole or scrolls through all of it, so its text and its
    // buttons stay reachable; a window of the usual size shows it whole.
    @Test(arguments: smallest + [CGSize(width: 800, height: 560)])
    func everyPageStaysReachableInTheSmallestWindow(size: CGSize) throws {
        let traits = MachineTraits(engine: .virtualization, system: .macOS, origin: .library(isEphemeral: false))
        let reports = [
            MachineReport(state: .paused, pauseReason: .person),
            MachineReport(state: .paused, pauseReason: .volumeFull(path: "/Volumes/Data")),
            MachineReport(state: .paused, pauseReason: .hostAsleep), MachineReport(state: .stopped),
            MachineReport(state: .failed, detail: "The guest stopped with an error: its kernel panicked."),
            MachineReport(state: .suspended, detail: "Its memory is saved on this Mac."),
        ]
        var contents = reports.compactMap { MachineStatePage.Content($0, traits: traits, machine: "macos-26") }
        contents += [
            MachineStatePage.Content(
                MachineReport(state: .stopped), traits: traits, machine: "macos-26", isStarting: true,
                wait: StartWait(running: ["sequoia", "tahoe"], place: 1))
        ].compactMap(\.self)
        #expect(contents.count == reports.count + 1)
        for content in contents {
            let page = MachineStatePage(content) { _ in }
            let ideal = NSHostingView(
                rootView: page.frame(width: size.width).fixedSize(horizontal: false, vertical: true)
            ).fittingSize.height
            let view = MachineStatePage.hostingView(page)
            let window = NSWindow(
                contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .resizable], backing: .buffered,
                defer: false)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            window.contentView = view
            for _ in 0..<4 {
                window.layoutIfNeeded()
                CFRunLoopRunInMode(.defaultMode, 0.02, false)
            }
            let scroll = Self.descendants(of: view).compactMap { $0 as? NSScrollView }.first
            if ideal <= size.height + 0.5 {
                #expect(scroll == nil, "\(content.title) \(size)")
            } else {
                let scroll = try #require(scroll, "\(content.title) \(size)")
                #expect(scroll.convert(scroll.bounds, to: view).size == view.bounds.size)
                #expect((scroll.documentView?.frame.height ?? 0) + 0.5 >= ideal, "\(content.title) \(size)")
            }
            #expect(!window.isVisible)
        }
    }

    static func descendants(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap(descendants)
    }

    @Test func theToolbarTakesTheEnginesActions() {
        let toolbar = MachineToolbar(trailing: [], keysMenu: { NSMenu() })
        let bar = NSToolbar(identifier: "tests")
        #expect(
            toolbar.toolbarDefaultItemIdentifiers(bar) == [
                MachineToolbar.primary, MachineToolbar.shutDown, MachineToolbar.snapshot, .flexibleSpace,
                MachineToolbar.keys,
            ])
        let allowed = toolbar.toolbarAllowedItemIdentifiers(bar)
        for palette in [MachineToolbar.forceStop, MachineToolbar.restart, MachineToolbar.capture] {
            #expect(allowed.contains(palette))
        }
        let primary = toolbar.toolbar(
            bar, itemForItemIdentifier: MachineToolbar.primary, willBeInsertedIntoToolbar: true)
        toolbar.update(
            commands: MachineCommands(
                MachineReport(state: .paused, pauseReason: .person), traits: MachineStatePageTests.library))
        #expect(primary?.label == "Resume")
        #expect(primary?.toolTip == "Continue where the machine was")
        toolbar.update(
            commands: MachineCommands(MachineReport(state: .stopped), traits: MachineStatePageTests.library))
        #expect(primary?.label == "Start")
        toolbar.update(
            commands: MachineCommands(MachineReport(state: .suspended), traits: MachineStatePageTests.library))
        #expect(primary?.label == "Resume")
        #expect(primary?.paletteLabel == "Resume")
        #expect(primary?.image?.accessibilityDescription == "Resume")
        let snapshot = toolbar.toolbar(
            bar, itemForItemIdentifier: MachineToolbar.snapshot, willBeInsertedIntoToolbar: true)
        #expect(snapshot?.label == "Take Snapshot")
    }

    // A short name shows whole; a long one stops within a third of the display's width.
    @Test func theAgentsNameTruncatesWithinTheDisplay() throws {
        let view = AgentPointerView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        view.holder = "claude-code"
        let tag = try #require(view.subviews.first { $0 is NSVisualEffectView })
        let label = try #require(tag.subviews.first as? NSTextField)
        #expect(label.frame.width >= label.fittingSize.width)
        view.holder = String(repeating: "a-very-long-agent-name-", count: 6)
        #expect(label.frame.width <= 300 / 3)
    }
}

// A running machine's screen in the Dock, as a minimized window shows there (ADR-0009).
@MainActor
@Suite struct DockTileViewTests {
    static let tile = CGRect(x: 0, y: 0, width: 128, height: 128)

    // Within the app icon grid's 13 point margin, on whole pixels of a Retina screen.
    @Test func theScreenFitsTheIconGridInItsShape() {
        let wide = DockTileView.layout(
            width: 1280, height: 800, in: Self.tile, direction: .leftToRight, backingScale: 2)
        let tall = DockTileView.layout(
            width: 800, height: 1280, in: Self.tile, direction: .leftToRight, backingScale: 2)

        #expect(wide.screen == CGRect(x: 13, y: 32.5, width: 102, height: 63.5))
        #expect(tall.screen == CGRect(x: 32.5, y: 13, width: 63.5, height: 102))
    }

    @Test func theAppsIconIsAThirdOfTheTileOverTheLowerTrailingCorner() {
        let leftToRight = DockTileView.layout(
            width: 1280, height: 800, in: Self.tile, direction: .leftToRight, backingScale: 2)
        let rightToLeft = DockTileView.layout(
            width: 1280, height: 800, in: Self.tile, direction: .rightToLeft, backingScale: 2)

        #expect(leftToRight.icon == CGRect(x: 85, y: 0, width: 43, height: 43))
        #expect(rightToLeft.icon == CGRect(x: 0, y: 0, width: 43, height: 43))
        #expect(leftToRight.icon.intersects(leftToRight.screen) && rightToLeft.icon.intersects(rightToLeft.screen))
    }

    @Test func itAddsNoText() {
        let view = DockTileView(frame: Self.tile, appIcon: NSWorkspace.shared.icon(for: .applicationBundle))
        view.screen = Screenshot(png: Data([1]), width: 1280, height: 800)

        #expect(view.subviews.isEmpty)
        #expect(view.accessibilityLabel() == nil)
    }

    @Test func itTakesTheTilesSize() {
        let tile = NSView(frame: Self.tile)
        let view = DockTileView(frame: tile.bounds, appIcon: NSWorkspace.shared.icon(for: .applicationBundle))
        tile.addSubview(view)

        tile.setFrameSize(NSSize(width: 64, height: 64))

        #expect(view.bounds == CGRect(x: 0, y: 0, width: 64, height: 64))
        let layout = DockTileView.layout(
            width: 1280, height: 800, in: view.bounds, direction: .leftToRight, backingScale: 2)
        #expect(layout.icon == CGRect(x: 43, y: 0, width: 21, height: 21))
        #expect(view.bounds.insetBy(dx: 6, dy: 6).contains(layout.screen))
    }

    // A window's tile stands in for the app's, which the Dock owns.
    @Test func noScreenLeavesTheTileToTheSystem() {
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: Self.tile, styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false

        DockPresence.draw(Screenshot(png: Data([1]), width: 1280, height: 800), on: window.dockTile)
        #expect(window.dockTile.contentView is DockTileView)

        DockPresence.draw(nil, on: window.dockTile)
        #expect(window.dockTile.contentView == nil)
    }
}
