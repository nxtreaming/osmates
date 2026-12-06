import AppKit
import OSMatesPresentation
import SwiftUI

// The Welcome window's content: one page at a time in a 480-point column of a 640-point window as tall as the page,
// Back in the title bar and the floating bar at the bottom (ADR-0236, visual-design §2, §3). The app owns the scene,
// its sheets and what Done opens.
public struct WelcomeWindowView: View {
    public static let width: CGFloat = 640
    static let columnWidth: CGFloat = 480
    static let glyphSize: CGFloat = 20

    let journey: WelcomeJourney
    let handlers: WelcomeHandlers
    // A screenshot's stand-in for the screen's height.
    let availableHeight: CGFloat?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityPrefersCrossFadeTransitions) private var prefersCrossFade
    // The page on screen, which follows the journey's with a push in the direction it went.
    @State private var shown: WelcomeJourney.Page?
    @State private var forward = true
    @State private var pageHeight: CGFloat = 0
    @State private var barHeight: CGFloat = 0
    @State private var position = ScrollPosition(edge: .top)

    public init(journey: WelcomeJourney, handlers: WelcomeHandlers, availableHeight: CGFloat? = nil) {
        self.journey = journey
        self.handlers = handlers
        self.availableHeight = availableHeight
    }

    public var body: some View {
        Group {
            if scrolls {
                ScrollView {
                    column
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollPosition($position)
                // On macOS 27.0.1 the automatic style draws nothing under the bar; soft draws the fade.
                .scrollEdgeEffectStyle(.soft, for: .bottom)
                .safeAreaBar(edge: .bottom) { bar }
                .frame(height: maximumHeight)
            } else {
                // A scroll view around a page that fits draws bands at both bars in an inactive window.
                column
                    .safeAreaBar(edge: .bottom) { bar }
            }
        }
        .frame(width: Self.width)
        .fixedSize(horizontal: false, vertical: true)
        // Hidden while the page fits; while it scrolls, the system's background keeps the page from under Back.
        .toolbarBackgroundVisibility(scrolls ? .automatic : .hidden, for: .windowToolbar)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    Task { await journey.back() }
                } label: {
                    Label(WelcomeWords.back, systemImage: "chevron.backward")
                }
                .keyboardShortcut("[", modifiers: .command)
                // Present and off on the first page shown, so the title bar keeps its height.
                .disabled(!journey.buttons.canGoBack)
                .accessibilityIdentifier("welcome.back")
            }
        }
        .symbolEffectsRemoved(reduceMotion)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("welcome.window")
        .onChange(of: journey.page) { left, page in
            forward = Self.order(page) >= Self.order(left)
            Task { @MainActor in
                withAnimation(pageAnimation) { shown = page }
                position.scrollTo(edge: .top)
            }
        }
        .onChange(of: journey.notice) { _, notice in
            if let notice {
                AccessibilityNotification.Announcement(WelcomeWords.announcement(notice.announcement)).post()
            }
        }
        .onChange(of: journey.agents.apps.done?.id) {
            if let done = journey.agents.apps.done {
                AccessibilityNotification.Announcement(AgentAppWords.done(done)).post()
            }
        }
    }

    private var page: WelcomeJourney.Page {
        shown ?? journey.page
    }

    private var column: some View {
        ZStack(alignment: .top) {
            WelcomePage(page: page, journey: journey, handlers: handlers, windowHeight: pageHeight + barHeight)
                .id(page)
                .transition(pageTransition)
                .frame(width: Self.columnWidth, alignment: .leading)
        }
        .padding(.top, 12)
        .padding(.bottom, 28)
        .frame(maxWidth: .infinity)
        // The first page waits for the agent apps and osmatesd's listing, which decide it.
        .opacity(journey.isReady ? 1 : 0)
        .overlay {
            if !journey.isReady {
                ProgressView()
                    .accessibilityLabel(Text(verbatim: WelcomeWords.windowTitle))
            }
        }
        .onGeometryChange(for: CGFloat.self) {
            $0.size.height
        } action: {
            pageHeight = $0
        }
    }

    private var bar: some View {
        WelcomeButtonBar(
            buttons: journey.buttons, status: status,
            primary: {
                Task {
                    if let exit = await journey.primary() {
                        handlers.finished(exit)
                    }
                }
            },
            secondary: { Task { await journey.secondary() } },
            show: { Task { await journey.showFirstMachine() } }
        )
        .frame(width: Self.width)
        .disabled(!journey.isReady)
        .onGeometryChange(for: CGFloat.self) {
            $0.size.height
        } action: {
            barHeight = $0
        }
    }

    // Page 2's wait for Login Items, or the first machines from page 3 on; the last page shows them itself.
    private var status: WelcomeButtonBar.Status {
        if page == .service, journey.service.state == .waitingForApproval {
            return .approval
        }
        let creations = WelcomeCreation.shown(journey.machine.creations)
        guard page != .finish, page != .start, page != .service, !creations.isEmpty else { return .none }
        return .creations(creations)
    }

    // The screen's height under the title bar, less a margin; a taller page scrolls.
    private var maximumHeight: CGFloat {
        availableHeight ?? ((NSScreen.main?.visibleFrame.height ?? 900) - 92)
    }

    private var scrolls: Bool {
        pageHeight > 0 && pageHeight + barHeight > maximumHeight
    }

    private var pageTransition: AnyTransition {
        if reduceMotion || prefersCrossFade { return .opacity }
        return .push(from: forward ? .trailing : .leading)
    }

    private var pageAnimation: Animation {
        reduceMotion || prefersCrossFade ? .easeInOut(duration: 0.2) : .smooth
    }

    private static func order(_ page: WelcomeJourney.Page) -> Int {
        WelcomeJourney.Page.allCases.firstIndex(of: page) ?? 0
    }
}

// One page, named by its title for VoiceOver.
struct WelcomePage: View {
    let page: WelcomeJourney.Page
    let journey: WelcomeJourney
    let handlers: WelcomeHandlers
    let windowHeight: CGFloat

    var body: some View {
        Group {
            switch page {
            case .start: WelcomeStartPage(journey: journey, icon: handlers.appIcon)
            case .service: WelcomeServicePage(service: journey.service)
            case .machine: WelcomeMachinePage(journey: journey, handlers: handlers)
            case .account:
                if let account = journey.account {
                    WelcomeAccountPage(account: account, manageMacs: handlers.manageMacs)
                }
            case .reports: WelcomeReportsPage(reports: journey.reports, handlers: handlers)
            case .agents: WelcomeAgentsPage(agents: journey.agents, windowHeight: windowHeight)
            case .finish: WelcomeFinishPage(journey: journey, handlers: handlers)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("welcome.page.\(Self.identifier(page))")
    }

    static func identifier(_ page: WelcomeJourney.Page) -> String {
        switch page {
        case .start: "start"
        case .service: "service"
        case .machine: "machine"
        case .account: "account"
        case .reports: "reports"
        case .agents: "agents"
        case .finish: "finish"
        }
    }
}
