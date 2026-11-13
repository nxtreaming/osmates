import Foundation

// A harness `osmates code` installs from its vendor's npm package, on the sandbox's allowlist (ADR-0163).
public enum CodingAgent: String, Codable, Hashable, Sendable, CaseIterable {
    case claude
    case codex

    public var title: String {
        switch self {
        case .claude: "Claude Code"
        case .codex: "Codex CLI"
        }
    }

    // The program the session runs, which npm links into the account's ~/.local/bin.
    public var command: String { rawValue }

    public var package: String {
        switch self {
        case .claude: "@anthropic-ai/claude-code"
        case .codex: "@openai/codex"
        }
    }

    public var apiKeyVariable: String {
        switch self {
        case .claude: "ANTHROPIC_API_KEY"
        case .codex: "OPENAI_API_KEY"
        }
    }

    // Where the harness sends the key from its variable: the vendor's API, in the header the vendor's API reads.
    public var apiKeyUse: CredentialUse {
        switch self {
        case .claude:
            CredentialUse(
                host: CredentialHost(name: "api.anthropic.com"), place: .header(field: "x-api-key", prefix: nil))
        case .codex:
            CredentialUse(
                host: CredentialHost(name: "api.openai.com"), place: .header(field: "Authorization", prefix: "Bearer "))
        }
    }

    // The name a credential for the key gets, unless the person has one by that name.
    public var credentialName: String {
        switch self {
        case .claude: "anthropic"
        case .codex: "openai"
        }
    }

    // What a subscription's sign-in reaches from the machine, which the sandbox's allowlist leaves out.
    public var signInHosts: [String] {
        switch self {
        case .claude: ["claude.ai", "platform.claude.com"]
        case .codex: ["auth.openai.com", "chatgpt.com"]
        }
    }

    public var signInRules: [EgressRule] {
        signInHosts.compactMap { try? EgressRule($0) }
    }

    // Beside its API, what the harness's first start checks whatever the sign-in; it exits without them.
    public var startHosts: [String] {
        switch self {
        case .claude: ["platform.claude.com"]
        case .codex: []
        }
    }

    // As root: Debian's Node.js, npm and git, when one of them is missing; waiting for apt's lock, which the guest's own
    // daily upgrade may hold right after a boot.
    public static let systemScript = """
        set -eu
        for program in node npm git; do
            if ! command -v "$program" > /dev/null 2>&1; then
                export DEBIAN_FRONTEND=noninteractive
                apt-get -q -o DPkg::Lock::Timeout=300 update
                apt-get -q -y -o DPkg::Lock::Timeout=300 install --no-install-recommends nodejs npm git ca-certificates
                exit 0
            fi
        done

        """

    // As the account: the package under ~/.local, without sudo so that the harness updates itself; then its version.
    public var accountScript: String {
        """
        set -eu
        : "${HOME:=$(getent passwd "$(id -u)" | cut -d: -f6)}"
        export HOME PATH="$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin"
        if [ ! -x "$HOME/.local/bin/\(command)" ]; then
            npm config set prefix "$HOME/.local"
            npm install --global --no-fund --no-audit \(package)
        fi
        "$HOME/.local/bin/\(command)" --version

        """
    }
}
