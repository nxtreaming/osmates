import OSMatesPresentation
import SwiftUI

// The machine window's Take Snapshot sheet: the shared fields with the worker's own Cancel and Take Snapshot below
// them, since a sheet the worker presents shows toolbar placements as a toolbar.
public struct SnapshotSheetView: View {
    @Bindable var model: SnapshotSheetModel
    let machine: String
    let memorySize: UInt64?
    let cancel: () -> Void
    let take: () -> Void

    public init(
        model: SnapshotSheetModel, machine: String, memorySize: UInt64?, cancel: @escaping () -> Void,
        take: @escaping () -> Void
    ) {
        self.model = model
        self.machine = machine
        self.memorySize = memorySize
        self.cancel = cancel
        self.take = take
    }

    public var body: some View {
        VStack(spacing: 0) {
            TakeSnapshotForm(
                name: $model.name, includesMemory: $model.includesMemory, machine: machine,
                condition: model.condition, memorySize: memorySize, isNameTaken: model.isNameTaken
            )
            .disabled(model.isTaking)
            .scrollDisabled(true)
            .fixedSize(horizontal: false, vertical: true)
            HStack {
                if model.isTaking {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(Text("Taking Snapshot", bundle: .module))
                }
                Spacer()
                Button(action: cancel) {
                    Text("Cancel", bundle: .module)
                }
                .keyboardShortcut(.cancelAction)
                .disabled(!model.canCancel)
                Button(action: take) {
                    Text("Take Snapshot", bundle: .module)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!model.canTake)
                .accessibilityIdentifier("snapshot.take")
            }
            .padding([.horizontal, .bottom], 20)
        }
        .frame(minWidth: 400, idealWidth: 460, maxWidth: 560)
    }
}
