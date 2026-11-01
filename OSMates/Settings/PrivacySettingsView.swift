import OSMatesApplication
import OSMatesPresentation
import SwiftUI

// The two switches, both off until the person turns one on, when reports last went or why they wait, and Show Reports
// (ADR-0126 points 1, 10 and 12).
struct PrivacySettingsView: View {
    @Environment(ReportsModel.self) private var reports
    @State private var isShowingReports = false

    var body: some View {
        Form {
            Section {
                Toggle(
                    isOn: Binding(
                        get: { reports.sendsCrashReports },
                        set: { on in Task { await reports.setCrashReports(on) } })
                ) {
                    Text("Send crash reports")
                    Text("When an OSMates program crashes or the app stops responding.")
                }
                .accessibilityIdentifier("settings.reports.crash")
                Toggle(
                    isOn: Binding(
                        get: { reports.sendsUsageStatistics },
                        set: { on in Task { await reports.setUsageStatistics(on) } })
                ) {
                    Text("Send usage statistics")
                    Text(
                        "Once a day: versions, the Mac's model and memory, and counts of machines, starts and crashes.")
                }
                .accessibilityIdentifier("settings.reports.usage")
            } footer: {
                Text(
                    "Reports never name your machines, files or accounts, hold nothing from inside your machines, and carry no identifier. Turning a switch off deletes what wasn't sent."
                )
                .foregroundStyle(.secondary)
            }
            .disabled(!reports.canChange)
            Section {
                LabeledContent("Last sent") {
                    if let date = reports.lastSent {
                        Text(date, format: .dateTime)
                    } else {
                        Text("Nothing sent yet")
                    }
                }
                if let waiting = reports.waiting {
                    reason(waiting)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings.reports.waiting")
                }
                HStack {
                    Link("Privacy Policy", destination: HelpCommands.privacyPolicy)
                        .accessibilityIdentifier("settings.reports.privacy")
                    Spacer()
                    Button("Show Reports…") { isShowingReports = true }
                        .accessibilityIdentifier("settings.reports.show")
                }
            }
            if !reports.isAvailable {
                Section {
                    Text("This build doesn't send reports.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings.reports.unavailable")
                }
            } else if reports.isManagedOff {
                Section {
                    Text("Your organization turned reports off for this Mac.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings.reports.managed")
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $isShowingReports) {
            ReportsSheet()
                .environment(reports)
        }
        .task { await reports.reload() }
    }

    private func reason(_ waiting: ReportWaiting) -> Text {
        switch waiting {
        case .notTaken:
            Text(
                "Not sent yet: osmates.com doesn't take reports yet. OSMates keeps the newest and tries again tomorrow."
            )
        case .unreachable:
            Text("Not sent yet: osmates.com can't be reached. OSMates tries again tomorrow.")
        }
    }
}
