import Foundation

// The panes of a machine's Settings window, which the window and the links to it share (ADR-0079).
public enum MachineSettingsPane: String, CaseIterable, Hashable, Sendable {
    case general, hardware, storage, display, sound, power, network, sharing, devices, usb, snapshots, agents
}
