import OSMatesDomain
import OSMatesPresentation

// One machine's Settings window: the pane it shows, kept per machine, its search and its Back and Forward. Each window
// has its own (ADR-0219).
public typealias MachineSettingsNavigation = SettingsSidebarNavigation<MachineSettingsItem>

extension SettingsSidebarNavigation where Entry == MachineSettingsItem {
    // A pane a link or a menu asks for wins over the one the person left the window on.
    public convenience init(
        machine: VirtualMachineID, requested: MachineSettingsPane?, memory: MachineSettingsMemory
    ) {
        let pane = requested ?? memory.lastPane(of: machine) ?? .general
        self.init(pane: pane) { memory.remember($0, of: machine) }
        if requested != nil {
            memory.remember(pane, of: machine)
        }
    }

    // A request from a link or another window; one for a pane the machine doesn't show asks for General, the pane
    // every machine shows (ADR-0235). Before the first load, the window checks the pane once it has the machine.
    public func select(_ pane: MachineSettingsPane, shownBy model: MachineSettingsModel?) {
        guard let model, model.configuration != nil else { return select(pane) }
        select(pane.isShown(by: model) ? pane : .general)
    }

    // The remembered pane, or one Back or Forward returns to, that the machine doesn't show gives way to General.
    func keepShown(by model: MachineSettingsModel) {
        if model.configuration != nil, !pane.isShown(by: model) {
            settle(on: .general)
        }
    }
}
