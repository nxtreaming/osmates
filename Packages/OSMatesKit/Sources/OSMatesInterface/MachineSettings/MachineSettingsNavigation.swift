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
        let pane = requested ?? memory.lastPane(of: machine) ?? .hardware
        self.init(pane: pane) { memory.remember($0, of: machine) }
        if requested != nil {
            memory.remember(pane, of: machine)
        }
    }

    // A request from a link or another window. One for a pane the machine doesn't show opens Hardware, with no step;
    // before the first load, the window checks the pane once it has the machine.
    public func select(_ pane: MachineSettingsPane, shownBy model: MachineSettingsModel?) {
        guard let model, model.configuration != nil else { return select(pane) }
        if pane.isShown(by: model) {
            select(pane)
        } else {
            settle(on: .hardware)
        }
    }

    // The remembered pane, or one Back returns to, that the machine doesn't show gives way to Hardware.
    func keepShown(by model: MachineSettingsModel) {
        if model.configuration != nil, !pane.isShown(by: model) {
            settle(on: .hardware)
        }
    }
}
