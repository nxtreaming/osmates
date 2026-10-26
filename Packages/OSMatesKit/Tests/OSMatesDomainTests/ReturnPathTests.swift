import Foundation
import Testing

@testable import OSMatesDomain

// The files a workspace's diff can run something on the Mac with once applied (ADR-0082 point 10).
@Suite struct ReturnPathTests {
    // A path each pattern of the table matches, for every row.
    static let samples: [String: String] = [
        ".husky/**": ".husky/pre-commit", ".githooks/**": ".githooks/post-merge",
        ".pre-commit-config.yaml": ".pre-commit-config.yaml", "lefthook.yml": "lefthook.yml",
        "lefthook.yaml": "lefthook.yaml", ".lefthook.yml": ".lefthook.yml", "lefthook-local.yml": "lefthook-local.yml",
        ".lefthook/**": ".lefthook/pre-push/run.sh", ".gitattributes": ".gitattributes", ".gitmodules": ".gitmodules",
        ".lfsconfig": ".lfsconfig", "CLAUDE.md": "CLAUDE.md", "CLAUDE.local.md": "CLAUDE.local.md",
        ".claude/**": ".claude/settings.json", "AGENTS.md": "AGENTS.md", "GEMINI.md": "GEMINI.md",
        ".gemini/**": ".gemini/settings.json", ".mcp.json": ".mcp.json", ".cursor/**": ".cursor/mcp.json",
        ".cursorrules": ".cursorrules", ".windsurfrules": ".windsurfrules", ".codex/**": ".codex/config.toml",
        ".vscode/mcp.json": ".vscode/mcp.json", ".github/copilot-instructions.md": ".github/copilot-instructions.md",
        ".github/instructions/**": ".github/instructions/a.md", ".github/prompts/**": ".github/prompts/b.md",
        "/.github/workflows/**": ".github/workflows/ci.yml", "/.github/actions/**": ".github/actions/x/action.yml",
        "/.gitlab-ci.yml": ".gitlab-ci.yml", "/.circleci/**": ".circleci/config.yml", "/Jenkinsfile": "Jenkinsfile",
        "/azure-pipelines.yml": "azure-pipelines.yml", "/.buildkite/**": ".buildkite/pipeline.yml",
        "/bitbucket-pipelines.yml": "bitbucket-pipelines.yml", "/.travis.yml": ".travis.yml",
        "/.drone.yml": ".drone.yml", ".vscode/tasks.json": ".vscode/tasks.json",
        ".vscode/launch.json": ".vscode/launch.json", ".vscode/settings.json": ".vscode/settings.json",
        ".idea/**": ".idea/workspace.xml", ".zed/**": ".zed/tasks.json", "*.code-workspace": "app.code-workspace",
        ".devcontainer/**": ".devcontainer/devcontainer.json", ".envrc": ".envrc", ".mise.toml": ".mise.toml",
        "mise.toml": "mise.toml", ".tool-versions": ".tool-versions", "Makefile": "src/Makefile",
        "GNUmakefile": "GNUmakefile", "*.mk": "rules.mk", "package.json": "web/package.json", ".npmrc": ".npmrc",
        ".yarnrc": ".yarnrc", ".yarnrc.yml": ".yarnrc.yml", ".yarn/releases/**": ".yarn/releases/yarn-4.cjs",
        ".yarn/plugins/**": ".yarn/plugins/p.cjs", ".pnpmfile.cjs": ".pnpmfile.cjs", "bunfig.toml": "bunfig.toml",
        "deno.json": "deno.json", "deno.jsonc": "deno.jsonc", "Cargo.toml": "crates/a/Cargo.toml",
        "build.rs": "build.rs", ".cargo/config": ".cargo/config", ".cargo/config.toml": ".cargo/config.toml",
        "rust-toolchain": "rust-toolchain", "rust-toolchain.toml": "rust-toolchain.toml", "setup.py": "setup.py",
        "setup.cfg": "setup.cfg", "pyproject.toml": "pyproject.toml", "conftest.py": "tests/conftest.py",
        "*.gradle": "app/build.gradle", "*.gradle.kts": "settings.gradle.kts",
        "gradle/wrapper/**": "gradle/wrapper/gradle-wrapper.properties", "gradlew": "gradlew", "mvnw": "mvnw",
        ".mvn/**": ".mvn/wrapper/maven-wrapper.properties", "pom.xml": "pom.xml", "Package.swift": "Package.swift",
        "Podfile": "Podfile", "Gemfile": "Gemfile", "Rakefile": "Rakefile", "Vagrantfile": "Vagrantfile",
        "*.xcodeproj/project.pbxproj": "App.xcodeproj/project.pbxproj",
        "*.xcodeproj/xcshareddata/xcschemes/*.xcscheme": "App.xcodeproj/xcshareddata/xcschemes/App.xcscheme",
        "*.xcworkspace/xcshareddata/xcschemes/*.xcscheme": "App.xcworkspace/xcshareddata/xcschemes/All.xcscheme",
        "CMakeLists.txt": "CMakeLists.txt", "*.cmake": "cmake/deps.cmake", "meson.build": "meson.build",
        "BUILD": "pkg/BUILD", "BUILD.bazel": "BUILD.bazel", "WORKSPACE": "WORKSPACE", ".bazelrc": ".bazelrc",
        "justfile": "justfile", "Taskfile.yml": "Taskfile.yml", "Taskfile.yaml": "Taskfile.yaml",
        "compose.yaml": "compose.yaml", "compose.yml": "compose.yml", "docker-compose.yml": "docker-compose.yml",
        "docker-compose.yaml": "docker-compose.yaml",
    ]

    @Test func everyRowMatchesItsSample() throws {
        for (group, patterns) in ReturnPathRules.table {
            for pattern in patterns {
                let sample = try #require(Self.samples[pattern], "no sample for \(pattern)")
                #expect(ReturnPathRules.groups(of: sample).contains(group), "\(sample) for \(pattern)")
            }
        }
    }

    @Test func matchesAtAnyDepthUnlessRooted() {
        #expect(ReturnPathRules.groups(of: "docs/CLAUDE.md") == [.agents])
        #expect(ReturnPathRules.groups(of: ".github/workflows/x.yml") == [.ci])
        #expect(ReturnPathRules.groups(of: "vendor/.github/workflows/x.yml").isEmpty)
        #expect(ReturnPathRules.groups(of: "sub/Jenkinsfile").isEmpty)
        for path in [
            "src/Makefile", ".yarn/releases/yarn-4.cjs", "App.xcodeproj/xcshareddata/xcschemes/App.xcscheme",
            "tests/conftest.py", "docker-compose.yml",
        ] {
            #expect(ReturnPathRules.groups(of: path) == [.build], "\(path)")
        }
    }

    @Test func ignoresCase() {
        #expect(ReturnPathRules.groups(of: "Claude.MD") == [.agents])
        #expect(ReturnPathRules.groups(of: ".GitHub/Workflows/CI.yml") == [.ci])
        #expect(ReturnPathRules.groups(of: "makefile") == [.build])
    }

    @Test func countsThePushsHooksPath() {
        #expect(ReturnPathRules.groups(of: "tools/hooks/pre-commit", hooksPath: "tools/hooks") == [.hooks])
        #expect(ReturnPathRules.groups(of: "tools/hooks/pre-commit").isEmpty)
        #expect(ReturnPathRules.groups(of: "tools/hooksx/pre-commit", hooksPath: "tools/hooks").isEmpty)
    }

    @Test func leavesOrdinaryFilesOut() {
        #expect(ReturnPathRules.groups(of: "README.md").isEmpty)
        #expect(ReturnPathRules.groups(of: "src/main.c").isEmpty)
    }
}

@Suite struct WorkspaceCollisionsTests {
    @Test func findsNamesOneFileOnTheMac() {
        let collisions = WorkspaceCollisions.find(["A.txt", "a.txt", "b.txt", "caf\u{E9}", "cafe\u{301}"])
        #expect(
            collisions == [
                WorkspaceReport.Collision(paths: ["A.txt", "a.txt"], by: .case),
                WorkspaceReport.Collision(paths: ["cafe\u{301}", "caf\u{E9}"], by: .normalization),
            ])
        #expect(WorkspaceCollisions.find(["a.txt", "b.txt", "src/a.txt"]).isEmpty)
    }
}
