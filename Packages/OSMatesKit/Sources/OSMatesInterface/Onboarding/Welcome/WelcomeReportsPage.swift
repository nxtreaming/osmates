import OSMatesPresentation
import SwiftUI

// Page 5: the two report switches of Settings > Privacy, off until turned on, in its words, and the links to the
// privacy policy and the terms (ADR-0236 point 11, ADR-0126).
struct WelcomeReportsPage: View {
    let reports: ReportsModel
    let handlers: WelcomeHandlers

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            WelcomeHeader(
                title: WelcomeWords.reportsTitle, lead: "\(ReportWords.optIn) \(ReportWords.contents)")
            if handlers.isBeta {
                WelcomeBody(ReportWords.betaRequest)
                    .accessibilityIdentifier("welcome.reports.beta")
            }
            VStack(alignment: .leading, spacing: 12) {
                WelcomeReportBox(
                    isOn: Binding(
                        get: { reports.sendsCrashReports },
                        set: { on in Task { await reports.setCrashReports(on) } }),
                    title: ReportWords.crashReports, detail: ReportWords.crashReportsDetail,
                    identifier: "welcome.reports.crash")
                WelcomeReportBox(
                    isOn: Binding(
                        get: { reports.sendsUsageStatistics },
                        set: { on in Task { await reports.setUsageStatistics(on) } }),
                    title: ReportWords.usageStatistics, detail: ReportWords.usageStatisticsDetail,
                    identifier: "welcome.reports.usage")
            }
            .padding(.top, 4)
            VStack(alignment: .leading, spacing: 8) {
                WelcomeFooter(
                    handlers.updatesItself ? WelcomeWords.reportsFooter : WelcomeWords.reportsFooterWithoutUpdates)
                HStack(spacing: 16) {
                    Link(destination: handlers.privacyPolicy) {
                        Text(verbatim: WelcomeWords.privacyPolicy)
                    }
                    .accessibilityIdentifier("welcome.reports.privacyPolicy")
                    Link(destination: handlers.termsOfService) {
                        Text(verbatim: WelcomeWords.termsOfService)
                    }
                    .accessibilityIdentifier("welcome.reports.terms")
                }
                .font(.callout)
            }
        }
    }
}

// A checkbox reads its title, then its detail as the hint.
struct WelcomeReportBox: View {
    @Binding var isOn: Bool
    let title: String
    let detail: String
    let identifier: String

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: title)
                WelcomeFooter(detail)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: title))
            .accessibilityHint(Text(verbatim: detail))
        }
        .toggleStyle(.checkbox)
        .accessibilityIdentifier(identifier)
    }
}
