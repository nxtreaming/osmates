import OSMatesPresentation
import SwiftUI

// Processors, memory or a disk, in one control for the creator, an import and Machine Settings, so that each reads,
// rounds and commits a value alike. Processors step; a size is typed in GB, to whole MB, or stepped to the next whole
// step. The value sits before the arrows at the row's trailing edge, and VoiceOver reads it with its unit. The title
// is the caller's Text, from whichever catalog holds its words.
public struct ResourceField: View {
    private enum Value {
        case processors(Binding<Int>, ClosedRange<Int>)
        case size(Binding<UInt64>, ClosedRange<UInt64>, step: UInt64)
    }

    private let title: Text
    private let value: Value
    @State private var text = ""
    // The text last shown for the value: leaving the field with it unchanged commits nothing.
    @State private var shown = ""
    @FocusState private var isEditing: Bool

    public init(_ title: Text, processors: Binding<Int>, in range: ClosedRange<Int>) {
        self.title = title
        value = .processors(processors, range)
    }

    public init(_ title: Text, size: Binding<UInt64>, in range: ClosedRange<UInt64>, step: UInt64 = 1 << 30) {
        self.title = title
        value = .size(size, range, step: max(step, 1))
    }

    public var body: some View {
        switch value {
        case .processors(let count, let range):
            LabeledContent {
                HStack {
                    Text(verbatim: count.wrappedValue.formatted())
                        .foregroundStyle(.primary)
                        .accessibilityHidden(true)
                    Stepper(value: count, in: range) {
                        title
                    }
                    .labelsHidden()
                    .accessibilityValue(Text(verbatim: Self.processors(count.wrappedValue)))
                }
            } label: {
                title
            }
        case .size(let size, let range, let step):
            LabeledContent {
                HStack {
                    TextField(text: $text, label: { title })
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(maxWidth: 80)
                        .focused($isEditing)
                        .onSubmit { commit(size, in: range) }
                        .accessibilityValue(Text(verbatim: Self.spoken(text)))
                    Text("GB", bundle: .module)
                        .foregroundStyle(.primary)
                        .accessibilityHidden(true)
                    Stepper {
                        title
                    } onIncrement: {
                        size.wrappedValue = Self.stepped(size.wrappedValue, up: true, step: step, in: range)
                    } onDecrement: {
                        size.wrappedValue = Self.stepped(size.wrappedValue, up: false, step: step, in: range)
                    }
                    .labelsHidden()
                    .accessibilityValue(Text(verbatim: Formats.size(size.wrappedValue)))
                }
            } label: {
                title
            }
            .onAppear { show(size.wrappedValue) }
            .onChange(of: size.wrappedValue) { _, new in
                if !isEditing || text == shown { show(new) }
            }
            .onChange(of: isEditing) { _, editing in
                if !editing { commit(size, in: range) }
            }
        }
    }

    private func commit(_ size: Binding<UInt64>, in range: ClosedRange<UInt64>) {
        let value = Self.committed(text, shown: shown, to: size.wrappedValue, in: range)
        if value != size.wrappedValue { size.wrappedValue = value }
        show(value)
    }

    private func show(_ value: UInt64) {
        text = Formats.sizeField(value)
        shown = text
    }

    // The value a size field holds once it commits: what was typed, within the range, or the value it had when the
    // text is unchanged or does not read as a size.
    nonisolated static func committed(
        _ text: String, shown: String, to value: UInt64, in range: ClosedRange<UInt64>
    ) -> UInt64 {
        guard text != shown, let typed = Formats.size(parsing: text) else { return value }
        return clamped(typed, in: range)
    }

    // The field's text as VoiceOver reads it, with its unit while it reads as a size.
    nonisolated static func spoken(_ text: String) -> String {
        Formats.size(parsing: text).map { Formats.size($0) } ?? text
    }

    nonisolated static func processors(_ count: Int) -> String {
        String(localized: "\(count) CPUs", bundle: .module, comment: "A machine's processors, as VoiceOver reads them")
    }

    // To the next whole step up or down, so that 7.5 GB steps to 8 GB and to 7 GB.
    nonisolated static func stepped(_ value: UInt64, up: Bool, step: UInt64, in range: ClosedRange<UInt64>) -> UInt64 {
        let below = value / step * step
        let next =
            if up {
                below + step
            } else if below < value {
                below
            } else {
                below >= step ? below - step : 0
            }
        return clamped(next, in: range)
    }

    nonisolated static func clamped(_ value: UInt64, in range: ClosedRange<UInt64>) -> UInt64 {
        min(max(value, range.lowerBound), range.upperBound)
    }
}
