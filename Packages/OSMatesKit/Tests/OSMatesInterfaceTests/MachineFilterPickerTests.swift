import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import Testing

@testable import OSMatesInterface

// What the machine picker's menu offers, in its order, and what choosing a line does (ADR-0107 point 7).
@MainActor
@Suite struct MachineFilterPickerTests {
    final class Picked {
        var choice: MachineFilter.Choice
        var others = 0

        init(_ choice: MachineFilter.Choice) {
            self.choice = choice
        }
    }

    let library = [(id: VirtualMachineID(), name: "dev"), (id: VirtualMachineID(), name: "web")]

    func picker(_ filter: MachineFilter, _ picked: Picked, hasOther: Bool = true) -> MachineFilterPicker {
        MachineFilterPicker(
            filter, selection: Binding(get: { picked.choice }, set: { picked.choice = $0 }),
            other: hasOther ? { picked.others += 1 } : nil)
    }

    static func titles(_ picker: MachineFilterPicker) -> [[String]] {
        picker.parts.map { $0.lines.map(\.title) }
    }

    // Shown as chosen: the line the selection's item names.
    static func shown(_ picker: MachineFilterPicker) -> String? {
        picker.parts.flatMap(\.lines).first { $0.item == picker.item.wrappedValue }?.title
    }

    // Activity's picker: the library's machines and Other Machine…, never the machines only the trail names.
    @Test func listsTheLibrarysMachinesThenOtherMachine() {
        let picker = picker(MachineFilter(library: library, trail: []), Picked(.all))
        #expect(Self.titles(picker) == [["All Machines"], ["dev", "web"], ["Other Machine…"]])
        #expect(picker.parts.allSatisfy { $0.header == nil })
        #expect(Self.shown(picker) == "All Machines")
    }

    @Test func choosingAMachineChoosesItWithItsNames() throws {
        let renamed = MachineFilter(
            library: library, trail: [MachineFilter.Machine(id: library[1].id, names: ["older-web"], kind: .library)])
        let picked = Picked(.all)
        let picker = picker(renamed, picked)
        let web = try #require(picker.parts.flatMap(\.lines).first { $0.title == "web" })

        picker.item.wrappedValue = web.item

        #expect(
            picked.choice
                == .machine(MachineFilter.Machine(id: library[1].id, names: ["web", "older-web"], kind: .library)))
        #expect(Self.shown(picker) == "web")
        picker.item.wrappedValue = .choice(.all)
        #expect(picked.choice == .all && picked.others == 0)
    }

    // A machine Other Machine… chose, which the library doesn't hold, shows while it is chosen.
    @Test func aChosenMachineOutsideTheLibraryShowsWhileChosen() {
        let clone = MachineFilter.Machine(id: VirtualMachineID(), names: ["run-1-clone"], kind: .deleted)
        let filter = MachineFilter(library: library, trail: [])
        let picked = Picked(.machine(clone))

        #expect(
            Self.titles(picker(filter, picked)) == [
                ["All Machines"], ["dev", "web"], ["run-1-clone"], ["Other Machine…"],
            ])
        #expect(Self.shown(picker(filter, picked)) == "run-1-clone")

        picker(filter, picked).item.wrappedValue = .choice(filter.choice(for: library[0].id))
        #expect(picked.choice.id == library[0].id)
        #expect(Self.titles(picker(filter, picked)) == [["All Machines"], ["dev", "web"], ["Other Machine…"]])
    }

    // A record that named a machine without its identifier is chosen by the name.
    @Test func aNameAloneShowsWhileChosen() {
        let picker = picker(MachineFilter(library: library, trail: []), Picked(.named("ghost")), hasOther: false)
        #expect(Self.titles(picker) == [["All Machines"], ["dev", "web"], ["ghost"]])
        #expect(Self.shown(picker) == "ghost")
    }

    // Other Machine… asks for its sheet and leaves the choice as it was.
    @Test func otherMachineKeepsTheChoice() {
        let filter = MachineFilter(library: library, trail: [])
        let picked = Picked(filter.choice(for: library[1].id))
        let picker = picker(filter, picked)

        picker.item.wrappedValue = .other

        #expect(picked.others == 1)
        #expect(picked.choice.id == library[1].id)
        #expect(Self.shown(picker) == "web")
    }

    // Permissions and Credentials list the machines osmatesd has outside the library too, under their headers.
    @Test func listsAFiltersOtherSectionsUnderTheirHeaders() {
        let clone = MachineFilter.Machine(id: VirtualMachineID(), names: ["run-1-clone"], kind: .temporary)
        let picker = picker(MachineFilter(library: library, trail: [clone]), Picked(.all), hasOther: false)
        #expect(Self.titles(picker) == [["All Machines"], ["dev", "web"], ["run-1-clone"]])
        #expect(picker.parts.map(\.header) == [nil, nil, "Temporary"])
    }
}
