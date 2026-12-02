import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// The library window's sidebar items, sections and the selection they keep (ADR-0155).
@Suite struct SidebarItemTests {
    @Test func everyItemKeepsItsRawValue() throws {
        let items: [SidebarItem] = [
            .machine(VirtualMachineID()), .permissions, .credentials, .activity, .recordings,
            .remoteMac(RemoteDeviceID()),
        ]
        for item in items {
            #expect(SidebarItem(rawValue: item.rawValue) == item)
        }
        // Apps left the sidebar for Settings > Agents.
        for stored in ["", "machine:", "machine:ubuntu", "remote-mac:studio", "agents", "activity:extra", "apps"] {
            #expect(SidebarItem(rawValue: stored) == nil, "\(stored)")
        }
    }

    @Test func machinesAndPairedMacsScopeTheSearchToTheSidebar() {
        #expect(SidebarItem.machine(VirtualMachineID()).scope == .machines)
        #expect(SidebarItem.remoteMac(RemoteDeviceID()).scope == .machines)
        #expect(SidebarItem.activity.scope == .activity && SidebarItem.recordings.scope == .recordings)
        #expect(SidebarItem.permissions.scope == .permissions)
        #expect(SidebarItem.credentials.scope == .credentials)
    }

    // Temporary and Not in Library are sections of their own, not capsules on the rows.
    @Test func sectionsSplitThrowawayClonesAndSpecFileRuns() {
        func listed(_ name: String, ephemeral: Bool = false, inLibrary: Bool = true) -> ListedMachine {
            let configuration = MachineConfiguration(
                name: name, cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
                account: GuestAccount(user: "ana"), isEphemeral: ephemeral)
            return ListedMachine(
                status: VirtualMachineStatus(id: configuration.id, name: name, state: .running),
                configuration: inLibrary ? configuration : nil)
        }
        let entries = LibraryEntry.items(
            from: LibraryListing(machines: [
                listed("dev"), listed("dev-clone", ephemeral: true), listed("ci", inLibrary: false), listed("web"),
            ]), templates: [])

        let sections = LibrarySections(entries: entries, waitingQuestions: 2)

        #expect(sections.machines.map(\.name) == ["dev", "web"])
        #expect(sections.temporary.map(\.name) == ["dev-clone"])
        #expect(sections.notInLibrary.map(\.name) == ["ci"])
        #expect(sections.agents == [.permissions, .credentials, .activity, .recordings])
        #expect(sections.waitingQuestions == 2 && sections.remoteMacs.isEmpty)
        #expect(Set(sections.entries.map(\.name)) == ["dev", "dev-clone", "ci", "web"])
    }
}

// ADR-0155.
extension LibraryModelTests {
    static let words = LibraryModel.RowWords(
        status: { $0.state == .running ? "Running" : "Stopped" }, system: { $0.map(\.rawValue) ?? "Unknown system" })

    func loadedModel(_ names: String...) async throws -> (LibraryModel, Task<Void, Never>) {
        for name in names {
            _ = try await machine(name)
        }
        let model = makeModel()
        model.rowWords = Self.words
        let running = try await run(model)
        try await eventually(timeout: .seconds(3)) { model.items.count == names.count }
        return (model, running)
    }

    @Test func aSearchThatHidesTheSelectionDropsIt() async throws {
        let (model, running) = try await loadedModel("dev", "web")
        defer { running.cancel() }
        model.selection = item(model, "dev")?.id

        model.searchText = "we"

        #expect(model.visibleItems.map(\.name) == ["web"])
        #expect(model.selection == nil)
    }

    @Test func aSearchThatKeepsTheSelectionKeepsIt() async throws {
        let (model, running) = try await loadedModel("dev", "web")
        defer { running.cancel() }
        let dev = try #require(item(model, "dev")?.id)
        model.selection = dev

        model.searchText = "DEV stopped"

        #expect(model.selection == dev)
    }

    // A machine the model selects, as a reveal or a failure does, shows with its row.
    @Test func selectingAHiddenMachineClearsTheSearch() async throws {
        let (model, running) = try await loadedModel("dev", "web")
        defer { running.cancel() }
        model.searchText = "web"

        await model.reveal(try #require(item(model, "dev")?.id))

        #expect(model.searchText.isEmpty && model.selection == item(model, "dev")?.id)
    }

    @Test func aStateTheSearchNoLongerMatchesDropsTheSelection() async throws {
        let configuration = try await machine("dev")
        let model = makeModel()
        model.rowWords = Self.words
        let running = try await run(model)
        defer { running.cancel() }
        try await eventually(timeout: .seconds(3)) { item(model, "dev") != nil }
        model.selection = item(model, "dev")?.id
        model.searchText = "stopped"

        try await runMachine(configuration)

        try await eventually(timeout: .seconds(3)) { model.selection == nil }
        #expect(model.visibleItems.isEmpty)
    }

    // The search uses the row's words, so "Unknown system" finds a spec-file machine's row.
    @Test func theSearchMatchesTheRowsSystemWord() async throws {
        let (model, running) = try await loadedModel("dev")
        defer { running.cancel() }
        let spec = VirtualMachineSpec(
            name: "spec", cpuCount: 1, memorySize: 512 << 20,
            boot: .linuxKernel(LinuxKernelBoot(kernel: URL(filePath: "/guest/Image"), commandLine: "")))
        _ = try await supervisor.start(spec)
        try await eventually(timeout: .seconds(3)) { item(model, "spec") != nil }

        model.searchText = "unknown"

        #expect(model.visibleItems.map(\.name) == ["spec"])
    }

    @Test func aDestinationReplacesTheMachineAndAMachineTheDestination() async throws {
        let (model, running) = try await loadedModel("dev")
        defer { running.cancel() }
        let navigation = LibraryNavigation(library: model)
        let dev = try #require(item(model, "dev")?.id)
        navigation.selection = .machine(dev)

        navigation.selection = .activity
        #expect(model.selection == nil && navigation.selection == .activity)

        await model.reveal(dev)
        #expect(navigation.selection == .machine(dev) && model.destination == nil)
        try await supervisor.deleteMachine(named: "dev")
        try await eventually(timeout: .seconds(3)) { model.items.isEmpty }
        #expect(navigation.selection == nil, "not back to Activity")
    }

    @Test func anotherScopeClearsTheDestinationsSearch() async throws {
        let (model, running) = try await loadedModel("dev")
        defer { running.cancel() }
        let navigation = LibraryNavigation(library: model)
        navigation.selection = .permissions
        navigation.destinationSearch = "claude"

        navigation.selection = .permissions
        #expect(navigation.destinationSearch == "claude")
        navigation.selection = .activity
        #expect(navigation.destinationSearch.isEmpty, "Permissions' words do not filter Activity")
        navigation.selection = .permissions
        navigation.destinationSearch = "cursor"
        navigation.selection = .machine(try #require(item(model, "dev")?.id))
        #expect(navigation.destinationSearch.isEmpty)
    }

    // A query that matches no machine goes with the scope, so the sidebar's rows come back with another destination.
    @Test func leavingTheMachinesClearsTheirSearch() async throws {
        let (model, running) = try await loadedModel("dev", "web")
        defer { running.cancel() }
        let navigation = LibraryNavigation(library: model)
        model.searchText = "zzz"
        #expect(model.visibleItems.isEmpty && navigation.scope == .machines)

        navigation.selection = .permissions

        #expect(model.searchText.isEmpty && navigation.scope == .permissions)
        #expect(Set(LibrarySections(entries: model.visibleItems).machines.map(\.name)) == ["dev", "web"])
        let dev = try #require(item(model, "dev"))
        navigation.selection = .machine(dev.id)
        #expect(navigation.detail(updatePending: false, serviceRegistered: true) == .machine(dev, .overview))
    }

    @Test func choosingAMachineTheSearchFoundKeepsTheSearch() async throws {
        let (model, running) = try await loadedModel("dev", "web")
        defer { running.cancel() }
        let navigation = LibraryNavigation(library: model)
        model.searchText = "we"
        #expect(navigation.selection == nil)

        navigation.selection = .machine(try #require(item(model, "web")?.id))
        #expect(model.searchText == "we")
        navigation.selection = .remoteMac(RemoteDeviceID())
        #expect(model.searchText == "we", "a paired Mac is in the machines' scope")
    }

    // What the window stored comes back at launch, and a request made before the window opens outlasts it.
    @Test func aRequestBeforeTheLibraryOpensOutlastsWhatWasStored() async throws {
        let (model, running) = try await loadedModel("dev", "web")
        defer { running.cancel() }
        let suite = "LibraryNavigationTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dev = try #require(item(model, "dev"))
        let web = try #require(item(model, "web"))
        defaults.set(SidebarItem.machine(web.id).rawValue, forKey: LibraryNavigation.selectionKey)
        defaults.set(LibraryNavigation.MachineView.overview.rawValue, forKey: LibraryNavigation.machineViewKey)
        defaults.set(false, forKey: LibraryNavigation.inspectorKey)
        let navigation = LibraryNavigation(library: model)

        navigation.restore(from: defaults)
        #expect(navigation.selection == .machine(web.id) && navigation.machineView == .overview)
        #expect(!navigation.isInspectorShown)
        navigation.show(machine: dev.id, in: .snapshots)

        #expect(navigation.detail(updatePending: false, serviceRegistered: true) == .machine(dev, .snapshots))
    }

    @Test func nothingStoredRestoresTheDefaults() async throws {
        let (model, running) = try await loadedModel("dev")
        defer { running.cancel() }
        let suite = "LibraryNavigationTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let navigation = LibraryNavigation(library: model)
        navigation.machineView = .snapshots
        navigation.isInspectorShown = false

        navigation.restore(from: defaults)

        #expect(navigation.selection == nil && navigation.machineView == .overview && navigation.isInspectorShown)
    }

    // A menu, a link or another window asks once; the destination takes it when it shows.
    @Test func aDestinationTakesWhatWasAskedOnce() async throws {
        let (model, running) = try await loadedModel("dev")
        defer { running.cancel() }
        let navigation = LibraryNavigation(library: model)
        let dev = try #require(item(model, "dev")?.id)

        navigation.show(.activity, machine: dev)
        #expect(navigation.selection == .activity)
        #expect(navigation.take(.activity) == .machine(dev))
        #expect(navigation.take(.activity) == nil)

        navigation.show(.recordings)
        #expect(navigation.take(.recordings) == .machine(nil))
        let recording = RecordingID()
        navigation.showRecording(recording, step: 4)
        #expect(navigation.selection == .recordings)
        #expect(navigation.take(.recordings) == .recording(recording, step: 4))

        navigation.show(.machine(dev))
        #expect(navigation.selection == .machine(dev) && navigation.requests.isEmpty)
    }

    @Test func aMachineShowsInTheViewAsked() async throws {
        let (model, running) = try await loadedModel("dev")
        defer { running.cancel() }
        let navigation = LibraryNavigation(library: model)
        let dev = try #require(item(model, "dev"))

        navigation.show(machine: dev.id, in: .snapshots)
        #expect(navigation.detail(updatePending: false, serviceRegistered: true) == .machine(dev, .snapshots))
        navigation.show(machine: dev.id)
        #expect(navigation.machineView == .snapshots, "the view it was in")
    }

    @Test func theDetailFollowsOnePrecedence() async throws {
        let model = makeModel()
        model.rowWords = Self.words
        let navigation = LibraryNavigation(library: model)
        func detail(updatePending: Bool = false, registered: Bool = true) -> LibraryDetail {
            navigation.detail(updatePending: updatePending, serviceRegistered: registered)
        }
        #expect(detail() == .loading)
        #expect(detail(registered: false) == .unavailable)
        #expect(detail(updatePending: true, registered: false) == .updatePending)
        let running = try await run(model)
        defer { running.cancel() }
        #expect(detail() == .noMachines)
        navigation.selection = .permissions
        #expect(detail() == .destination(.permissions))
        navigation.selection = nil

        _ = try await machine("dev")
        try await eventually(timeout: .seconds(3)) { model.items.count == 1 }
        #expect(detail() == .noSelection)
        model.searchText = "web"
        #expect(detail() == .noResults)
        model.searchText = ""
        let dev = try #require(item(model, "dev"))
        navigation.selection = .machine(dev.id)
        #expect(detail() == .machine(dev, .overview))
        navigation.selection = .remoteMac(RemoteDeviceID())
        #expect(detail() == .noSelection, "a paired Mac that is gone")
    }

    // A connection that ends after the load takes the machines out of the detail.
    @Test func aLostConnectionAfterTheLoadShowsTheServiceUnavailable() async throws {
        let (model, running) = try await loadedModel("dev")
        defer { running.cancel() }
        let navigation = LibraryNavigation(library: model)
        navigation.selection = .machine(try #require(item(model, "dev")?.id))
        #expect(model.isAvailable)

        service.interrupt(with: CocoaError(.xpcConnectionInterrupted))
        reconnect.yield()

        try await eventually(timeout: .seconds(3)) { model.connectionProblem != nil }
        #expect(navigation.detail(updatePending: false, serviceRegistered: true) == .unavailable)
        #expect(!model.isAvailable)
        service.restart(as: supervisor)
        try await eventually(timeout: .seconds(3)) { model.connectionProblem == nil }
    }

    // The sidebar keeps the rows it had: Return or a double-click on one asks osmatesd nothing.
    @Test func aRowKeptAfterTheConnectionEndedStartsNothing() async throws {
        let (model, running) = try await loadedModel("dev")
        defer { running.cancel() }
        let dev = try #require(item(model, "dev"))
        #expect(dev.primaryAction == .start)

        service.interrupt(with: CocoaError(.xpcConnectionInterrupted))
        reconnect.yield()
        try await eventually(timeout: .seconds(3)) { model.connectionProblem != nil }
        #expect(model.items.map(\.name) == ["dev"])
        await model.performPrimaryAction(on: dev)

        #expect(service.calls("startMachine") == 0)
        #expect(model.failure == nil)
        service.restart(as: supervisor)
        try await eventually(timeout: .seconds(3)) { model.connectionProblem == nil }
    }

    @Test func aDiscChangeFromHereIsTheEnginesToo() async throws {
        let (model, running) = try await loadedModel("dev")
        defer { running.cancel() }
        let dev = try #require(item(model, "dev"))

        #expect(model.condition(of: dev).isChangingDisc == false)
        #expect(model.actions(of: dev).allows(.delete))
    }
}
