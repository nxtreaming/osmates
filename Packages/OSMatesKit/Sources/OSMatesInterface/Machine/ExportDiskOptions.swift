import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Export Disk…'s format and disk under the save panel's name, which the app's panel hosts: SwiftUI's file exporter
// writes the file itself, where osmatesd writes it through the descriptor the app opens (ADR-0147 point 8).
public struct ExportDiskOptions: View {
    @State private var choice: DiskExportChoice
    private let changed: @MainActor (DiskExportChoice) -> Void

    public init(_ choice: DiskExportChoice, changed: @escaping @MainActor (DiskExportChoice) -> Void) {
        _choice = State(initialValue: choice)
        self.changed = changed
    }

    public var body: some View {
        Form {
            Picker(selection: $choice.format) {
                ForEach(DiskExportFormat.allCases, id: \.self) { format in
                    Text(verbatim: format.spoken).tag(format)
                }
            } label: {
                Text("Format:", bundle: .module)
            }
            .accessibilityIdentifier("library.export.format")
            if choice.disks.count > 1 {
                Picker(selection: $choice.disk) {
                    ForEach(Array(choice.disks), id: \.self) { disk in
                        Text(verbatim: LibraryWords.disk(disk)).tag(disk)
                    }
                } label: {
                    Text("Disk:", bundle: .module)
                }
                .accessibilityIdentifier("library.export.disk")
            }
            Text("The machine can start again while its disk exports.", bundle: .module)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .formStyle(.columns)
        .padding()
        .onChange(of: choice) { changed(choice) }
    }
}
