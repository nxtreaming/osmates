import OSMatesApplication
import OSMatesPresentation
import SwiftUI

// The two report switches and what was sent, in the welcome's words (ADR-0126, ADR-0232).
public struct PrivacySettingsView: View {
    @Environment(ReportsModel.self) private var reports
    @State private var showsReports = false
    let privacyPolicy: URL

    public init(privacyPolicy: URL) {
        self.privacyPolicy = privacyPolicy
    }

    public var body: some View {
        Form {
            Section {
                if !reports.isAvailable {
                    Label {
                        Text(verbatim: ReportWords.unavailable)
                    } icon: {
                        Image(systemName: "info.circle")
                    }
                    .accessibilityIdentifier("settings.reports.unavailable")
                } else if reports.isManagedOff {
                    Label {
                        Text(verbatim: ReportWords.managedOff)
                    } icon: {
                        Image(systemName: "lock")
                    }
                    .accessibilityIdentifier("settings.reports.managed")
                }
                Toggle(
                    isOn: Binding(
                        get: { reports.sendsCrashReports },
                        set: { on in Task { await reports.setCrashReports(on) } })
                ) {
                    Text(verbatim: ReportWords.crashReports)
                    Text(verbatim: ReportWords.crashReportsDetail)
                        .foregroundStyle(.primary)
                }
                .disabled(!reports.canChange)
                .accessibilityIdentifier("settings.reports.crash")
                .settingsItem(.crashReports)
                Toggle(
                    isOn: Binding(
                        get: { reports.sendsUsageStatistics },
                        set: { on in Task { await reports.setUsageStatistics(on) } })
                ) {
                    Text(verbatim: ReportWords.usageStatistics)
                    Text(verbatim: ReportWords.usageStatisticsDetail)
                        .foregroundStyle(.primary)
                }
                .disabled(!reports.canChange)
                .accessibilityIdentifier("settings.reports.usage")
                .settingsItem(.usageStatistics)
            } footer: {
                Text(verbatim: ReportWords.privacyFooter)
                    .foregroundStyle(.primary)
            }
            Section {
                LabeledContent {
                    Button {
                        showsReports = true
                    } label: {
                        Text("Show Reports…", bundle: .module)
                    }
                    .accessibilityIdentifier("settings.reports.show")
                } label: {
                    Text("Last sent", bundle: .module)
                    lastSent
                        .foregroundStyle(.primary)
                        .accessibilityIdentifier("settings.reports.lastSent")
                }
                if let waiting = reports.waiting {
                    Label {
                        reason(waiting)
                    } icon: {
                        Image(systemName: "clock")
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("settings.reports.waiting")
                }
            } footer: {
                Link(destination: privacyPolicy) {
                    Text("Privacy Policy", bundle: .module)
                }
                .accessibilityIdentifier("settings.reports.privacy")
            }
            .settingsItem(.sentReports)
        }
        .formStyle(.grouped)
        .sheet(isPresented: $showsReports) {
            ReportsSheet()
                .environment(reports)
        }
        .task { await reports.reload() }
    }

    private var lastSent: Text {
        if let date = reports.lastSent {
            Text(date, format: .dateTime)
        } else {
            Text("Nothing sent yet", bundle: .module)
        }
    }

    private func reason(_ waiting: ReportWaiting) -> Text {
        switch waiting {
        case .notTaken:
            Text(
                "Not sent yet: osmates.com doesn’t take reports yet. OSMates keeps the newest and tries again tomorrow.",
                bundle: .module)
        case .unreachable:
            Text("Not sent yet: osmates.com can’t be reached. OSMates tries again tomorrow.", bundle: .module)
        }
    }
}
