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
        #expect(CodeCommandLine.refusal(.invalidName("A")).contains("lowercase letters, digits and hyphens"))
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

    @Test func saysTheKeyStaysInTheMachine() {
        let line = CodeCommandLine.credentials(.claude, machine: "web-code")
        #expect(line.contains("ANTHROPIC_API_KEY") && line.contains("inside web-code"))
        #expect(line.contains("OSMates can't keep it on the Mac yet."))
        #expect(CodeCommandLine.shares([], machine: "web-code") == nil)
    }
}
