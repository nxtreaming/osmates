import Foundation
import OSMatesDomain
import Testing

// What a credential may be: its name, hosts, places, variable and value (ADR-0160).
@Suite struct CredentialTests {
    static let header = CredentialPlace.header(field: "Authorization", prefix: "Bearer ")

    static func use(_ host: String, _ place: CredentialPlace = header) throws -> CredentialUse {
        CredentialUse(host: try CredentialHost(parsing: host), place: place)
    }

    @Test(arguments: ["gh", "github-token", "a_b", "9lives", String(repeating: "a", count: 63)])
    func takesNames(_ name: String) throws {
        try Credential.validateName(name)
    }

    @Test(arguments: ["", "GH", "-gh", "_gh", "g h", "gh.token", "ghé", String(repeating: "a", count: 64)])
    func refusesNames(_ name: String) {
        #expect(throws: CredentialError.invalidName(name)) { try Credential.validateName(name) }
    }

    @Test func readsHostsInLowerCaseWithPort443UnlessGiven() throws {
        #expect(try CredentialHost(parsing: "API.GitHub.com") == CredentialHost(name: "api.github.com", port: 443))
        #expect(try CredentialHost(parsing: "registry.example.org:8443").port == 8443)
        #expect(try CredentialHost(parsing: "example.com.").name == "example.com")
        #expect(try CredentialHost(parsing: "xn--bcher-kva.example").name == "xn--bcher-kva.example")
        #expect(try CredentialHost(parsing: "api.github.com:443").description == "api.github.com")
        #expect(try CredentialHost(parsing: "example.com:8443").description == "example.com:8443")
        // A TLS server name, as the worker routes it and osmatesd checks it.
        #expect(CredentialHost.name(of: "API.Example.com.") == "api.example.com")
    }

    @Test(
        arguments: [
            ("*.github.com", CredentialError.HostProblem.wildcard),
            ("10.0.0.1", .ipAddress), ("[2001:db8::1]:443", .ipAddress), ("2001:db8::1", .ipAddress),
            ("bücher.example", .notASCII), ("my_host.example.com", .notAName), ("-a.example.com", .notAName),
            ("a-.example.com", .notAName), ("a..example.com", .notAName), ("intranet", .singleLabel),
            ("printer.local", .locallyServed), ("localhost", .singleLabel), ("api.localhost", .locallyServed),
            ("example.com:0", .port), ("example.com:65536", .port), ("example.com:+443", .port),
            ("example.com:", .port),
        ])
    func refusesHosts(_ text: String, _ problem: CredentialError.HostProblem) {
        #expect {
            try CredentialHost(parsing: text)
        } throws: { error in
            guard case CredentialError.invalidHost(_, let found) = error else { return false }
            return found == problem
        }
    }

    @Test(arguments: [
        "Host", "content-length", "Transfer-Encoding", "Connection", "Upgrade", "TE", "Trailer", "Keep-Alive",
        "Proxy-Authorization", "proxy-anything",
    ])
    func refusesFramingAndHopByHopFields(_ field: String) {
        #expect(throws: CredentialError.invalidPlace(.framingField(field))) {
            try CredentialPlace.header(field: field, prefix: nil).validate()
        }
    }

    @Test func takesPlacesAndRefusesTheirBadParts() throws {
        try CredentialPlace.header(field: "x-api-key", prefix: nil).validate()
        try Self.header.validate()
        try CredentialPlace.basic.validate()
        try CredentialPlace.query(parameter: "access_token").validate()
        #expect(throws: CredentialError.invalidPlace(.fieldName("x api"))) {
            try CredentialPlace.header(field: "x api", prefix: nil).validate()
        }
        #expect(throws: CredentialError.invalidPlace(.prefix(" Bearer"))) {
            try CredentialPlace.header(field: "Authorization", prefix: " Bearer").validate()
        }
        #expect(throws: CredentialError.invalidPlace(.prefix("Bearer\t"))) {
            try CredentialPlace.header(field: "Authorization", prefix: "Bearer\t").validate()
        }
        #expect(throws: CredentialError.invalidPlace(.parameter("key=1"))) {
            try CredentialPlace.query(parameter: "key=1").validate()
        }
    }

    @Test func takesOneToSixteenUsesEachOnItsOwnHost() throws {
        try Credential.validate([try Self.use("api.github.com"), try Self.use("github.com", .basic)])
        try Credential.validate((1...16).map { try Self.use("h\($0).example.com") })
        #expect(throws: CredentialError.noUses) { try Credential.validate([]) }
        #expect(throws: CredentialError.tooManyUses(17)) {
            try Credential.validate((1...17).map { try Self.use("h\($0).example.com") })
        }
        #expect(throws: CredentialError.repeatedHost("github.com")) {
            try Credential.validate([try Self.use("github.com"), try Self.use("GitHub.com:443", .basic)])
        }
        // Another port is another host.
        try Credential.validate([try Self.use("example.com"), try Self.use("example.com:8443")])
    }

    @Test func takesValuesOf8To8192Bytes() throws {
        let uses = [try Self.use("api.example.com")]
        try Credential.validateValue(Data(repeating: 0x61, count: 8), for: uses)
        try Credential.validateValue(Data(repeating: 0x61, count: 8192), for: uses)
        #expect(throws: CredentialError.valueTooShort(7)) {
            try Credential.validateValue(Data(repeating: 0x61, count: 7), for: uses)
        }
        #expect(throws: CredentialError.valueTooLong(8193)) {
            try Credential.validateValue(Data(repeating: 0x61, count: 8193), for: uses)
        }
    }

    // A field carries no control character, and its reader takes spaces off its ends; a query encodes every byte.
    @Test func refusesControlCharactersInAFieldButNotInAQuery() throws {
        let value = Data("abc\ndefgh".utf8)
        let query = [try Self.use("api.example.com", .query(parameter: "key"))]
        try Credential.validateValue(value, for: query)
        try Credential.validateValue(Data(" padded value ".utf8), for: query)
        for place in [Self.header, .basic] {
            #expect(throws: CredentialError.valueHasControlCharacters) {
                try Credential.validateValue(value, for: [try Self.use("api.example.com", place)])
            }
            #expect(throws: CredentialError.valueHasControlCharacters) {
                try Credential.validateValue(Data("abcdefgh\u{7F}".utf8), for: [try Self.use("api.example.com", place)])
            }
        }
        #expect(throws: CredentialError.valueHasOuterSpaces) {
            try Credential.validateValue(Data("abcdefgh ".utf8), for: [try Self.use("api.example.com")])
        }
        try Credential.validateValue(Data(" abcdefgh".utf8), for: [try Self.use("github.com", .basic)])
        #expect(throws: CredentialError.valueHasControlCharacters) {
            try Credential.validateValue(value, for: query + [try Self.use("github.com", .basic)])
        }
    }

    @Test func takesPortableVariablesButNotTheOnesProgramsNeed() throws {
        for name in ["GH_TOKEN", "_x", "a1"] {
            try Credential.validateVariable(name)
        }
        for name in ["", "1A", "A-B", "A B", String(repeating: "A", count: 129)] {
            #expect(throws: CredentialError.invalidVariable(name)) { try Credential.validateVariable(name) }
        }
        for name in ["PATH", "Path", "HOME", "NODE_EXTRA_CA_CERTS", "SystemRoot"] {
            #expect(throws: CredentialError.reservedVariable(name)) { try Credential.validateVariable(name) }
        }
    }

    // Uses always come with a value, so that no one without it points it at another host.
    @Test func aChangeOfUsesTakesAValue() throws {
        let uses = [try Self.use("api.example.com")]
        #expect(throws: CredentialError.usesNeedValue) { try CredentialChange(uses: uses).validate() }
        #expect(throws: CredentialError.nothingToChange) { try CredentialChange().validate() }
        try CredentialChange(uses: uses, value: true).validate()
        try CredentialChange(variable: .remove).validate()
        try CredentialChange(value: true).validate()
        #expect(throws: CredentialError.reservedVariable("PATH")) {
            try CredentialChange(variable: .set("PATH")).validate()
        }
    }

    @Test func aChangeAppliesItsPartsAndStampsTheTime() throws {
        let created = Date(timeIntervalSince1970: 1_790_000_000)
        let definition = CredentialDefinition(
            name: "gh", uses: [try Self.use("api.github.com")], variable: "GH_TOKEN", createdAt: created)
        let later = created.addingTimeInterval(60.7)
        let removed = CredentialChange(variable: .remove).applied(to: definition, at: later)
        #expect(removed.variable == nil && removed.uses == definition.uses && removed.id == definition.id)
        #expect(removed.changedAt == created.addingTimeInterval(60) && removed.createdAt == created)
        let moved = CredentialChange(uses: [try Self.use("github.com", .basic)], value: true).applied(to: definition)
        #expect(moved.uses == [try Self.use("github.com", .basic)] && moved.variable == "GH_TOKEN")
    }

    @Test func aSummaryHasTheDefinitionAndGrantsAndNoValue() throws {
        let definition = CredentialDefinition(name: "gh", uses: [try Self.use("api.github.com")])
        let summary = CredentialSummary(definition)
        #expect(summary.definition == definition)
        let encoded = String(decoding: try JSONEncoder().encode(summary), as: UTF8.self)
        #expect(!encoded.contains("value"))
        let labels = Set(Mirror(reflecting: summary).children.compactMap(\.label))
        #expect(labels == ["id", "name", "uses", "variable", "createdAt", "changedAt", "grants"])
    }

    @Test func aDefinitionValidatesItsParts() throws {
        try CredentialDefinition(name: "gh", uses: [try Self.use("api.github.com")], variable: "GH_TOKEN").validate()
        #expect(throws: CredentialError.invalidName("GH")) {
            try CredentialDefinition(name: "GH", uses: [try Self.use("api.github.com")]).validate()
        }
        #expect(throws: CredentialError.noUses) { try CredentialDefinition(name: "gh", uses: []).validate() }
    }

    // A grant needs a filtered run that lets a connection by name through to each host's port (ADR-0086 decision 8).
    @Test func aPolicyAllowsAHostByAnOpenModeOrANameRule() throws {
        let host = try CredentialHost(parsing: "api.github.com")
        #expect(EgressPolicy.open.allows(host))
        #expect(!EgressPolicy.blocked.allows(host))
        #expect(EgressPolicy(mode: .allowlist, rules: [try EgressRule("api.github.com")]).allows(host))
        #expect(EgressPolicy(mode: .allowlist, rules: [try EgressRule("*.github.com")]).allows(host))
        #expect(EgressPolicy(mode: .allowlist, rules: [try EgressRule("preset:github")]).allows(host))
        #expect(!EgressPolicy(mode: .allowlist, rules: [try EgressRule("github.com")]).allows(host))
        #expect(!EgressPolicy(mode: .allowlist, rules: [try EgressRule("api.github.com:80")]).allows(host))
        #expect(!EgressPolicy(mode: .allowlist, rules: [try EgressRule("udp api.github.com:443")]).allows(host))
        #expect(!EgressPolicy(mode: .allowlist, rules: [try EgressRule("140.82.112.0/20")]).allows(host))
        let custom = try CredentialHost(parsing: "registry.example.com:8443")
        #expect(!EgressPolicy(mode: .allowlist, rules: [try EgressRule("registry.example.com")]).allows(custom))
        #expect(EgressPolicy(mode: .allowlist, rules: [try EgressRule("registry.example.com:8443")]).allows(custom))
    }

    @Test func everyErrorSaysWhatToDo() {
        let errors: [CredentialError] = [
            .invalidName("X"), .invalidHost("*.a.com", .wildcard), .invalidPlace(.framingField("Host")), .noUses,
            .tooManyUses(17), .repeatedHost("a.com"), .invalidVariable("1"), .reservedVariable("PATH"),
            .valueTooShort(3), .valueTooLong(9000), .valueHasControlCharacters, .valueHasOuterSpaces,
            .nothingToChange, .usesNeedValue, .invalidExpiry("x"), .invalidPlaceholder("p"), .repeatedGrant("c"),
        ]
        for error in errors {
            #expect(!error.description.isEmpty && !error.description.contains("\u{2014}"), "\(error)")
        }
    }
}
