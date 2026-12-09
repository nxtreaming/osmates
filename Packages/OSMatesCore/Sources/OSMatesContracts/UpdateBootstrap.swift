import Foundation

// What every build keeps from the first release on; Fixtures/update-bootstrap.json holds it (ADR-0093 point 4).
public enum UpdateBootstrap {
    // The LaunchAgents and each program's service and signing identifier.
    public static let launchAgentPlist = "com.osmates.OSMates.Daemon.plist"
    public static let launchAgentFolder = "Contents/Library/LaunchAgents"
    public static let label = "com.osmates.OSMates.Daemon"
    public static let bundleProgram = "Contents/Helpers/osmatesd"
    public static let appService = "com.osmates.OSMates.Daemon.app"
    public static let commandLineService = "com.osmates.OSMates.Daemon.cli"
    public static let workerService = "com.osmates.OSMates.Daemon.worker"
    // The login job's: it takes only osmatesd's own signing identifier (ADR-0123 point 6).
    public static let loginService = "com.osmates.OSMates.Daemon.login"
    public static let appIdentifier = "com.osmates.OSMates"
    public static let commandLineIdentifier = "com.osmates.OSMates.CLI"
    public static let workerIdentifier = "com.osmates.OSMates.Worker"
    public static let daemonIdentifier = "com.osmates.OSMates.Daemon"
    // The login job: osmatesd's program with `--login`, run each time launchd loads it (ADR-0123 point 3).
    public static let loginAgentPlist = "com.osmates.OSMates.Login.plist"
    public static let loginLabel = "com.osmates.OSMates.Login"
    // Remote's helper, its service and its LaunchAgent, kept from the first release on before the helper serves
    // anything.
    public static let remoteService = "com.osmates.OSMates.Daemon.remote"
    public static let remoteIdentifier = "com.osmates.OSMates.Remote"
    public static let remoteAgentPlist = "com.osmates.OSMates.Remote.plist"
    public static let remoteLabel = "com.osmates.OSMates.Remote"
    public static let remoteBundleProgram = "Contents/Helpers/osmates-remoted"
    // The helper's own Mach service, through which osmatesd has launchd start it (ADR-0150 point 3).
    public static let remoteWakeService = "com.osmates.OSMates.Remote"
    // The launchers' service, which takes any process and holds each message to a launcher's code directory hash
    // (ADR-0249 point 13).
    public static let launcherService = "com.osmates.OSMates.Daemon.launcher"

    // The envelope: every message carries `build`; one with `bootstrap` is read whatever its build.
    public static let buildKey = "build"
    public static let bootstrapKey = "bootstrap"

    public enum Message: String, CaseIterable, Sendable {
        case identity
        case plan
        case drain
        case otherBuild
        case foreignWorker
        case end
        // osmates-remoted's sessions, which it hands osmatesd whatever its build when it drains (ADR-0150 point 9).
        case remoteHandoff
        // The replies to `end`, and the refusal of any request.
        case ending
        case refused
    }

    public enum Key {
        public static let version = "version"
        public static let signature = "signature"
        public static let engine = "engine"
        public static let engineRevision = "engineRevision"
        public static let application = "application"
        public static let unattended = "unattended"
        public static let pid = "pid"
        public static let phase = "phase"
        public static let identity = "identity"
        public static let plan = "plan"
        public static let room = "room"
        public static let items = "items"
        public static let id = "id"
        public static let name = "name"
        public static let kind = "kind"
        public static let library = "library"
        public static let memory = "memory"
        public static let holds = "holds"
        public static let state = "state"
        public static let refusal = "refusal"
        public static let build = "build"
        public static let step = "step"
        public static let reason = "reason"
        public static let choices = "choices"
        public static let choice = "choice"
        public static let machine = "machine"
        public static let way = "way"
        public static let sessions = "sessions"
        public static let session = "session"
        public static let token = "token"
        // A cloud client's session, by its grant (ADR-0194).
        public static let grant = "grant"
        // A paired Mac's session: the Mac, the client it found and the profile it asked for (ADR-0151 point 6).
        public static let device = "device"
        public static let client = "client"
        public static let clientKind = "clientKind"
        public static let clientName = "clientName"
        public static let clientOrganization = "clientOrganization"
        public static let clientSigner = "clientSigner"
        public static let clientReportedName = "clientReportedName"
        public static let profile = "profile"
        public static let era = "era"
        public static let address = "address"
        public static let mcpSession = "mcpSession"
        public static let handoff = "handoff"
    }

    public enum EndWay: String, CaseIterable, Sendable {
        case suspend
        case shutDown
    }
}
