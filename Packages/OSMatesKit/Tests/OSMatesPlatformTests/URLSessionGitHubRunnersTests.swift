import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesPlatform
import Synchronization
import Testing

// GitHub's REST API answers for one host per test, with the examples of GitHub's OpenAPI description
// (github/rest-api-description, `runner-jitconfig` and the endpoints' request example), and keeps each request.
final class GitHubStub: URLProtocol {
    struct Answer: Sendable {
        var status: Int
        var body = Data()
        var location: String?
    }

    struct Seen: Sendable {
        var method: String
        var path: String
        var headers: [String: String]
        var body: Data
    }

    private static let state = Mutex<(answers: [String: [Answer]], seen: [String: [Seen]])>(([:], [:]))

    static func api(answering answers: [Answer], path: String = "") -> URL {
        let host = "\(UUID().uuidString.lowercased()).test"
        state.withLock { $0.answers[host] = answers }
        return URL(string: "https://\(host)\(path)") ?? URL(filePath: "/")
    }

    static func seen(_ url: URL) -> [Seen] {
        state.withLock { $0.seen[url.host() ?? ""] ?? [] }
    }

    static var configuration: URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GitHubStub.self]
        return configuration
    }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host()?.hasSuffix(".test") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = request.url?.host() ?? ""
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                guard count > 0 else { break }
                body.append(contentsOf: buffer[..<count])
            }
            stream.close()
        }
        let seen = Seen(
            method: request.httpMethod ?? "", path: request.url?.path() ?? "",
            headers: request.allHTTPHeaderFields ?? [:], body: body)
        let answer = Self.state.withLock { state -> Answer in
            state.seen[host, default: []].append(seen)
            guard var answers = state.answers[host], !answers.isEmpty else { return Answer(status: 500) }
            let answer = answers.removeFirst()
            state.answers[host] = answers
            return answer
        }
        guard let url = request.url else { return }
        var headers = ["Content-Type": "application/json; charset=utf-8"]
        if let location = answer.location {
            headers["Location"] = "https://\(host)\(location)"
        }
        let response = HTTPURLResponse(
            url: url, statusCode: answer.status, httpVersion: "HTTP/1.1", headerFields: headers)
        if let response {
            if answer.location != nil, let target = URL(string: "https://\(host)\(answer.location ?? "")") {
                client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
                client?.urlProtocolDidFinishLoading(self)
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        }
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Suite(.timeLimit(.minutes(1))) struct URLSessionGitHubRunnersTests {
    let github = URLSessionGitHubRunners(version: "0.9.0", configuration: GitHubStub.configuration)
    let authorization = GitHubAuthorization(field: "Authorization", value: "Bearer github_pat_0123456789")

    static func fixture(_ name: String) throws -> Data {
        let url = try #require(Bundle.module.url(forResource: "Fixtures/github/\(name)", withExtension: "json"))
        return try Data(contentsOf: url)
    }

    static func object(_ data: Data) throws -> NSDictionary {
        try #require(try JSONSerialization.jsonObject(with: data) as? NSDictionary)
    }

    // POST /repos/{owner}/{repo}/actions/runners/generate-jitconfig with GitHub's headers and the request's example
    // body, and the 201 example read back.
    @Test func registersARepositorysJustInTimeRunner() async throws {
        let api = GitHubStub.api(answering: [.init(status: 201, body: try Self.fixture("generate-jitconfig-201"))])

        let runner = try await github.register(
            GitHubRunnerRegistration(
                api: api, scope: GitHubRunnerScope(owner: "octo-org", repository: "app"), name: "New runner",
                labels: ["self-hosted", "X64", "macOS", "no-gpu"], runnerGroup: 1, workFolder: "_work"),
            authorization: authorization)

        #expect(runner == GitHubJITRunner(id: 23, name: "New runner", encodedConfiguration: "abc123"))
        let request = try #require(GitHubStub.seen(api).first)
        #expect(request.method == "POST")
        #expect(request.path == "/repos/octo-org/app/actions/runners/generate-jitconfig")
        #expect(request.headers["Accept"] == "application/vnd.github+json")
        #expect(request.headers["X-GitHub-Api-Version"] == "2026-03-10")
        #expect(request.headers["Authorization"] == "Bearer github_pat_0123456789")
        #expect(request.headers["User-Agent"] == "OSMates/0.9.0")
        #expect(request.headers["Content-Type"] == "application/json")
        #expect(try Self.object(request.body) == Self.object(Self.fixture("generate-jitconfig-request")))
    }

    // An organization's runners, behind GitHub Enterprise Server's /api/v3; no work folder leaves the runner's own.
    @Test func registersAnOrganizationsRunnerOnEnterpriseServer() async throws {
        let api = GitHubStub.api(
            answering: [.init(status: 201, body: try Self.fixture("generate-jitconfig-201"))], path: "/api/v3")

        _ = try await github.register(
            GitHubRunnerRegistration(
                api: api, scope: GitHubRunnerScope(owner: "octo-org"), name: "linux-ci-0a1b2c3d",
                labels: ["self-hosted", "Linux", "ARM64"], runnerGroup: 3),
            authorization: authorization)

        let request = try #require(GitHubStub.seen(api).first)
        #expect(request.path == "/api/v3/orgs/octo-org/actions/runners/generate-jitconfig")
        let body = try Self.object(request.body)
        #expect(body["work_folder"] == nil)
        #expect(body["runner_group_id"] as? Int == 3)
        #expect(body["name"] as? String == "linux-ci-0a1b2c3d")
    }

    @Test func aRefusalCarriesGitHubsStatusAndMessage() async throws {
        let api = GitHubStub.api(answering: [.init(status: 422, body: try Self.fixture("validation-failed-422"))])

        await #expect(throws: GitHubRunnerError.refused(status: 422, message: "Validation Failed")) {
            try await github.register(
                GitHubRunnerRegistration(
                    api: api, scope: GitHubRunnerScope(owner: "octo-org", repository: "app"), name: "New runner",
                    labels: ["self-hosted"], runnerGroup: 1),
                authorization: authorization)
        }
    }

    @Test func anAnswerThatIsNoRunnerIsUnexpected() async throws {
        let api = GitHubStub.api(answering: [.init(status: 201, body: Data(#"{"runner":{"id":1}}"#.utf8))])

        await #expect(throws: GitHubRunnerError.self) {
            try await github.register(
                GitHubRunnerRegistration(
                    api: api, scope: GitHubRunnerScope(owner: "octo-org", repository: "app"), name: "x",
                    labels: ["self-hosted"], runnerGroup: 1),
                authorization: authorization)
        }
    }

    // A redirect would take the token elsewhere, so it is never followed.
    @Test func neverFollowsARedirect() async throws {
        let api = GitHubStub.api(answering: [.init(status: 307, location: "/elsewhere"), .init(status: 201)])

        await #expect(throws: GitHubRunnerError.self) {
            try await github.register(
                GitHubRunnerRegistration(
                    api: api, scope: GitHubRunnerScope(owner: "octo-org", repository: "app"), name: "x",
                    labels: ["self-hosted"], runnerGroup: 1),
                authorization: authorization)
        }
        #expect(GitHubStub.seen(api).count == 1)
    }

    // DELETE /repos/{owner}/{repo}/actions/runners/{runner_id}: 204, or 404 for a runner GitHub removed after its job.
    @Test func removesARunnerAndTakesOneGitHubRemovedAlready() async throws {
        let api = GitHubStub.api(
            answering: [
                .init(status: 204), .init(status: 404, body: try Self.fixture("not-found-404")),
                .init(status: 422, body: try Self.fixture("validation-failed-422")),
            ])
        let scope = GitHubRunnerScope(owner: "octo-org", repository: "app")

        try await github.remove(runner: 23, of: scope, at: api, authorization: authorization)
        try await github.remove(runner: 23, of: scope, at: api, authorization: authorization)
        await #expect(throws: GitHubRunnerError.refused(status: 422, message: "Validation Failed")) {
            try await github.remove(runner: 23, of: scope, at: api, authorization: authorization)
        }

        let requests = GitHubStub.seen(api)
        #expect(requests.map(\.method) == ["DELETE", "DELETE", "DELETE"])
        #expect(requests.first?.path == "/repos/octo-org/app/actions/runners/23")
        #expect(requests.first?.headers["Authorization"] == "Bearer github_pat_0123456789")
    }
}
