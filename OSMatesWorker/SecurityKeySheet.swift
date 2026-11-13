import AppKit
import LocalAuthentication
import OSMatesApplication
import OSMatesDomain
import OSMatesHypervisor
import OSMatesInterface
import OSMatesPlatform
import OSMatesSecurityKey
import OSMatesStorage
import SwiftUI
import os

// The machine's security key: its passkeys sealed in the bundle by this Mac's Secure Enclave, and CTAPHID on the
// engine's USB device (ADR-0199).
enum SecurityKeys {
    static func maker(questions: SecurityKeyQuestions) -> HypervisorEngine.SecurityKeyMaker {
        { spec, file in
            do {
                let authenticator = try SecurityKeyAuthenticator(
                    machine: spec.name, enclave: SystemSecureEnclave(), consent: questions,
                    storage: FileSecurityKeyStorage(file: file))
                return CTAPHIDDevice(handler: authenticator)
            } catch {
                throw SecurityKeyError.notOpened(machine: spec.name, reason: String(describing: error))
            }
        }
    }
}

// Each question on the machine's window, which comes forward for it; Touch ID or the Mac's password after the person
// chooses. Nothing but the person at the Mac answers: no tool, agent or guest reaches the sheet.
final class SecurityKeyQuestions: SecurityKeyConsent, Sendable {
    private let window: @MainActor @Sendable () -> NSWindow?

    init(window: @escaping @MainActor @Sendable () -> NSWindow?) {
        self.window = window
    }

    func ask(_ question: SecurityKeyQuestion) async -> SecurityKeyAnswer {
        let sheet = await MainActor.run { SecurityKeySheet(question) }
        let window = window
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                Task { @MainActor in
                    sheet.begin(on: window()) { continuation.resume(returning: $0) }
                }
            }
        } onCancel: {
            Task { @MainActor in sheet.end() }
        }
    }
}

// One question: a sheet on the window, or a window of its own for a machine without one.
@MainActor
final class SecurityKeySheet {
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "security-key")
    private let question: SecurityKeyQuestion
    private var answered: ((SecurityKeyAnswer) -> Void)?
    private var shown: NSWindow?
    private var controller: NSHostingController<SecurityKeyQuestionView>?
    private var context: LAContext?
    private var ended = false

    init(_ question: SecurityKeyQuestion) {
        self.question = question
    }

    func begin(on parent: NSWindow?, answered: @escaping (SecurityKeyAnswer) -> Void) {
        // The key gave up before the sheet showed.
        guard !ended else {
            answered(.timedOut)
            return
        }
        self.answered = answered
        let controller = NSHostingController(rootView: view(isVerifying: false))
        controller.sizingOptions = .preferredContentSize
        self.controller = controller
        let window = NSWindow(contentViewController: controller)
        window.title = SecurityKeyWords.title(question.purpose)
        shown = window
        NSApp.activate()
        if let parent {
            parent.beginSheet(window)
        } else {
            window.center()
            window.makeKeyAndOrderFront(nil)
        }
        Self.logger.notice("The security key of \(self.question.machine, privacy: .public) asks the person")
    }

    // The key's time ran out, or the guest cancelled.
    func end() {
        ended = true
        context?.invalidate()
        finish(.timedOut)
    }

    private func view(isVerifying: Bool) -> SecurityKeyQuestionView {
        SecurityKeyQuestionView(
            question: question, isVerifying: isVerifying, cancel: { [weak self] in self?.finish(.declined) },
            confirm: { [weak self] account in self?.verify(account) })
    }

    private func verify(_ account: Int?) {
        guard answered != nil, context == nil else { return }
        let context = LAContext()
        self.context = context
        controller?.rootView = view(isVerifying: true)
        // The panel's Cancel is the person's no; a failed Touch ID or password counts against the key's retries.
        // The reply holds the sheet until it comes; finish lets the context go.
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: SecurityKeyWords.reason(question)) {
            success, error in
            let cancelled = (error as? LAError).map { [.userCancel, .systemCancel, .appCancel].contains($0.code) }
            let answer: SecurityKeyAnswer =
                success ? .confirmed(account: account) : cancelled == true ? .declined : .notVerified
            Task { @MainActor in self.finish(answer) }
        }
    }

    private func finish(_ answer: SecurityKeyAnswer) {
        guard let answered else { return }
        self.answered = nil
        context = nil
        if let shown {
            if let parent = shown.sheetParent {
                parent.endSheet(shown)
            } else {
                shown.orderOut(nil)
            }
        }
        shown = nil
        controller = nil
        answered(answer)
    }
}
