import CryptoKit
import Foundation
import OSMatesDomain
import Testing

// `osmates license` on the Debug build, which trusts the test key the issuer's golden files are signed with; the
// person's License default is put back after each test (ADR-0095 point 9).
extension IntegrationTests {
    @Suite(.timeLimit(.minutes(2))) struct License {
        let environment = IntegrationEnvironment.current
        static let fixtures = IntegrationEnvironment.repository.appending(
            path: "Packages/OSMatesKit/Tests/OSMatesLicensingTests/Fixtures")
        static let defaults = URL(filePath: "/usr/bin/defaults")
        // golden.json's period_end and exp for golden-paid.
        static let paidThrough = Date(timeIntervalSince1970: 4_070_908_800)
        static let validUntil = Date(timeIntervalSince1970: 4_073_500_800)

        struct Shown: Decodable {
            struct Details: Decodable {
                var id: String
                var licensee: String
                var seats: Int
                var paidThrough: Date
                var validUntil: Date
                var standing: String
            }

            var license: Details?
            var managed: Bool
            var problem: String?
        }

        func shown(_ environment: IntegrationEnvironment) throws -> Shown {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return try decoder.decode(
                Shown.self, from: Data(environment.run(environment.cli, "license", "--json").utf8))
        }

        func withoutLicense(_ environment: IntegrationEnvironment, _ body: () throws -> Void) throws {
            try #require(
                !CFPreferencesAppValueIsForced("License" as CFString, "com.osmates.OSMates" as CFString),
                "A configuration profile sets the License key on this Mac.")
            let earlier = try? environment.run(Self.defaults, "read", "com.osmates.OSMates", "License")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            _ = try? environment.run(Self.defaults, "delete", "com.osmates.OSMates", "License")
            defer {
                if let earlier {
                    _ = try? environment.run(
                        Self.defaults, "write", "com.osmates.OSMates", "License", "-string", earlier)
                } else {
                    _ = try? environment.run(Self.defaults, "delete", "com.osmates.OSMates", "License")
                }
            }
            try body()
        }

        @Test func installsShowsAndRemovesAFileWithTheCLI() throws {
            let environment = try #require(environment)
            try withoutLicense(environment) {
                #expect(try shown(environment).license == nil)
                #expect(
                    try environment.run(environment.cli, "license")
                        == "No license file on this Mac. OSMates works the same without one.\n")

                let golden = Self.fixtures.appending(path: "golden-paid.osmateslicense")
                try environment.run(environment.cli, "license", "install", golden.path)

                let installed = try shown(environment)
                let license = try #require(installed.license)
                #expect(license.id == "5d1c2b7e-4f3a-4e8b-9c6d-0a1b2c3d4e5f")
                #expect(license.licensee == "Acme Test")
                #expect(license.seats == 3)
                #expect(license.standing == "paid")
                #expect(license.paidThrough == Self.paidThrough)
                #expect(license.validUntil == Self.validUntil)
                #expect(!installed.managed)
                #expect(installed.problem == nil)
                let date = Date.FormatStyle.dateTime.day().month(.wide).year()
                #expect(
                    try environment.run(environment.cli, "license", "show")
                        == "Licensed to: Acme Test\nPeople: 3\nPaid through: \(Self.paidThrough.formatted(date))\n"
                        + "Valid until: \(Self.validUntil.formatted(date))\n")
                let stored = try environment.run(Self.defaults, "read", "com.osmates.OSMates", "License")
                #expect(
                    stored.trimmingCharacters(in: .whitespacesAndNewlines)
                        == (try String(contentsOf: golden, encoding: .utf8)).trimmingCharacters(in: .newlines))

                try environment.run(environment.cli, "license", "remove")
                #expect(
                    try environment.run(environment.cli, "license", "--json")
                        == "{\n  \"license\" : null,\n  \"managed\" : false,\n  \"problem\" : null\n}\n")
            }
        }

        // The default as a profile's pasted value keeps it, with the file's newline; a value that isn't a file is a
        // problem the command shows, and exits 0.
        @Test func showsAStoredValueAndItsProblem() throws {
            let environment = try #require(environment)
            try withoutLicense(environment) {
                let golden = Self.fixtures.appending(path: "golden-paid.osmateslicense")
                try environment.run(
                    Self.defaults, "write", "com.osmates.OSMates", "License", "-string",
                    String(contentsOf: golden, encoding: .utf8))
                #expect(try shown(environment).license?.paidThrough == Self.paidThrough)

                try environment.run(
                    Self.defaults, "write", "com.osmates.OSMates", "License", "-string", "signed.elsewhere")
                let refused = try shown(environment)
                #expect(refused.license == nil)
                #expect(!refused.managed)
                #expect(refused.problem == "The file isn't a license file.")
                #expect(try environment.run(environment.cli, "license") == "The file isn't a license file.\n")
            }
        }

        @Test func refusesAFileSignedByAnotherKey() throws {
            let environment = try #require(environment)
            try withoutLicense(environment) {
                try environment.run(
                    environment.cli, "license", "install",
                    Self.fixtures.appending(path: "golden-paid.osmateslicense").path)
                let header = #"{"alg":"Ed25519","kid":"osmates-9","typ":"osmates-license+jwt"}"#
                let claims =
                    #"{"iss":"https://osmates.com","sub":"0b0e5a52-3c1e-4d0f-9a43-2f7d7c8e9b10","iat":1793145600,"#
                    + #""exp":4073500800,"licensee":"Someone Else","seats":9,"period_end":4070908800}"#
                let input = Base64URL.encode(Data(header.utf8)) + "." + Base64URL.encode(Data(claims.utf8))
                let signature = try Curve25519.Signing.PrivateKey().signature(for: Data(input.utf8))
                let file = FileManager.default.temporaryDirectory.appending(
                    path: "other-\(UUID().uuidString).osmateslicense")
                try Data((input + "." + Base64URL.encode(signature) + "\n").utf8).write(to: file)
                defer { try? FileManager.default.removeItem(at: file) }

                let refused = try IntegrationEnvironment.finished(environment.cli, ["license", "install", file.path])

                #expect(refused.status == 1)
                #expect(refused.errors.contains("unknown key"))
                #expect(try shown(environment).license?.licensee == "Acme Test")
            }
        }
    }
}
