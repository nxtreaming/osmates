import Foundation
import OSMatesApplication
import OSMatesDomain

// osmates.com's /api/reports/v1 over an ephemeral session: no cookies, no cache, no redirect, `OSMates/<version>` as the
// user agent, 30 seconds a request in all, and the discovery's answer read to 4 KiB at most (ADR-0126 point 10).
public final class URLSessionReportTransport: ReportTransport {
    // A redirected POST would come back as a GET of the discovery and read as stored; a 3xx is an answer of its own.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest
        ) async -> URLRequest? {
            nil
        }
    }

    private struct Discovery: Decodable {
        var schema: Int
        var accepts: [String]
        var maxBytes: Int
    }

    private let url: URL
    private let userAgent: String
    private let session: URLSession
    private let redirects = NoRedirects()

    public init(url: URL, version: String, configuration: URLSessionConfiguration = .ephemeral) {
        self.url = url
        userAgent = "OSMates/\(version)"
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 30
        session = URLSession(configuration: configuration)
    }

    deinit {
        session.invalidateAndCancel()
    }

    private func request(_ method: String) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 30)
        request.httpMethod = method
        request.httpShouldHandleCookies = false
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    public func endpoint() async -> ReportDiscovery {
        do {
            let (bytes, response) = try await session.bytes(for: request("GET"), delegate: redirects)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse else { return .unreachable("its answer is not HTTP") }
            switch http.statusCode {
            case 200:
                var data = Data()
                for try await byte in bytes {
                    data.append(byte)
                    guard data.count <= ReportLimits.discoveryBytes else {
                        return .unreachable("its answer is past \(ReportLimits.discoveryBytes) bytes")
                    }
                }
                guard let discovery = try? JSONDecoder().decode(Discovery.self, from: data),
                    discovery.schema == ReportEnvelope.schema, discovery.maxBytes > 0
                else { return .unreachable("its answer is not a discovery of schema \(ReportEnvelope.schema)") }
                return .accepts(
                    Set(discovery.accepts.compactMap(ReportKind.init(rawValue:))),
                    maxBytes: min(discovery.maxBytes, ReportLimits.maximumBytes))
            case 404: return .missing
            case 429, 503: return .wait(Self.retryAfter(http))
            default: return .unreachable("it answered \(http.statusCode)")
            }
        } catch {
            return .unreachable(error.localizedDescription)
        }
    }

    public func send(_ data: Data) async -> ReportSendOutcome {
        var request = request("POST")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = data
        do {
            let (bytes, response) = try await session.bytes(for: request, delegate: redirects)
            bytes.task.cancel()
            guard let http = response as? HTTPURLResponse else { return .unavailable("its answer is not HTTP") }
            switch http.statusCode {
            case 201: return .stored
            case 200: return .duplicate
            case 400, 413, 415: return .refused(http.statusCode)
            case 429, 503: return .wait(Self.retryAfter(http))
            default: return .unavailable("it answered \(http.statusCode)")
            }
        } catch {
            return .unavailable(error.localizedDescription)
        }
    }

    // Seconds, as the site sends it.
    static func retryAfter(_ response: HTTPURLResponse) -> Duration? {
        let seconds = response.value(forHTTPHeaderField: "Retry-After")?.trimmingCharacters(in: .whitespaces) ?? ""
        return seconds.isASCIIDigits() ? Int(seconds).map { .seconds($0) } : nil
    }
}
