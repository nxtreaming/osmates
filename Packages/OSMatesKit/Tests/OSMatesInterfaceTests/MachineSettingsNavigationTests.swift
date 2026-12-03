import AppKit
import Foundation
import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import Testing

@testable import OSMatesInterface

// Where a machine's Settings window opens, what a request does to an open one, and its history (ADR-0219).
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MachineSettingsNavigationTests {
    let fixtures = MachineSettingsFixtures()
    let memory = MachineSettingsMemory(suite: "com.osmates.tests.machine-settings-navigation.\(UUID().uuidString)")

    private func navigation(
        of machine: VirtualMachineID, requested: MachineSettingsPane? = nil
    ) -> MachineSettingsNavigation {
        MachineSettingsNavigation(machine: machine, requested: requested, memory: memory)
    }

    @Test func aRequestWinsOverTheMemory() {
        let machine = VirtualMachineID()
        #expect(navigation(of: machine).pane == .hardware)
        navigation(of: machine).select(.network)
        #expect(navigation(of: machine).pane == .network)
        #expect(navigation(of: machine, requested: .sharing).pane == .sharing)
        #expect(navigation(of: machine).pane == .sharing, "the requested pane is the last one")
    }

    @Test func theMemoryIsPerMachineAndGoesWithIt() {
        let (first, second) = (VirtualMachineID(), VirtualMachineID())
        navigation(of: first).select(.power)
        navigation(of: second).select(.usb)
        #expect(navigation(of: first).pane == .power)
        memory.forget(besides: [second])
        #expect(navigation(of: first).pane == .hardware, "a deleted machine's pane goes")
        #expect(navigation(of: second).pane == .usb)
    }

    // A machine on Apple Virtualization without sound has no Sound or Devices pane.
    @Test func aPaneTheMachineDoesntShowOpensHardwareWithNoStep() async throws {
        let model = try await fixtures.model(try await fixtures.debian())
        let remembered = navigation(of: model.machine, requested: .sound)
        remembered.keepShown(by: model)
        #expect(remembered.pane == .hardware)
        #expect(!remembered.canGoBack)

        let open = navigation(of: model.machine)
        open.select(.devices, shownBy: model)
        #expect(open.pane == .hardware)
        #expect(!open.canGoBack)

        open.select(.storage)
        open.select(.sound, shownBy: model)
        #expect(open.pane == .hardware, "in place of the pane shown")
    }

    // A link or another window's request to an open window: Back returns from it.
    @Test func aRequestToAnOpenWindowIsAStep() async throws {
        let model = try await fixtures.model(try await fixtures.debian())
        let navigation = navigation(of: model.machine)
        navigation.select(.network, shownBy: model)
        navigation.select(.network, shownBy: model)
        #expect(navigation.pane == .network)
        navigation.goBack()
        #expect(navigation.pane == .hardware)
        #expect(!navigation.canGoBack, "a request for the pane shown is no step")
        #expect(navigation.canGoForward)
    }

    // A request before the window shows leaves no step.
    @Test func theHistoryStartsWhenTheWindowShows() async throws {
        let model = try await fixtures.model(try await fixtures.debian())
        let navigation = navigation(of: model.machine)
        navigation.select(.power, shownBy: model)
        #expect(navigation.canGoBack)
        let host = NSHostingView(
            rootView: MachineSettingsView(model: model, navigation: navigation, host: MachineSettingsFixtures.host))
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: SettingsWindowSize.ideal), styleMask: [.borderless],
            backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            window.contentView = nil
            window.close()
        }
        for _ in 0..<8 {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(navigation.pane == .power)
        #expect(!navigation.canGoBack)
    }
}
