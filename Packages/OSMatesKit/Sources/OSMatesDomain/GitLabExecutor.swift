import Foundation

// The shell GitLab Runner writes a job's scripts for, as the config stage names it (ADR-0184).
public enum GitLabShell: String, Codable, Hashable, Sendable, CaseIterable {
    case bash
    // PowerShell 7.
    case pwsh
    // Windows PowerShell 5.1.
    case powershell

    public static func standard(for system: GuestOperatingSystem) -> GitLabShell {
        system == .windows ? .pwsh : .bash
    }

    // The script comes on standard input, as GitLab Runner's own executors give it; bash as a login shell, as GitLab
    // Runner's shell executor starts it, so the profile's PATH holds gitlab-runner and git.
    public var program: [String] {
        switch self {
        case .bash: ["/bin/bash", "--login"]
        case .pwsh, .powershell:
            [
                rawValue, "-NoProfile", "-NoLogo", "-InputFormat", "text", "-OutputFormat", "text", "-NonInteractive",
                "-ExecutionPolicy", "Bypass", "-Command", "-",
            ]
        }
    }
}

// What the config stage prints: GitLab Runner's own JSON, with its key names.
public struct GitLabExecutorConfig: Codable, Hashable, Sendable {
    public struct Driver: Codable, Hashable, Sendable {
        public var name: String
        public var version: String

        public init(name: String, version: String) {
            self.name = name
            self.version = version
        }
    }

    public var buildsDir: String
    public var cacheDir: String
    public var buildsDirIsShared: Bool
    public var hostname: String
    public var driver: Driver
    // The later stages' variables, never the job's.
    public var jobEnv: [String: String]
    public var shell: GitLabShell

    enum CodingKeys: String, CodingKey {
        case buildsDir = "builds_dir"
        case cacheDir = "cache_dir"
        case buildsDirIsShared = "builds_dir_is_shared"
        case hostname
        case driver
        case jobEnv = "job_env"
        case shell
    }

    public init(
        buildsDir: String, cacheDir: String, buildsDirIsShared: Bool, hostname: String, driver: Driver,
        jobEnv: [String: String], shell: GitLabShell
    ) {
        self.buildsDir = buildsDir
        self.cacheDir = cacheDir
        self.buildsDirIsShared = buildsDirIsShared
        self.hostname = hostname
        self.driver = driver
        self.jobEnv = jobEnv
        self.shell = shell
    }
}

// One job as GitLab Runner's custom executor tells a stage of it: the job's CI/CD variables under `CUSTOM_ENV_`, the
// exit statuses it reads, and what the config stage put in `job_env`.
public struct GitLabJob: Hashable, Sendable {
    public static let sourceVariable = "OSMATES_RUNNER_SOURCE"
    public static let cloneVariable = "OSMATES_RUNNER_CLONE"
    public static let systemVariable = "OSMATES_RUNNER_SYSTEM"
    public static let userVariable = "OSMATES_RUNNER_USER"
    public static let shellVariable = "OSMATES_RUNNER_SHELL"

    public var runnerID: String
    public var jobID: String
    public var buildFailure: Int32
    public var systemFailure: Int32
    // Where the run stage writes a failed script's own status, which `allow_failure: exit_codes` reads.
    public var buildExitCodeFile: String?

    public init(environment: [String: String]) throws(GitLabJobError) {
        runnerID = try Self.digits(environment, "CUSTOM_ENV_CI_RUNNER_ID")
        jobID = try Self.digits(environment, "CUSTOM_ENV_CI_JOB_ID")
        buildFailure = try Self.status(environment, "BUILD_FAILURE_EXIT_CODE")
        systemFailure = try Self.status(environment, "SYSTEM_FAILURE_EXIT_CODE")
        buildExitCodeFile = environment["BUILD_EXIT_CODE_FILE"].flatMap { $0.isEmpty ? nil : $0 }
    }

    // A machine name that only this job of this runner has.
    public var cloneName: String {
        "gitlab-\(runnerID)-\(jobID)"
    }

    // GitLab's numbers name the job's clone, so they are digits and short.
    private static func digits(_ environment: [String: String], _ name: String) throws(GitLabJobError) -> String {
        guard let value = environment[name] else { throw .missing(name) }
        guard (1...20).contains(value.utf8.count), value.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else {
            throw .invalid(name, value)
        }
        return value
    }

    private static func status(_ environment: [String: String], _ name: String) throws(GitLabJobError) -> Int32 {
        guard let value = environment[name] else { throw .missing(name) }
        guard let status = Int32(value), (1...255).contains(status) else { throw .invalid(name, value) }
        return status
    }
}

// What the config stage worked out, as the later stages read it back from `job_env`.
public struct GitLabJobMachine: Hashable, Sendable {
    public var source: String
    public var clone: String
    public var system: GuestOperatingSystem
    public var user: String
    public var shell: GitLabShell

    public init(source: String, clone: String, system: GuestOperatingSystem, user: String, shell: GitLabShell) {
        self.source = source
        self.clone = clone
        self.system = system
        self.user = user
        self.shell = shell
    }

    public init(environment: [String: String]) throws(GitLabJobError) {
        func value(_ name: String) throws(GitLabJobError) -> String {
            guard let value = environment[name], !value.isEmpty else { throw .missing(name) }
            return value
        }
        let system = try value(GitLabJob.systemVariable)
        let shell = try value(GitLabJob.shellVariable)
        guard let operatingSystem = GuestOperatingSystem(rawValue: system) else {
            throw .invalid(GitLabJob.systemVariable, system)
        }
        guard let gitLabShell = GitLabShell(rawValue: shell) else { throw .invalid(GitLabJob.shellVariable, shell) }
        self.init(
            source: try value(GitLabJob.sourceVariable), clone: try value(GitLabJob.cloneVariable),
            system: operatingSystem, user: try value(GitLabJob.userVariable), shell: gitLabShell)
    }

    public var jobEnvironment: [String: String] {
        [
            GitLabJob.sourceVariable: source, GitLabJob.cloneVariable: clone, GitLabJob.systemVariable: system.rawValue,
            GitLabJob.userVariable: user, GitLabJob.shellVariable: shell.rawValue,
        ]
    }

    // Each job has a clone of its own, so its folders are the account's.
    public var buildsFolder: String {
        folder("builds")
    }

    public var cacheFolder: String {
        folder("cache")
    }

    // Windows runs a program as an account only on its desktop, so a job's scripts run as LocalSystem there
    // (ADR-0041).
    public var scriptUser: String? {
        system == .windows ? nil : user
    }

    public var home: String {
        switch system {
        case .linux, .freeBSD: "/home/\(user)"
        case .macOS: "/Users/\(user)"
        case .windows: #"C:\"#
        }
    }

    private func folder(_ name: String) -> String {
        switch system {
        case .linux, .macOS, .freeBSD: "\(home)/\(name)"
        case .windows: #"C:\\#(name)"#
        }
    }
}

public enum GitLabJobError: Error, Hashable, Sendable, CustomStringConvertible {
    case missing(String)
    case invalid(String, String)

    public var description: String {
        switch self {
        case .missing(let name):
            "\(name) is not set: GitLab Runner's custom executor sets it for each stage."
        case .invalid(let name, let value):
            "\(name) is \"\(value)\", which GitLab Runner's custom executor never sets."
        }
    }
}
