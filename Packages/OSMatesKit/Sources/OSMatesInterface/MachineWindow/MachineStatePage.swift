import AppKit
import OSMatesApplication
import OSMatesDomain
import OSMatesPresentation
import SwiftUI

// What a machine's window shows in the display's place while the machine is paused, and as its content once it stopped,
// failed or was suspended: why, and Start or Resume, which Return presses (ADR-0048). It is window content, so Full
// Keyboard Access reaches its buttons and VoiceOver reads it.
public struct MachineStatePage: View {
    public struct Content: Hashable, Sendable {
        public var symbol: String
        public var title: String
        public var description: String?
        // Start or Resume while the person may: none while the host holds the machine, or a stopped one does not start
        // again from its window.
        public var action: MachineAction?
        // A Start from the page waits for the machine to run in a new worker.
        public var isStarting: Bool
        // Why a start waits for a place, with Cancel Start (ADR-0104, ADR-0164).
        public var wait: String?

        // Nil for a machine that starts, runs or shuts down: the display shows then.
        public init?(
            _ report: MachineReport, traits: MachineTraits, machine: String, isStarting: Bool = false,
            wait: StartWait? = nil
        ) {
            let condition = MachineCondition(report, traits: traits)
            let phase = MachineStatus(condition).phase
            switch phase {
            case .paused(let reason):
                title = phase.title()
                description = Self.pause(reason)
            case .stopped:
                title = String(localized: "“\(machine)” Is Stopped", bundle: .module)
                description = nil
            case .failed:
                title = phase.title()
                description = report.detail
            case .suspended:
                title = String(localized: "“\(machine)” Is Suspended", bundle: .module)
                description = report.detail
            default:
                return nil
            }
            symbol = phase.symbolName
            action =
                MachineActions(condition).items(in: .stoppedPage).joined().first {
                    $0.action == .start || $0.action == .resume
                }?.action
            self.isStarting = isStarting
            // osmatesd words it (ADR-0104).
            self.wait = wait.map { "\($0.description)." }
        }

        // What holds the machine, then what it waits for.
        static func pause(_ reason: PauseReason?) -> String? {
            let held: String? =
                switch reason {
                case .volumeFull: String(localized: "The Mac’s disk is full.", bundle: .module)
                case .volumeLow: String(localized: "The Mac’s disk is nearly full.", bundle: .module)
                case .tpmStateUnsaved: String(localized: "The TPM cannot save its state.", bundle: .module)
                case .hostAsleep: String(localized: "The Mac is asleep.", bundle: .module)
                case .person, nil: nil
                }
            let parts = [held, MachineStatus.pausedDetail(reason)].compactMap(\.self)
            return parts.isEmpty ? nil : parts.joined(separator: " ")
        }
    }

    private let content: Content
    private let perform: (MachineAction) -> Void

    public init(_ content: Content, perform: @escaping (MachineAction) -> Void) {
        self.content = content
        self.perform = perform
    }

    // In a window too short for it, down to the smallest a machine's window takes, the page scrolls.
    public var body: some View {
        ViewThatFits(in: .vertical) {
            page
            ScrollView {
                // A long word would otherwise widen the page past the window.
                page.containerRelativeFrame(.horizontal)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.windowBackground)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("machine-page")
    }

    private var page: some View {
        ContentUnavailableView {
            Label {
                Text(verbatim: content.title)
            } icon: {
                Image(systemName: content.symbol)
            }
        } description: {
            let lines = [content.description, content.wait].compactMap(\.self)
            if !lines.isEmpty {
                Text(verbatim: lines.joined(separator: "\n"))
            }
        } actions: {
            // One view: the row of actions gives each the widest one's width, and two buttons cut the longer title.
            HStack {
                if content.wait != nil {
                    Button(MachineAction.cancelStart.title) { perform(.cancelStart) }
                        .accessibilityIdentifier("page.cancelStart")
                } else if let action = content.action {
                    Button(action.title) { perform(action) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(content.isStarting)
                        .accessibilityIdentifier("page.\(action.rawValue)")
                }
                if content.isStarting {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel(Text("Starting", bundle: .module))
                }
            }
        }
    }

    // The window keeps its frame, the page filling the display's place whatever its own size, and its own
    // title, subtitle and toolbar, which SwiftUI would otherwise take over as the window's content.
    @MainActor
    public static func hostingView(_ page: MachineStatePage) -> NSHostingView<MachineStatePage> {
        let view = NSHostingView(rootView: page)
        view.sizingOptions = []
        view.sceneBridgingOptions = []
        return view
    }
}
