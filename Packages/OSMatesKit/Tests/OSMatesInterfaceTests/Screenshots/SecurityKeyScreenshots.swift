import Foundation
import OSMatesDomain
import OSMatesInterface
import OSMatesTesting
import SwiftUI
import Testing

// The security key's sheet on the machine window (ADR-0199): new, so it has no before image.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct SecurityKeyScreenshots {
    let screenshots = Screenshots()
    static let size = CGSize(width: 440, height: 260)
    static let small = CGSize(width: 380, height: 300)

    static let questions: [(String, SecurityKeyQuestion.Purpose)] = [
        ("register", .register(site: "webauthn.io", account: "alice")),
        ("sign-in", .signIn(site: "webauthn.io", accounts: ["alice"])),
        ("sign-in-accounts", .signIn(site: "webauthn.io", accounts: ["bob", "alice", ""])),
        ("manage", .manage),
        ("erase", .erase),
    ]

    @Test func sheet() async throws {
        let shots = LibraryShots(screenshots: screenshots, surface: "security-key")
        for (state, purpose) in Self.questions {
            let question = SecurityKeyQuestion(machine: "win11", purpose: purpose)
            let view = SecurityKeyQuestionView(question: question, isVerifying: false, cancel: {}, confirm: { _ in })
            try await shots.expect(view, state, size: Self.size)
            try await shots.expect(view, state, small: true, size: Self.small)
        }
        let waiting = SecurityKeyQuestionView(
            question: SecurityKeyQuestion(machine: "win11", purpose: .register(site: "webauthn.io", account: nil)),
            isVerifying: true, cancel: {}, confirm: { _ in })
        try await shots.expect(waiting, "verifying", size: Self.size)
    }
}
