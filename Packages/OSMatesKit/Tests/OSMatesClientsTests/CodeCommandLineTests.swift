import Foundation
import OSMatesClients
import OSMatesDomain
import Testing

// What `osmates code` prints of a refusal and of the machine it opens (ADR-0163).
@Suite struct CodeCommandLineTests {
    @Test func refusalsSayWhatToDo() {
        #expect(
            CodeCommandLine.refusal(.otherFolder(machine: "dev", folder: "/x"))
                == "dev holds the workspace of /x. Open that with `osmates code /x`, or leave out --vm to make a "
                + "machine for this folder.")
        #expect(CodeCommandLine.refusal(.noSession("dev")).contains("no snapshot of an `osmates code` session"))
        #expect(
            CodeCommandLine.refusal(.invalidName("a/b", .separator)).contains("A name can't have a slash or a colon."))
    }

    @Test func saysTheNetworkIsTheSandboxsAndHowToSignInWithASubscription() throws {
        let lines = CodeCommandLine.network(CodeCommandLine.sandboxEgress, machine: "web-code", agent: .claude)
        #expect(lines.first?.hasPrefix("Network: the agent sandbox's allowlist: npm, PyPI") == true)
        #expect(lines.first?.hasSuffix("Nothing else, not this Mac or your local network.") == true)
        #expect(
            lines.last == "To sign in to Claude Code with a subscription instead of an API key, allow its sign-in: "
                + "`osmates vm egress web-code --allow claude.ai --allow platform.claude.com`.")

        var signedIn = CodeCommandLine.sandboxEgress
        signedIn.rules += CodingAgent.codex.signInRules
        let widened = CodeCommandLine.network(signedIn, machine: "web-code", agent: .codex)
        #expect(widened.count == 1 && widened[0].hasSuffix("; and auth.openai.com, chatgpt.com."))
        let other = try EgressPolicy(mode: .allowlist, rules: [EgressRule("pypi.org")])
        #expect(
            CodeCommandLine.network(other, machine: "web-code", agent: .claude).first
                == "Network: an allowlist of 1 rule; `osmates vm egress web-code` lists them.")
        #expect(
            CodeCommandLine.network(.open, machine: "web-code", agent: .codex)
                == ["Network: open. Anything in web-code reaches the internet and your local network."])
        #expect(
            CodeCommandLine.network(.blocked, machine: "web-code", agent: .claude).first?.contains("preset:models")
                == true)
    }

    static let since = Date(timeIntervalSince1970: 1_800_000_000)

    static func granted(
        _ name: String, agent: CodingAgent, on machine: String, expiry: CredentialExpiry = .at(since + 86_400)
    ) -> CredentialSummary {
        let definition = CredentialDefinition(
            name: name, uses: [agent.apiKeyUse], variable: agent.apiKeyVariable, createdAt: since)
        let grant = CredentialGrant(
            credential: definition.id, placeholder: "osm_" + String(repeating: "c", count: 32), grantedAt: since,
            expiry: expiry)
        return CredentialSummary(
            definition,
            grants: [CredentialGrantSummary(machine: machine, machineID: VirtualMachineID(), grant: grant, at: since)])
    }

    @Test func saysTheKeyStaysOnTheMacWhenTheOpenGrantedIt() throws {
        let lines = CodeCommandLine.credentials(
            .grant(CredentialGrantRequest(credential: "anthropic", machine: "web-code"), allowing: []),
            granted: Self.granted("anthropic", agent: .claude, on: "web-code"),
            agent: .claude, machine: "web-code")
        #expect(
            lines == [
                "Credentials: Claude Code gets a placeholder in $ANTHROPIC_API_KEY, and OSMates puts credential "
                    + "anthropic's key in its place on the way to api.anthropic.com. The key stays in this Mac's "
                    + "Keychain. The grant lasts until 2027-01-16T08:00:00Z, and each open renews it."
            ])
        let api = try EgressRule("api.openai.com")
        let widened = CodeCommandLine.credentials(
            .grant(CredentialGrantRequest(credential: "openai", machine: "web-code"), allowing: [api]),
            granted: Self.granted("openai", agent: .codex, on: "web-code"), allowed: [api], agent: .codex,
            machine: "web-code")
        #expect(widened.count == 2 && widened.last == "Allowed api.openai.com in web-code's network access.")
    }

    @Test func saysAGrantThePersonMadeStaysAsTheyMadeIt() {
        let made = Self.granted("anthropic", agent: .claude, on: "web-code", expiry: .machineStop)
        #expect(
            CodeCommandLine.credentials(.kept(made), granted: made, agent: .claude, machine: "web-code").first?
                .hasSuffix(
                    "The key stays in this Mac's Keychain. Your grant lasts until the machine stops, and opens "
                        + "leave it as it is.") == true)
    }

    @Test func saysTheAPIsHostWasAllowedWhenTheGrantThenFailed() throws {
        let lines = CodeCommandLine.credentials(
            .failed("The Keychain refused the credential: locked."), granted: nil,
            allowed: [try EgressRule("api.anthropic.com")], agent: .claude, machine: "dev")
        #expect(
            Array(lines.dropFirst()) == [
                "OSMates couldn't grant a credential for it: The Keychain refused the credential: locked.",
                "Allowed api.anthropic.com in dev's network access.",
            ])
    }

    @Test func withoutACredentialSaysTheKeyStaysInTheMachineAndHowToAddOne() {
        let claude = CodeCommandLine.credentials(
            .none(name: "anthropic"), granted: nil, agent: .claude, machine: "web-code")
        #expect(
            claude == [
                "Credentials: Claude Code keeps your API key (ANTHROPIC_API_KEY) or sign-in inside web-code, where "
                    + "anything that runs there can read it.",
                "To keep an API key on this Mac instead, add it once, and the next open grants it: `osmates credential "
                    + "add anthropic --host api.anthropic.com --header x-api-key --variable ANTHROPIC_API_KEY`.",
            ])
        let codex = CodeCommandLine.credentials(
            .none(name: "openai-2"), granted: nil, agent: .codex, machine: "web-code")
        #expect(
            codex.last?.hasSuffix(
                "`osmates credential add openai-2 --host api.openai.com --header Authorization --prefix 'Bearer ' "
                    + "--variable OPENAI_API_KEY`.") == true)
        #expect(CodeCommandLine.shares([], machine: "web-code") == nil)
    }

    @Test func saysWhyACredentialWasNotGrantedAndWhatFixesIt() {
        let cases: [(CodeCredential, String)] = [
            (
                .unusable(credential: "key", .otherVariable(nil)),
                "Credential key goes to api.anthropic.com in header x-api-key, but under no variable, not "
                    + "$ANTHROPIC_API_KEY: `osmates credential change key --variable ANTHROPIC_API_KEY`, then open again."
            ),
            (
                .unusable(credential: "anthropic", .notForHarness),
                "Credential anthropic holds $ANTHROPIC_API_KEY but doesn't go to api.anthropic.com in header "
                    + "x-api-key, where Claude Code sends the key: `osmates credential change anthropic --host "
                    + "api.anthropic.com --header x-api-key` sends it there instead, and asks for the key again."
            ),
            (
                .unusable(credential: "anthropic", .blocked),
                "Credential anthropic can't be granted while dev's network access is blocked."
            ),
            (
                .unusable(credential: "anthropic", .refused(.hostNotAllowed(CredentialHost(name: "llm.example.com")))),
                "Credential anthropic goes to llm.example.com, which dev's network access doesn't allow: "
                    + "`osmates vm egress dev --allow llm.example.com`, then open again."
            ),
            (
                .failed("The Keychain refused the credential: locked."),
                "OSMates couldn't grant a credential for it: The Keychain refused the credential: locked."
            ),
        ]
        for (credential, reason) in cases {
            let lines = CodeCommandLine.credentials(credential, granted: nil, agent: .claude, machine: "dev")
            #expect(lines.count == 2 && lines[0].contains("inside dev, where anything that runs there can read it."))
            #expect(lines.last == reason)
        }
        let open = CodeCommandLine.credentials(
            .unusable(credential: "anthropic", .refused(.unfiltered)), granted: nil, agent: .claude, machine: "dev")
        #expect(
            open.last?.hasSuffix(
                "`osmates vm egress dev --mode allowlist --allow preset:packages --allow preset:github --allow "
                    + "preset:models`, then `osmates vm restart dev`.") == true)
    }
}
