import CoreGraphics
import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPlatform
import OSMatesPresentation
import SwiftUI

// What Activity and Recordings ask the app for: a recording's model over osmatesd and the Mac's files, a screen
// decoded only as PNG, the library's navigation and Machine Settings, and Debug builds' journal of the table
// (ADR-0155).
public struct AgentsHandlers {
    public var recording: @MainActor (RecordingID) -> RecordingModel?
    // nil for bytes that are not a PNG of that size (ADR-0107 point 12).
    public var screenImage: @Sendable (Data, _ width: Int, _ height: Int) -> CGImage?
    public var showRecording: @MainActor (RecordingID, _ step: Int?) -> Void
    // The library's machines, whose Settings > Agents turns recording on.
    public var machines: [(id: VirtualMachineID, name: String)]
    public var openSettings: @MainActor (VirtualMachineID) -> Void
    public var tableShowed: @MainActor (ListingTable, ActivityListing) -> Void

    public init(
        recording: @escaping @MainActor (RecordingID) -> RecordingModel? = { _ in nil },
        screenImage: @escaping @Sendable (Data, _ width: Int, _ height: Int) -> CGImage? = { _, _, _ in nil },
        showRecording: @escaping @MainActor (RecordingID, _ step: Int?) -> Void = { _, _ in },
        machines: [(id: VirtualMachineID, name: String)] = [],
        openSettings: @escaping @MainActor (VirtualMachineID) -> Void = { _ in },
        tableShowed: @escaping @MainActor (ListingTable, ActivityListing) -> Void = { _, _ in }
    ) {
        self.recording = recording
        self.screenImage = screenImage
        self.showRecording = showRecording
        self.machines = machines
        self.openSettings = openSettings
        self.tableShowed = tableShowed
    }
}

extension EnvironmentValues {
    @Entry public var agentsHandlers = AgentsHandlers()
}
