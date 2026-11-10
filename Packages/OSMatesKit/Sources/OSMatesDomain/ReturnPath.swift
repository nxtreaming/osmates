import Foundation

// Files of a workspace that can run something on the Mac once its diff is applied there (ADR-0082 point 10).
public enum ReturnPathGroup: String, Codable, Hashable, Sendable, CaseIterable {
    case hooks
    case git
    case agents
    case ci
    case editorAndShell = "editor-and-shell"
    case build
}

// A pattern matches a path ignoring case, at any depth unless it begins with `/`. `*` stays within a name, `**` takes
// any number of names.
public enum ReturnPathRules {
    public static let table: [(group: ReturnPathGroup, patterns: [String])] = [
        (
            .hooks,
            [
                ".husky/**", ".githooks/**", ".pre-commit-config.yaml", "lefthook.yml", "lefthook.yaml",
                ".lefthook.yml", "lefthook-local.yml", ".lefthook/**",
            ]
        ),
        (.git, [".gitattributes", ".gitmodules", ".lfsconfig"]),
        (
            .agents,
            [
                "CLAUDE.md", "CLAUDE.local.md", ".claude/**", "AGENTS.md", "GEMINI.md", ".gemini/**", ".mcp.json",
                ".cursor/**", ".cursorrules", ".windsurfrules", ".codex/**", ".vscode/mcp.json",
                ".github/copilot-instructions.md", ".github/instructions/**", ".github/prompts/**",
            ]
        ),
        (
            .ci,
            [
                "/.github/workflows/**", "/.github/actions/**", "/.gitlab-ci.yml", "/.circleci/**", "/Jenkinsfile",
                "/azure-pipelines.yml", "/.buildkite/**", "/bitbucket-pipelines.yml", "/.travis.yml", "/.drone.yml",
            ]
        ),
        (
            .editorAndShell,
            [
                ".vscode/tasks.json", ".vscode/launch.json", ".vscode/settings.json", ".idea/**", ".zed/**",
                "*.code-workspace", ".devcontainer/**", ".envrc", ".mise.toml", "mise.toml", ".tool-versions",
            ]
        ),
        (
            .build,
            [
                "Makefile", "GNUmakefile", "*.mk", "package.json", ".npmrc", ".yarnrc", ".yarnrc.yml",
                ".yarn/releases/**", ".yarn/plugins/**", ".pnpmfile.cjs", "bunfig.toml", "deno.json", "deno.jsonc",
                "Cargo.toml", "build.rs", ".cargo/config", ".cargo/config.toml", "rust-toolchain",
                "rust-toolchain.toml", "setup.py", "setup.cfg", "pyproject.toml", "conftest.py", "*.gradle",
                "*.gradle.kts", "gradle/wrapper/**", "gradlew", "mvnw", ".mvn/**", "pom.xml", "Package.swift",
                "Podfile", "Gemfile", "Rakefile", "Vagrantfile", "*.xcodeproj/project.pbxproj",
                "*.xcodeproj/xcshareddata/xcschemes/*.xcscheme", "*.xcworkspace/xcshareddata/xcschemes/*.xcscheme",
                "CMakeLists.txt", "*.cmake", "meson.build", "BUILD", "BUILD.bazel", "WORKSPACE", ".bazelrc",
                "justfile", "Taskfile.yml", "Taskfile.yaml", "compose.yaml", "compose.yml", "docker-compose.yml",
                "docker-compose.yaml",
            ]
        ),
    ]

    // A share carries the repository's real .git, which a workspace never brings back (ADR-0168): its hooks, its
    // configuration, a submodule's, and a .git file that names another repository.
    public static let gitFolder: [(group: ReturnPathGroup, patterns: [String])] = [
        (.hooks, [".git/hooks/**", ".git/modules/**/hooks/**"]),
        (
            .git,
            [
                ".git", ".git/config", ".git/config.worktree", ".git/modules/**/config",
                ".git/modules/**/config.worktree",
            ]
        ),
    ]

    // `hooksPath` is the push's core.hooksPath inside the tree, relative to it, which counts as hooks too.
    public static func groups(of path: String, hooksPath: String? = nil) -> [ReturnPathGroup] {
        groups(of: path, hooksPaths: hooksPath.map { [$0] } ?? [], in: table)
    }

    // A writable share's: the table, the git folder's rows, and every repository's core.hooksPath inside the share,
    // each relative to the share's folder.
    public static func shareGroups(of path: String, hooksPaths: [String] = []) -> [ReturnPathGroup] {
        let groups = groups(of: path, hooksPaths: hooksPaths, in: table + gitFolder)
        return ReturnPathGroup.allCases.filter(groups.contains)
    }

    private static func groups(
        of path: String, hooksPaths: [String], in rows: [(group: ReturnPathGroup, patterns: [String])]
    ) -> [ReturnPathGroup] {
        let names = path.lowercased().split(separator: "/").map(String.init)
        var groups: [ReturnPathGroup] = []
        if hooksPaths.contains(where: { matches("/" + $0.trimmingCharacters(in: ["/"]) + "/**", names) }) {
            groups.append(.hooks)
        }
        for (group, patterns) in rows where !groups.contains(group) {
            if patterns.contains(where: { matches($0, names) }) {
                groups.append(group)
            }
        }
        return groups
    }

    // A link's: the rules a path below it would match, of those that start at the link or above it. A link at
    // `.vscode` or `.git/hooks` leads the Mac's editor or git to what it names; `Makefile`, which matches anywhere,
    // does not count.
    public static func shareGroups(below path: String, hooksPaths: [String] = []) -> [ReturnPathGroup] {
        let names = path.lowercased().split(separator: "/").map(String.init)
        var groups: Set<ReturnPathGroup> = []
        for hooks in hooksPaths {
            let parts = hooks.lowercased().split(separator: "/").map(String.init)
            if parts.starts(with: names) || names.starts(with: parts) {
                groups.insert(.hooks)
            }
        }
        for (group, patterns) in table + gitFolder where !groups.contains(group) {
            if patterns.contains(where: { leads($0, names) }) {
                groups.insert(group)
            }
        }
        return ReturnPathGroup.allCases.filter(groups.contains)
    }

    static func leads(_ pattern: String, _ names: [String]) -> Bool {
        let parts = pattern.lowercased().split(separator: "/").map(String.init)
        if pattern.hasPrefix("/") { return leads(parts[...], names[...]) }
        return names.indices.contains { leads(parts[...], names[$0...]) }
    }

    // `names` taken whole by the pattern's first parts, with parts left for what is below.
    private static func leads(_ parts: ArraySlice<String>, _ names: ArraySlice<String>) -> Bool {
        guard let name = names.first else { return !parts.isEmpty }
        guard let part = parts.first else { return false }
        if part == "**" {
            return leads(parts.dropFirst(), names) || leads(parts, names.dropFirst())
        }
        guard matchName(Array(part.unicodeScalars)[...], Array(name.unicodeScalars)[...]) else { return false }
        return leads(parts.dropFirst(), names.dropFirst())
    }

    static func matches(_ pattern: String, _ names: [String]) -> Bool {
        let rooted = pattern.hasPrefix("/")
        let parts = pattern.lowercased().split(separator: "/").map(String.init)
        if rooted { return match(parts[...], names[...]) }
        return names.indices.contains { match(parts[...], names[$0...]) }
    }

    private static func match(_ parts: ArraySlice<String>, _ names: ArraySlice<String>) -> Bool {
        guard let part = parts.first else { return names.isEmpty }
        if part == "**" {
            return (names.startIndex...names.endIndex).contains { match(parts.dropFirst(), names[$0...]) }
        }
        guard let name = names.first, matchName(Array(part.unicodeScalars)[...], Array(name.unicodeScalars)[...])
        else { return false }
        return match(parts.dropFirst(), names.dropFirst())
    }

    private static func matchName(_ pattern: ArraySlice<Unicode.Scalar>, _ name: ArraySlice<Unicode.Scalar>) -> Bool {
        guard let first = pattern.first else { return name.isEmpty }
        if first == "*" {
            return (name.startIndex...name.endIndex).contains { matchName(pattern.dropFirst(), name[$0...]) }
        }
        guard let character = name.first, character == first else { return false }
        return matchName(pattern.dropFirst(), name.dropFirst())
    }

    // A first sieve for a share's scan, which meets hundreds of thousands of names: a file can match a share's rule
    // only when its name is a pattern's last name, ends as a `*` pattern does, or a folder above it is the name a
    // `/**` pattern ends under. `shareGroups` decides.
    public static let shareSieve = ReturnPathSieve(patterns: (table + gitFolder).flatMap(\.patterns))
}

public struct ReturnPathSieve: Sendable {
    private let lastNames: Set<String>
    private let endings: [String]
    private let folders: Set<String>
    // The names and `*` endings of every part but the last, which a link's name passes with.
    private let innerNames: Set<String>
    private let innerEndings: [String]

    public init(patterns: [String]) {
        var lastNames: Set<String> = []
        var endings: [String] = []
        var folders: Set<String> = []
        var innerNames: Set<String> = []
        var innerEndings: [String] = []
        for pattern in patterns {
            let parts = pattern.lowercased().split(separator: "/").map(String.init)
            guard let last = parts.last else { continue }
            for part in parts.dropLast() where part != "**" {
                if part.hasPrefix("*") {
                    innerEndings.append(String(part.dropFirst()))
                } else {
                    innerNames.insert(part)
                }
            }
            if last == "**" {
                for part in parts.dropLast() where !part.contains("*") {
                    folders.insert(part)
                }
            } else if last.hasPrefix("*"), !last.dropFirst().contains("*") {
                endings.append(String(last.dropFirst()))
            } else {
                lastNames.insert(last)
            }
        }
        self.lastNames = lastNames
        self.endings = endings
        self.folders = folders
        self.innerNames = innerNames
        self.innerEndings = innerEndings
    }

    // A link worth matching as a file or as the way to one.
    public func passes(link name: String, underNamedFolder: Bool) -> Bool {
        let lowered = name.lowercased()
        return passes(file: name, underNamedFolder: underNamedFolder) || innerNames.contains(lowered)
            || innerEndings.contains { lowered.hasSuffix($0) }
    }

    // A folder below which every file is worth matching.
    public func names(folder name: String) -> Bool {
        folders.contains(name.lowercased())
    }

    public func passes(file name: String, underNamedFolder: Bool) -> Bool {
        if underNamedFolder { return true }
        let lowered = name.lowercased()
        return lastNames.contains(lowered) || endings.contains { lowered.hasSuffix($0) }
    }
}

// Names that differ only in case or in Unicode normalization: one file on the Mac's default volumes, two in a Linux
// guest, which `git apply` on the Mac refuses (ADR-0082 point 10).
public enum WorkspaceCollisions {
    public static func find(_ paths: [String]) -> [WorkspaceReport.Collision] {
        // Swift's strings compare by canonical equivalence; the bytes tell the names apart.
        var byNormalization: [[UInt8]: Set<[UInt8]>] = [:]
        var byCase: [[UInt8]: Set<[UInt8]>] = [:]
        for path in paths {
            let bytes = Array(path.utf8)
            let normalized = Array(path.precomposedStringWithCanonicalMapping.utf8)
            byNormalization[normalized, default: []].insert(bytes)
            let folded = Array(
                path.precomposedStringWithCanonicalMapping.folding(options: [.caseInsensitive], locale: nil).utf8)
            byCase[folded, default: []].insert(normalized)
        }
        let decode = { (bytes: [UInt8]) in String(decoding: bytes, as: UTF8.self) }
        let normalization = byNormalization.values.filter { $0.count > 1 }.map { group in
            WorkspaceReport.Collision(paths: group.map(decode).sorted(by: Self.byBytes), by: .normalization)
        }
        let cases = byCase.values.filter { $0.count > 1 }.map { group in
            WorkspaceReport.Collision(paths: group.map(decode).sorted(by: Self.byBytes), by: .case)
        }
        return (cases + normalization).sorted { byBytes($0.paths[0], $1.paths[0]) }
    }

    static func byBytes(_ first: String, _ second: String) -> Bool {
        first.utf8.lexicographicallyPrecedes(second.utf8)
    }
}
