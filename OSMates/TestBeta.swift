#if DEBUG
    import Foundation
    import OSMatesApplication
    import OSMatesDomain

    // The UI tests' osmates.com, a folder in place of the site, the keychain and the browser (ADR-0154 point 12).
    enum TestBeta {
        static let folderKey = "TestBetaFolder"
        static let answerKey = "TestBetaAnswer"
        nonisolated static let token = "dGVzdC10b2tlbi1vZi10aGUtdWktdGVzdHMtMDEyMzQ1Njc"

        static func account() -> BetaAccount? {
            guard let path = UserDefaults.standard.string(forKey: folderKey) else { return nil }
            let folder = URL(filePath: path, directoryHint: .isDirectory)
            let answer = UserDefaults.standard.string(forKey: answerKey) ?? "code"
            return BetaAccount(
                site: URL(string: "https://osmates.invalid") ?? folder, service: Service(folder: folder),
                web: Browser(answer: answer),
                secrets: Secrets(folder: folder))
        }

        struct Service: BetaService {
            let folder: URL

            private struct Me: Decodable {
                var name: String
                var access: BetaAccess
            }

            private func me() -> Me? {
                (try? Data(contentsOf: folder.appending(path: "me.json")))
                    .flatMap { try? JSONDecoder().decode(Me.self, from: $0) }
            }

            func token(code: String, verifier: String) async throws -> BetaToken {
                guard let token = BetaToken(token: TestBeta.token, name: me()?.name ?? "tester") else {
                    throw BetaServiceError.invalidRequest
                }
                return token
            }

            func forget(token: String) async throws {
                let file = folder.appending(path: "forgotten")
                let earlier = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
                try Data((earlier + "forgotten\n").utf8).write(to: file)
            }

            func membership(token: String) async throws -> BetaMembership {
                guard let me = me() else { throw BetaServiceError.notConnected }
                return BetaMembership(name: me.name, access: me.access)
            }
        }

        struct Browser: WebAuthentication {
            let answer: String

            func authenticate(at url: URL, callback: BrowserCallback) async throws -> URL {
                let state =
                    URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?
                    .value ?? ""
                var components = URLComponents()
                components.scheme = BetaLink.callbackScheme
                components.host = "beta"
                components.path = "/linked"
                switch answer {
                case "cancel":
                    throw WebAuthenticationError.cancelled
                case "code":
                    components.queryItems = [
                        URLQueryItem(name: "code", value: TestBeta.token), URLQueryItem(name: "state", value: state),
                    ]
                default:
                    components.queryItems = [
                        URLQueryItem(name: "error", value: answer), URLQueryItem(name: "state", value: state),
                    ]
                }
                return components.url ?? url
            }
        }

        struct Secrets: SecretStore {
            let folder: URL

            func store(_ secret: String, for key: String) throws {
                try Data(secret.utf8).write(to: folder.appending(path: key))
            }

            func secret(for key: String) throws -> String? {
                (try? Data(contentsOf: folder.appending(path: key))).map { String(decoding: $0, as: UTF8.self) }
            }

            func removeSecret(for key: String) throws {
                try? FileManager.default.removeItem(at: folder.appending(path: key))
            }
        }
    }
#endif
