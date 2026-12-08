import AppKit
import OSMatesDomain
import OSMatesPresentation
import Testing

@testable import OSMatesInterface

// The machine picker's pop-up: the items a SwiftUI Picker's sections made, each machine's made once while it is listed
// (ADR-0107 point 7).
@MainActor
@Suite struct MachineFilterPickerTests {
    let menu = MachineFilterMenu()
    let popUp = NSPopUpButton(frame: .zero, pullsDown: false)
    let library = [(id: VirtualMachineID(), name: "dev"), (id: VirtualMachineID(), name: "web")]

    func filter(_ trail: [MachineFilter.Machine]) -> MachineFilter {
        MachineFilter(library: library, trail: trail)
    }

    var titles: [String] {
        popUp.itemArray.map { $0.isSeparatorItem ? "-" : $0.isSectionHeader ? "[\($0.title)]" : $0.title }
    }

    @Test func listsTheSectionsAsThePickerDid() {
        menu.other = {}
        let clone = MachineFilter.Machine(id: VirtualMachineID(), names: ["run-1-clone"], kind: .temporary)
        let gone = MachineFilter.Machine(id: VirtualMachineID(), names: ["old"], kind: .deleted)

        menu.show(filter([clone, gone]), selection: .all, in: popUp)

        #expect(
            titles == [
                "All Machines", "-", "dev", "web", "-", "-", "[Temporary]", "run-1-clone", "-", "-", "[Deleted]", "old",
                "-", "-", "Other Machine…",
            ])
        #expect(popUp.titleOfSelectedItem == "All Machines")
    }

    // A page that names one more machine adds its item, and every other item stays the one it was.
    @Test func aMachineThatComesIsOneNewItem() {
        let first = MachineFilter.Machine(id: VirtualMachineID(), names: ["run-2-clone"], kind: .deleted)
        menu.show(filter([first]), selection: .all, in: popUp)
        let before = popUp.itemArray

        let second = MachineFilter.Machine(id: VirtualMachineID(), names: ["run-1-clone"], kind: .deleted)
        menu.show(filter([first, second]), selection: .all, in: popUp)

        let after = popUp.itemArray
        #expect(after.count == before.count + 1)
        #expect(before.allSatisfy { item in after.contains { $0 === item } })
        #expect(titles.suffix(3) == ["run-1-clone", "run-2-clone", "-"])
    }

    @Test func choosingAMachineChoosesItWithItsNames() {
        var chosen: [MachineFilter.Choice] = []
        menu.chosen = { chosen.append($0) }
        let clone = MachineFilter.Machine(
            id: VirtualMachineID(), names: ["run-1-clone", "older-name"], kind: .temporary)
        menu.show(filter([clone]), selection: .all, in: popUp)

        popUp.selectItem(withTitle: "run-1-clone")
        menu.chose(popUp)
        popUp.selectItem(withTitle: "All Machines")
        menu.chose(popUp)

        #expect(chosen == [.machine(clone), .all])
    }

    // Other Machine… asks for its sheet and leaves the choice as it was.
    @Test func otherMachineKeepsTheChoice() {
        var asked = 0
        var chosen: [MachineFilter.Choice] = []
        menu.chosen = { chosen.append($0) }
        menu.other = { asked += 1 }
        let shown = filter([])
        menu.show(shown, selection: shown.choice(for: library[1].id), in: popUp)

        popUp.selectItem(withTitle: "Other Machine…")
        menu.chose(popUp)

        #expect(asked == 1 && chosen.isEmpty)
        #expect(popUp.titleOfSelectedItem == "web")
    }

    // A machine the picker does not list, or a name alone, stays chosen after the list until the person changes it.
    @Test func anUnlistedChoiceStaysChosen() {
        menu.other = {}
        let shown = filter([])

        menu.show(shown, selection: .named("ghost"), in: popUp)
        #expect(titles.suffix(4) == ["-", "ghost", "-", "Other Machine…"])
        #expect(popUp.titleOfSelectedItem == "ghost")

        menu.show(shown, selection: .all, in: popUp)
        #expect(!titles.contains("ghost"))
        #expect(popUp.titleOfSelectedItem == "All Machines")
    }
}
