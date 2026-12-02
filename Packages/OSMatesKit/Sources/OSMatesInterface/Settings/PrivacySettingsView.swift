import OSMatesApplication
import OSMatesPresentation
import SwiftUI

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
                        Text("This build doesn’t send reports.", bundle: .module)
                    } icon: {
                        Image(systemName: "info.circle")
                    }
                    .accessibilityIdentifier("settings.reports.unavailable")
                } else if reports.isManagedOff {
                    Label {
                        Text("Your organization turned reports off for this Mac.", bundle: .module)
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
                    Text(SettingsItem.crashReports.title)
                    Text("When an OSMates program crashes or the app stops responding.", bundle: .module)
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
                    Text(SettingsItem.usageStatistics.title)
                    Text(
                        "Once a day: versions, the Mac’s model and memory, and counts of machines, starts and crashes.",
                        bundle: .module
                    )
                    .foregroundStyle(.primary)
                }
                .disabled(!reports.canChange)
                .accessibilityIdentifier("settings.reports.usage")
                .settingsItem(.usageStatistics)
            } footer: {
                Text(
                    "Reports never name your machines, files or accounts, hold nothing from inside your machines, and carry no identifier. Turning a switch off deletes what wasn’t sent.",
                    bundle: .module
                )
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
