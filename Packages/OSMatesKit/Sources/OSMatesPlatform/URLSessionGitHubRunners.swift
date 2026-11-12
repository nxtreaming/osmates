import Foundation
import OSMatesApplication
import OSMatesDomain

// GitHub's REST API for self-hosted runners, as docs.github.com/en/rest/actions/self-hosted-runners gives it for
// version 2026-03-10: "Create configuration for a just-in-time runner" and "Delete a self-hosted runner" of a
// repository or an organization (ADR-0184).
public final class URLSessionGitHubRunners: GitHubRunnerRegistry {
    public static let apiVersion = "2026-03-10"
    static let answerLimit = 64 * 1024
    static let longestMessage = 300

    // A redirect would take the token to wherever it points.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? {
            nil
        }
    }

    private struct Configuration: Encodable {
        var name: String
        var runnerGroupID: Int
        var labels: [String]
        var workFolder: String?

        enum CodingKeys: String, CodingKey {
            case name
            case runnerGroupID = "runner_group_id"
            case labels
            case workFolder = "work_folder"
        }
    }

    private struct Created: Decodable {
        struct Runner: Decodable {
            var id: Int
            var name: String
        }

        var runner: Runner
        var encodedJITConfig: String

        enum CodingKeys: String, CodingKey {
            case runner
            case encodedJITConfig = "encoded_jit_config"
        }
    }

    private struct Refusal: Decodable {
        var message: String?
    }

    private let userAgent: String
    private let session: URLSession
    private let redirects = NoRedirects()

    public init(version: String, configuration: URLSessionConfiguration = .ephemeral) {
        userAgent = "OSMates/\(version)"
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        session = URLSession(configuration: configuration)
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func register(_ registration: GitHubRunnerRegistration, authorization: GitHubAuthorization) async throws
        -> GitHubJITRunner
    {
        let url = registration.api.appending(path: registration.scope.runnersPath).appending(
            path: "generate-jitconfig")
        var request = request("POST", url, authorization)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(
            Configuration(
                name: registration.name, runnerGroupID: registration.runnerGroup, labels: registration.labels,
                workFolder: registration.workFolder))
        let (status, body) = try await answer(to: request)
        guard status == 201 else { throw Self.refusal(status, body) }
        let created: Created
        do {
            created = try JSONDecoder().decode(Created.self, from: body)
        } catch {
            throw GitHubRunnerError.unexpectedAnswer("its configuration is not a runner's: \(error)")
        }
        guard !created.encodedJITConfig.isEmpty, !created.encodedJITConfig.contains("\0") else {
            throw GitHubRunnerError.unexpectedAnswer("its configuration is empty")
        }
        return GitHubJITRunner(
            id: created.runner.id, name: created.runner.name, encodedConfiguration: created.encodedJITConfig)
    }

    public func remove(runner: Int, of scope: GitHubRunnerScope, at api: URL, authorization: GitHubAuthorization)
        async throws
    {
        let url = api.appending(path: scope.runnersPath).appending(path: String(runner))
        let (status, body) = try await answer(to: request("DELETE", url, authorization))
        // 404: GitHub removed it already, as it does an ephemeral runner after its job.
        guard status == 204 || status == 404 else { throw Self.refusal(status, body) }
    }

    private func request(_ method: String, _ url: URL, _ authorization: GitHubAuthorization) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 30)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue(Self.apiVersion, forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue(authorization.value, forHTTPHeaderField: authorization.field)
        return request
    }

    private func answer(to request: URLRequest) async throws -> (status: Int, body: Data) {
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: redirects)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else {
                throw GitHubRunnerError.unexpectedAnswer("it is not HTTP")
            }
            var body = Data()
            for try await byte in bytes {
                body.append(byte)
                guard body.count <= Self.answerLimit else {
                    throw GitHubRunnerError.unexpectedAnswer("it is past \(Self.answerLimit) bytes")
                }
            }
            return (http.statusCode, body)
        } catch let error as GitHubRunnerError {
            throw error
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled && Task.isCancelled {
            throw CancellationError()
        } catch {
            throw GitHubRunnerError.unreachable(error.localizedDescription)
        }
    }

    // GitHub's own message, without control characters and bounded.
    static func refusal(_ status: Int, _ body: Data) -> GitHubRunnerError {
        let message = (try? JSONDecoder().decode(Refusal.self, from: body))?.message ?? ""
        let printable = String(
            String.UnicodeScalarView(
                message.unicodeScalars.filter { !$0.properties.generalCategory.isControl }.prefix(longestMessage)))
        return .refused(status: status, message: printable)
    }
}

extension Unicode.GeneralCategory {
    fileprivate var isControl: Bool {
        switch self {
        case .control, .format, .lineSeparator, .paragraphSeparator: true
        default: false
        }
    }
}
