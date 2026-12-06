import AppKit
import OSMatesDomain
import SwiftUI

// The pieces every welcome page is made of: a bold title, leading, then a secondary lead; the first and last pages
// center a hero above them (ADR-0231, ADR-0236).
struct WelcomeTitle: View {
    let text: String
    var centered = false
    @AccessibilityFocusState private var focused: Bool

    var body: some View {
        Text(verbatim: text)
            .font(.largeTitle.bold())
            .multilineTextAlignment(centered ? .center : .leading)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            .accessibilityHeading(.h1)
            // VoiceOver reads the new page's title as the page changes.
            .accessibilityFocused($focused)
            .onAppear { focused = true }
    }
}

struct WelcomeHeader: View {
    let title: String
    var lead: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            WelcomeTitle(text: title)
            if let lead {
                WelcomeLead(lead)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// Pages 1 and 7: the hero, then a centered title and lead, one sentence a line.
struct WelcomeHeroHeader<Hero: View>: View {
    let title: String
    var lead: [String] = []
    @ViewBuilder let hero: () -> Hero

    var body: some View {
        VStack(spacing: 8) {
            hero()
                .padding(.bottom, 8)
                .accessibilityHidden(true)
            WelcomeTitle(text: title, centered: true)
            if !lead.isEmpty {
                VStack(spacing: 0) {
                    ForEach(lead, id: \.self) { sentence in
                        WelcomeLead(sentence, centered: true)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .frame(maxWidth: .infinity)
    }
}

struct WelcomeLead: View {
    let text: String
    var centered = false

    init(_ text: String, centered: Bool = false) {
        self.text = text
        self.centered = centered
    }

    var body: some View {
        Text(verbatim: text)
            .font(.title3)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(centered ? .center : .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct WelcomeBody: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(verbatim: text)
            .font(.body)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct WelcomeFooter: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(verbatim: text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// A detail line in a columns form's value cell: its small ideal width keeps a long line from widening the form, and it
// wraps to the value column at layout.
struct WelcomeFormDetail: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(verbatim: text)
            .font(.callout)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(idealWidth: WelcomeWindowView.columnWidth / 2, maxWidth: .infinity, alignment: .leading)
    }
}

// A control and the line under it, in one value cell of a columns form.
struct WelcomeValueStack<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            content()
        }
        .padding(.bottom, 4)
    }
}

// A state reached: its check mark draws on as the state is reached in front of the person, and shows at once on a
// page that opens with it (visual-design §5.3).
struct WelcomeReachedLabel: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Label {
            Text(verbatim: text)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "checkmark.circle")
                .symbolRenderingMode(.hierarchical)
                .transition(.symbolEffect(.drawOn))
                .accessibilityHidden(true)
        }
    }
}

// A failure, a refusal or a service that doesn't answer, with the words carrying the meaning.
struct WelcomeProblem: View {
    let explanation: Explanation

    init(_ explanation: Explanation) {
        self.explanation = explanation
    }

    init(_ problem: String, suggestion: String? = nil) {
        explanation = Explanation(problem: HostText(host: problem), suggestion: suggestion)
    }

    var body: some View {
        ExplanationView(explanation)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
