import Foundation
import OSMatesApplication
import OSMatesDomain

// The site keeps the user agent per token; the token never goes in Authorization (ADR-0154).
public final class URLSessionBetaService: BetaService {
    static let answerLimit = 4096

    // A redirected POST or DELETE would arrive as something else.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? {
            nil
        }
    }

    private struct Issued: Decodable {
        var token: String
        var name: String
    }

    private struct Me: Decodable {
        var name: String
        var access: BetaAccess
    }

    private struct Refusal: Decodable {
        var error: String
    }

    private let tokenURL: URL
    private let meURL: URL
    private let userAgent: String
    private let session: URLSession
    private let redirects = NoRedirects()

    public init(site: URL, version: String, configuration: URLSessionConfiguration = .ephemeral) {
        tokenURL = site.appending(path: "beta/api/token")
        meURL = site.appending(path: "beta/api/me")
        userAgent = "OSMates/\(version)"
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 30
        session = URLSession(configuration: configuration)
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func token(code: String, verifier: String) async throws -> BetaToken {
        var request = request("POST", tokenURL)
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(Self.form([("code", code), ("code_verifier", verifier)]).utf8)
        let (status, body) = try await answer(to: request)
        switch status {
        case 200:
            guard let issued = try? JSONDecoder().decode(Issued.self, from: body),
                let token = BetaToken(token: issued.token, name: issued.name)
            else { throw BetaServiceError.unreachable("its answer is not a token") }
            return token
        case 400:
            let refusal = try? JSONDecoder().decode(Refusal.self, from: body)
            throw refusal?.error == "invalid_grant" ? BetaServiceError.invalidGrant : .invalidRequest
        default:
            throw Self.failure(status)
        }
    }

    public func forget(token: String) async throws {
        var request = request("DELETE", tokenURL)
        request.setValue(token, forHTTPHeaderField: BetaToken.header)
        let (status, _) = try await answer(to: request)
        guard status == 204 else { throw Self.failure(status) }
    }

    public func membership(token: String) async throws -> BetaMembership {
        var request = request("GET", meURL)
        request.setValue(token, forHTTPHeaderField: BetaToken.header)
        let (status, body) = try await answer(to: request)
        guard status == 200 else { throw Self.failure(status) }
        guard let me = try? JSONDecoder().decode(Me.self, from: body), BetaMembership.isName(me.name) else {
            throw BetaServiceError.unreachable("its answer is not a tester's")
        }
        return BetaMembership(name: me.name, access: me.access)
    }

    private func request(_ method: String, _ url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 30)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    private func answer(to request: URLRequest) async throws -> (status: Int, body: Data) {
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: redirects)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else {
                throw BetaServiceError.unreachable("its answer is not HTTP")
            }
            var body = Data()
            for try await byte in bytes {
                body.append(byte)
                guard body.count <= Self.answerLimit else {
                    throw BetaServiceError.unreachable("its answer is past \(Self.answerLimit) bytes")
                }
            }
            return (http.statusCode, body)
        } catch let error as BetaServiceError {
            throw error
        } catch {
            throw BetaServiceError.unreachable(error.localizedDescription)
        }
    }

    static func failure(_ status: Int) -> BetaServiceError {
        switch status {
        case 401: .notConnected
        case 403: .notATester
        case 429: .slowDown
        case 503: .unavailable
        default: .unreachable("it answered \(status)")
        }
    }

    // application/x-www-form-urlencoded, every byte outside the unreserved characters escaped.
    static func form(_ fields: [(String, String)]) -> String {
        let unreserved = CharacterSet(
            charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return fields.map { name, value in
            "\(name)=\(value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")"
        }.joined(separator: "&")
    }
}
