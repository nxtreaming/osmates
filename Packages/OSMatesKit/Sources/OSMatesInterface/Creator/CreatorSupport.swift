import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import UniformTypeIdentifiers

// The symbol tells an error from a warning; the text stays in the text color.
struct ProblemLabel: View {
    let text: String
    let severity: MachineRequestProblem.Severity

    init(_ text: String, severity: MachineRequestProblem.Severity) {
        self.text = text
        self.severity = severity
    }

    var body: some View {
        Label {
            Text(verbatim: text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: severity == .error ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                .symbolRenderingMode(.multicolor)
                .accessibilityHidden(true)
        }
    }
}

struct ProblemLabels: View {
    let problems: [MachineRequestProblem]

    init(_ problems: [MachineRequestProblem]) {
        self.problems = problems
    }

    var body: some View {
        ForEach(problems, id: \.self) { problem in
            ProblemLabel(CreatorWords.problem(problem), severity: problem.severity)
        }
    }
}

// macOS 27 measures a grouped form's secondary text below 4.5:1 (ADR-0047 point 16).
struct ReadableRow<Value: View>: View {
    let label: Text
    let value: Value

    init(_ label: Text, @ViewBuilder value: () -> Value) {
        self.label = label
        self.value = value()
    }

    var body: some View {
        LabeledContent {
            value
                .foregroundStyle(.primary)
        } label: {
            label
        }
    }
}

extension InstallationFileKind {
    // The types the app imports in its Info.plist, as their exporters declare them (ADR-0122).
    var contentType: UTType {
        switch self {
        case .iso: UTType(importedAs: "public.iso-image")
        case .ipsw: UTType(importedAs: "com.apple.itunes.ipsw")
        case .diskImage: .data
        case .machine: .item
        }
    }
}

extension DropConfiguration {
    static var oneFile: DropConfiguration {
        var configuration = DropConfiguration(operation: .copy)
        configuration.acceptedItemCount = 1
        return configuration
    }
}
