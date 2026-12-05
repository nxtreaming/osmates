import AppKit
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// Page 1: what the person came for, as three extra-large toggle tiles that VoiceOver reads as one radio group
// (visual-design §7, ADR-0236 point 4).
struct WelcomeStartPage: View {
    let journey: WelcomeJourney
    let icon: NSImage

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            WelcomeHeroHeader(title: WelcomeWords.windowTitle, lead: [WelcomeWords.startLead]) {
                Image(nsImage: icon)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: Self.iconSize, height: Self.iconSize)
            }
            Text(verbatim: WelcomeWords.goalQuestion)
                .font(.headline)
                .padding(.top, 28)
                .padding(.bottom, 12)
                .accessibilityHidden(true)
            WelcomeGoalTiles(journey: journey)
            WelcomeFooter(WelcomeWords.startFooter)
                .padding(.top, 12)
        }
    }

    // The one place the app introduces itself.
    static let iconSize: CGFloat = 96
}

struct WelcomeGoalTiles: View {
    @Bindable var journey: WelcomeJourney
    @FocusState private var focused: WelcomeGoal?
    // The widest label, a detail that wraps, which every tile's label takes, so the symbols and titles line up.
    @State private var labelWidth: CGFloat = 0

    var body: some View {
        VStack(spacing: 8) {
            ForEach(WelcomeGoal.allCases, id: \.self) { goal in
                Toggle(isOn: selection(goal)) {
                    HStack(spacing: 12) {
                        Image(systemName: WelcomeWords.symbol(of: goal))
                            .font(.title2)
                            .symbolRenderingMode(.hierarchical)
                            .frame(width: Self.symbolColumn)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: WelcomeWords.title(of: goal))
                                .font(.headline)
                            // The label's color: secondary on the selected fill is blue on blue.
                            Text(verbatim: WelcomeWords.detail(of: goal))
                                .font(.subheadline)
                                .lineLimit(nil)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "checkmark")
                            .font(.headline)
                            .symbolEffect(.drawOn, isActive: journey.goal != goal)
                    }
                    .padding(.vertical, 6)
                    .frame(minWidth: labelWidth, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.width
                    } action: { width in
                        labelWidth = max(labelWidth, width)
                    }
                }
                .focused($focused, equals: goal)
            }
        }
        .toggleStyle(.button)
        .buttonBorderShape(.roundedRectangle)
        .buttonSizing(.flexible)
        .controlSize(.extraLarge)
        .defaultFocus($focused, journey.goal)
        .onKeyPress(keys: [.upArrow, .downArrow]) { press in
            let goals = WelcomeGoal.allCases
            guard let index = goals.firstIndex(of: journey.goal) else { return .ignored }
            let next = press.key == .upArrow ? max(index - 1, 0) : min(index + 1, goals.count - 1)
            journey.goal = goals[next]
            focused = goals[next]
            return .handled
        }
        .accessibilityRepresentation {
            Picker(selection: $journey.goal) {
                ForEach(WelcomeGoal.allCases, id: \.self) { goal in
                    Text(verbatim: WelcomeWords.title(of: goal))
                        .tag(goal)
                        .accessibilityHint(Text(verbatim: WelcomeWords.detail(of: goal)))
                        .accessibilityIdentifier("welcome.goal.\(goal.rawValue)")
                }
            } label: {
                Text(verbatim: WelcomeWords.goalQuestion)
            }
            .pickerStyle(.radioGroup)
        }
    }

    // The same width for each tile's symbol, so the three titles line up.
    private static let symbolColumn: CGFloat = 32

    // Exclusive: clicking the selected tile keeps it.
    private func selection(_ goal: WelcomeGoal) -> Binding<Bool> {
        Binding {
            journey.goal == goal
        } set: { isOn in
            if isOn {
                journey.goal = goal
            }
        }
    }
}
