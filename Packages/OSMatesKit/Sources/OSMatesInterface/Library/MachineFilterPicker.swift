import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// A choice carries every name the audit trail knows for the machine (ADR-0098, ADR-0155). With `other`, the menu ends
// with Other Machine…, which chooses nothing itself. A pop-up button keeps each machine's menu item while the list
// grows a page at a time; a SwiftUI Picker measured and made all of them again at each change (ADR-0107 point 7).
public struct MachineFilterPicker: NSViewRepresentable {
    private let filter: MachineFilter
    @Binding private var selection: MachineFilter.Choice
    private let other: (() -> Void)?

    public init(
        _ filter: MachineFilter, selection: Binding<MachineFilter.Choice>, other: (() -> Void)? = nil
    ) {
        self.filter = filter
        _selection = selection
        self.other = other
    }

    public func makeCoordinator() -> MachineFilterMenu {
        MachineFilterMenu()
    }

    public func makeNSView(context: Context) -> NSPopUpButton {
        let popUp = NSPopUpButton(frame: .zero, pullsDown: false)
        popUp.autoenablesItems = false
        popUp.target = context.coordinator
        popUp.action = #selector(MachineFilterMenu.chose(_:))
        popUp.toolTip = MachineFilterWords.help
        popUp.setAccessibilityLabel(MachineFilterWords.machine)
        popUp.setAccessibilityIdentifier("library.machineFilter")
        return popUp
    }

    public func updateNSView(_ popUp: NSPopUpButton, context: Context) {
        let menu = context.coordinator
        let selection = $selection
        menu.chosen = { choice in
            if selection.wrappedValue != choice {
                selection.wrappedValue = choice
            }
        }
        menu.other = other
        menu.show(filter, selection: self.selection, in: popUp)
        popUp.isEnabled = context.environment.isEnabled
    }
}

// The pop-up's items, each machine's made once and kept while it is listed; their order and separators are those a
// SwiftUI Picker's sections make.
@MainActor
public final class MachineFilterMenu: NSObject {
    var chosen: (MachineFilter.Choice) -> Void = { _ in }
    var other: (() -> Void)?

    private enum Key: Hashable {
        case all
        case start(MachineFilter.Kind)
        case header(MachineFilter.Kind)
        case machine(VirtualMachineID)
        case end(MachineFilter.Kind)
        // A machine the picker does not list, or one known only by a name, which stays chosen until the person
        // changes it.
        case unlisted
        case divider
        case other
    }

    private var items: [Key: NSMenuItem] = [:]
    private var shown: (filter: MachineFilter, selection: MachineFilter.Choice, hasOther: Bool)?

    func show(_ filter: MachineFilter, selection: MachineFilter.Choice, in popUp: NSPopUpButton) {
        let hasOther = other != nil
        if let shown, shown.filter == filter, shown.selection == selection, shown.hasOther == hasOther {
            return
        }
        shown = (filter, selection, hasOther)
        var keys: [Key] = [.all]
        for section in filter.sections {
            keys.append(.start(section.kind))
            if MachineFilterWords.header(of: section.kind) != nil {
                keys.append(.header(section.kind))
            }
            keys += section.machines.map { .machine($0.id) }
            keys.append(.end(section.kind))
        }
        let unlisted: String? =
            switch selection {
            case .machine(let chosen) where !filter.lists(chosen.id): chosen.name
            case .named(let name): name
            case .all, .machine: nil
            }
        if unlisted != nil {
            keys.append(.unlisted)
        }
        if hasOther {
            keys += [.divider, .other]
        }
        for section in filter.sections {
            for machine in section.machines {
                titled(item(.machine(machine.id)), machine.name)
            }
        }
        if let unlisted {
            titled(item(.unlisted), unlisted)
        }
        arrange(keys.map(item), in: popUp.menu ?? NSMenu())
        popUp.select(items[Self.key(of: selection, in: filter)])
        popUp.invalidateIntrinsicContentSize()
    }

    @objc func chose(_ popUp: NSPopUpButton) {
        guard let item = popUp.selectedItem, let shown else { return }
        if item === items[.other] {
            popUp.select(items[Self.key(of: shown.selection, in: shown.filter)])
            other?()
        } else if item === items[.all] {
            chosen(.all)
        } else if let id = item.representedObject as? VirtualMachineID {
            chosen(shown.filter.choice(for: id))
        }
    }

    private static func key(of selection: MachineFilter.Choice, in filter: MachineFilter) -> Key {
        switch selection {
        case .all: .all
        case .machine(let machine) where filter.lists(machine.id): .machine(machine.id)
        case .machine, .named: .unlisted
        }
    }

    private func item(_ key: Key) -> NSMenuItem {
        if let item = items[key] {
            return item
        }
        let item: NSMenuItem =
            switch key {
            case .all: NSMenuItem(title: MachineFilterWords.allMachines, action: nil, keyEquivalent: "")
            case .start, .end, .divider: .separator()
            case .header(let kind): .sectionHeader(title: MachineFilterWords.header(of: kind) ?? "")
            case .machine(let id):
                {
                    let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
                    item.representedObject = id
                    return item
                }()
            case .unlisted: NSMenuItem(title: "", action: nil, keyEquivalent: "")
            case .other: NSMenuItem(title: MachineFilterWords.otherMachine, action: nil, keyEquivalent: "")
            }
        items[key] = item
        return item
    }

    private func titled(_ item: NSMenuItem, _ title: String) {
        if item.title != title {
            item.title = title
        }
    }

    // Items no longer listed go first, so that a machine that comes is one insertion and the rest stay in place.
    private func arrange(_ wanted: [NSMenuItem], in menu: NSMenu) {
        let kept = Set(wanted.map(ObjectIdentifier.init))
        for item in menu.items where !kept.contains(ObjectIdentifier(item)) {
            menu.removeItem(item)
        }
        for (index, item) in wanted.enumerated() {
            if index < menu.numberOfItems, menu.item(at: index) === item {
                continue
            }
            if item.menu === menu {
                menu.removeItem(item)
            }
            menu.insertItem(item, at: index)
        }
    }
}

public enum MachineFilterWords {
    public static var machine: String { String(localized: "Machine", bundle: .module) }
    public static var allMachines: String { String(localized: "All Machines", bundle: .module) }
    public static var otherMachine: String { String(localized: "Other Machine…", bundle: .module) }
    public static var help: String { String(localized: "Show one machine’s records", bundle: .module) }

    public static func header(of kind: MachineFilter.Kind) -> String? {
        switch kind {
        case .library: nil
        case .temporary: LibraryWords.temporary
        case .elsewhere: LibraryWords.notInLibrary
        case .deleted: String(localized: "Deleted", bundle: .module)
        }
    }
}
