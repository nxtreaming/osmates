import OSMatesDomain
import OSMatesPresentation
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    // Exported by the app's Info.plist (ADR-0095 point 8).
    static let osmatesLicense = UTType(exportedAs: LicenseFile.typeIdentifier)
}

// Who pays, and the license file on this Mac. Nothing else in the app changes with a license: no sheet, alert,
// notification, badge or count of days (ADR-0095 point 7).
struct LicenseSettingsView: View {
    @Environment(LicenseModel.self) private var license
    @State private var isImporting = false
    @State private var isConfirmingRemoval = false

    var body: some View {
        Form {
            Section {
                Text(
                    "OSMates is free for personal, non-commercial use, non-profits and public or non-profit schools. Companies, government and self-employed people who use it for paid work pay per user for the builds from osmates.com."
                )
                .accessibilityIdentifier("settings.license.rule")
                Link("Pricing", destination: LicenseText.pricing)
                    .accessibilityIdentifier("settings.license.pricing")
            }
            Section {
                details
                if let refusal {
                    problem(refusal, id: "settings.license.refused")
                }
                HStack {
                    Spacer()
                    Button("Remove License") { isConfirmingRemoval = true }
                        .disabled(
                            license.state.isManaged || (license.state.license == nil && license.state.problem == nil)
                        )
                        .accessibilityIdentifier("settings.license.remove")
                    Button("Add License File…") { isImporting = true }
                        .disabled(license.state.isManaged)
                        .accessibilityIdentifier("settings.license.add")
                }
                if license.state.isManaged {
                    Text("Set by your organization.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("settings.license.managed")
                }
            } header: {
                Text("License")
            } footer: {
                Text("OSMates works the same with or without a license file, and never sends anything about it.")
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, !license.state.isManaged else { return false }
            Task { await license.install(fileAt: url) }
            return true
        }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.osmatesLicense]) { result in
            if case .success(let url) = result {
                Task { await license.install(fileAt: url) }
            }
        }
        .confirmationDialog("Remove the license file from this Mac?", isPresented: $isConfirmingRemoval) {
            Button("Remove", role: .destructive) { license.remove() }
        }
        .onAppear { license.reload() }
    }

    @ViewBuilder private var details: some View {
        if let current = license.state.license {
            LabeledContent("Licensed to") {
                Text(current.licensee).accessibilityIdentifier("settings.license.licensee")
            }
            LabeledContent("People") {
                Text(current.seats.formatted()).accessibilityIdentifier("settings.license.people")
            }
            if license.state.standing == .ended {
                LabeledContent("Ended") {
                    Text(LicenseText.date(current.expiresAt)).accessibilityIdentifier("settings.license.ended")
                }
            } else {
                LabeledContent("Paid through") {
                    Text(LicenseText.date(current.periodEnd)).accessibilityIdentifier("settings.license.paidThrough")
                }
                LabeledContent("Valid until") {
                    Text(LicenseText.date(current.expiresAt)).accessibilityIdentifier("settings.license.validUntil")
                }
            }
        } else if let stored = license.state.problem {
            problem(stored, id: "settings.license.problem")
        } else {
            Text("No license file on this Mac.")
                .accessibilityIdentifier("settings.license.none")
        }
    }

    // The footnote already says a managed file can't be changed here.
    private var refusal: LicenseError? {
        guard case .refused(let error) = license.lastChange, error != .managed else { return nil }
        return error
    }

    private func problem(_ error: LicenseError, id: String) -> some View {
        Label(LicenseText.problem(error), systemImage: "exclamationmark.triangle")
            .foregroundStyle(.red)
            .accessibilityIdentifier(id)
    }
}
