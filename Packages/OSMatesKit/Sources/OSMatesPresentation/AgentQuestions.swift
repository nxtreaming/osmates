import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// A question that waits for the person: this Mac's, or a paired Mac's with that Mac (ADR-0151 point 7).
public struct WaitingQuestion: Identifiable, Hashable, Sendable {
    public var question: ApprovalRequest
    public var mac: RemoteDeviceID?
    public var macName: String?

    public init(_ question: ApprovalRequest, mac: RemoteDeviceID? = nil, macName: String? = nil) {
        self.question = question
        self.mac = mac
        self.macName = macName
    }

    public var id: String {
        Self.id(question.id, mac: mac)
    }

    static func id(_ question: ApprovalID, mac: RemoteDeviceID?) -> String {
        "\(mac?.description ?? "")/\(question)"
    }

    public var link: URL {
        mac.map { RemoteApprovalLink(mac: $0, question: question.id).url } ?? question.id.url
    }
}

// The one a link or Answer… asked for comes first (ADR-0077 point 7, ADR-0151 point 7, ADR-0155 point 11).
@MainActor
@Observable
public final class AgentQuestions {
    public let approvals: ApprovalModel
    public let remoteMacs: RemoteMacsModel
    // Some of the Agent Question window is on screen; a minimized one is not (ADR-0111 point 5).
    public var isOnScreen = false
    // Why Don't Allow from a question's notification was not taken, which its window shows until the next answer
    // (B-D21).
    public private(set) var refusals: [WaitingQuestion.ID: Explanation] = [:]
    private var requested: WaitingQuestion.ID?

    public init(approvals: ApprovalModel, remoteMacs: RemoteMacsModel) {
        self.approvals = approvals
        self.remoteMacs = remoteMacs
    }

    public var all: [WaitingQuestion] {
        let questions = MenuBarContent.questions(of: approvals, remoteMacs).map { found in
            WaitingQuestion(
                found.request, mac: found.mac,
                macName: found.mac.flatMap { mac in remoteMacs.macs.first { $0.id == mac }?.name })
        }
        guard let requested, let first = questions.first(where: { $0.id == requested }) else { return questions }
        return [first] + questions.filter { $0.id != requested }
    }

    public var current: WaitingQuestion? {
        all.first
    }

    public var others: Int {
        max(0, all.count - 1)
    }

    // Answer… in Permissions: that question comes first. One no longer open changes nothing.
    @discardableResult
    public func show(_ question: WaitingQuestion) -> Bool {
        guard all.contains(where: { $0.id == question.id }) else { return false }
        requested = question.id
        if question.mac == nil {
            approvals.show(question.question.id)
        } else {
            remoteMacs.open(question.link)
        }
        return true
    }

    // osmates://approval/<id> or osmates://mac/<Mac>/approval/<id>; a question no longer open changes nothing.
    @discardableResult
    public func open(_ url: URL) -> Bool {
        let found: WaitingQuestion?
        if let id = ApprovalID(url: url) {
            found = all.first { $0.mac == nil && $0.question.id == id }
        } else if let link = RemoteApprovalLink(url: url) {
            found = all.first { $0.mac == link.mac && $0.question.id == link.question }
        } else {
            found = nil
        }
        return found.map(show) ?? false
    }

    // Through the Mac that asked; a Mac no longer paired cannot be answered.
    public func answer(_ question: WaitingQuestion, with answer: ApprovalAnswer) async throws {
        refusals[question.id] = nil
        if let mac = question.mac {
            guard let model = remoteMacs.approvals[mac] else {
                throw ServiceError.remoteUnavailable("that Mac is no longer paired")
            }
            try await model.answer(question.question.id, with: answer)
        } else {
            try await approvals.answer(question.question.id, with: answer)
        }
        if requested == question.id {
            requested = nil
        }
    }

    // Don't Allow from a question's notification, by its link, this Mac's or a paired Mac's, with no window open. One
    // osmatesd or that Mac did not take is kept with why, for the window the caller opens then (B-D21).
    public func deny(_ link: URL) async -> Bool {
        let id: WaitingQuestion.ID
        let send: @MainActor () async throws -> Void
        if let question = ApprovalID(url: link) {
            id = WaitingQuestion.id(question, mac: nil)
            send = { [approvals] in try await approvals.answer(question, with: .deny) }
        } else if let remote = RemoteApprovalLink(url: link) {
            id = WaitingQuestion.id(remote.question, mac: remote.mac)
            send = { [remoteMacs] in try await remoteMacs.deny(remote) }
        } else {
            return false
        }
        do {
            try await send()
            refusals[id] = nil
            return true
        } catch {
            refusals[id] = Explanation(error)
            return false
        }
    }
}
