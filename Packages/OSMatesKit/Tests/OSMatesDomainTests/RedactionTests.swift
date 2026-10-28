import Foundation
import Testing

@testable import OSMatesDomain

// Hide personal details: one numbering for the archive, secrets whatever the choice (ADR-0100 point 11).
@Suite struct RedactionTests {
    static let host = HostTerms(
        home: "/Users/duc", userName: "duc", fullName: "Lê Văn Đức", computerName: "Đức's Mac mini",
        localHostName: "Ducs-Mac-mini")

    static func terms(
        machines: [RedactionTerms.Machine] = [
            .init(names: ["windev-cl2"]), .init(names: ["windev"]), .init(names: ["debian"]),
            .init(names: ["averylongmachinename"]), .init(names: ["dev"], hostNames: ["devbox"]),
            .init(names: ["gone-machine"]),
        ],
        guestUsers: [String] = ["osmates", "guest", "xy"], folders: [String] = ["/Users/duc/src/client-project"],
        snapshots: [RedactionTerms.Snapshot] = [
            .init(name: "before-upgrade", id: "5E0C9A1B-0000-4000-8000-000000000001")
        ],
        namesKnown: Bool = true
    ) -> RedactionTerms {
        RedactionTerms(
            host: host, machines: machines, guestUsers: guestUsers, folders: folders, snapshots: snapshots,
            namesKnown: namesKnown)
    }

    static func hiding(_ text: String, terms: RedactionTerms = terms()) -> String {
        var redaction = Redaction(terms: terms, hidesPersonalDetails: true)
        return redaction.apply(text)
    }

    @Test func replacesTheHomeFolderInTextAndJSON() throws {
        #expect(Self.hiding("opened /Users/duc/Library/Logs") == "opened ~/Library/Logs")
        var redaction = Redaction(terms: Self.terms(), hidesPersonalDetails: true)
        let json = try DiagnosticsJSON.document(["path": "/Users/duc/Downloads/x.iso"]) { redaction.apply($0) }
        #expect(json.contains(#""~/Downloads/<path-1>""#), "\(json)")
        #expect(Self.hiding("/Users/ducx/file") == "/Users/ducx/file")
    }

    @Test func replacesPathComponentsBeyondTheStandardFolders() {
        #expect(Self.hiding("~/Documents/clientX/repo") == "~/Documents/<path-1>/<path-2>")
        #expect(Self.hiding("/Users/duc/Documents/clientX/repo/") == "~/Documents/<path-1>/<path-2>/")
        let bundle = "~/Library/Application Support/OSMates/Machines/04AC3A1B-47DF-458F-A857-3558D8A47F18.osmate"
        #expect(Self.hiding(bundle) == bundle)
        #expect(
            Self.hiding("~/Library/Caches/com.osmates.OSMates/org.sparkle-project.Sparkle/Installer")
                == "~/Library/Caches/com.osmates.OSMates/org.sparkle-project.Sparkle/Installer")
        #expect(Self.hiding("~/Library/Mail/V10") == "~/Library/<path-1>/<path-2>")
        #expect(Self.hiding("~/Applications/OSMates.app") == "~/Applications/OSMates.app")
    }

    @Test func numbersPathsUnderTheHomeFolderWhateverComesBeforeIt() {
        #expect(
            Self.hiding("NSURL=file:///Users/duc/Documents/Acme/x.iso") == "NSURL=file://~/Documents/<path-1>/<path-2>")
        #expect(
            Self.hiding("/System/Volumes/Data/Users/duc/Work/Client failed")
                == "/System/Volumes/Data~/<path-1>/<path-2> failed")
        #expect(Self.hiding("a~/b and x/~/y") == "a~/b and x/~/y")
    }

    @Test func keepsAComponentWhole() {
        #expect(
            Self.hiding("~/Documents/Acme Corp Merger/plan.iso was opened from /tmp/x")
                == "~/Documents/<path-1>/<path-2> was opened from /tmp/x")
        #expect(Self.hiding("open \"/Users/duc/My Files/a b, c\" now") == "open \"~/<path-1>/<path-2>\" now")
        #expect(Self.hiding("~/Work/a, then ~/Work/b c") == "~/<path-1>/<path-2>, then ~/<path-1>/<path-3> c")
    }

    @Test func replacesTheAccountsNamesAsPhrases() {
        #expect(Self.hiding("user duc signed in") == "user <user> signed in")
        #expect(Self.hiding("by Lê Văn Đức and LE VAN DUC") == "by <user> and <user>")
        #expect(Self.hiding("ducks stay") == "ducks stay")
    }

    // Every kind of name in one pass, the longest first.
    @Test func takesTheFullNameBeforeAShorterNameOfAnotherKind() {
        let terms = Self.terms(machines: [.init(names: ["box"], hostNames: ["Duc"])], guestUsers: ["van"])
        #expect(Self.hiding("by Le Van Duc and Lê Văn Đức", terms: terms) == "by <user> and <user>")
        #expect(Self.hiding("van signed in to Duc", terms: terms) == "<guest-user> signed in to machine-1")
    }

    @Test func takesOnlyAGuestHostNameThatIsAHostName() {
        let machine = RedactionTerms.Machine(
            names: ["dev"], hostNames: ["ok-host.local", "DESKTOP-4F2A", "bad name", "-x", "a..b", "<svg>", ""])
        #expect(machine.hostNames == ["ok-host.local", "DESKTOP-4F2A"])
    }

    @Test func replacesTheMacsNames() {
        #expect(Self.hiding("on Đức's Mac mini") == "on <mac>")
        #expect(Self.hiding("ping Ducs-Mac-mini.local") == "ping <mac>.local")
    }

    @Test func replacesMachineNamesLongestFirst() {
        #expect(Self.hiding("windev-cl2 cloned windev") == "machine-1 cloned machine-2")
        #expect(Self.hiding("  Computer: WINDEV") == "  Computer: machine-2")
        #expect(Self.hiding("Computer: AVERYLONGMACHIN") == "Computer: machine-4")
        #expect(Self.hiding("debian.local and deb.debian.org") == "machine-3.local and deb.machine-3.org")
        #expect(Self.hiding("windev2 is another") == "windev2 is another")
        #expect(Self.hiding("gone-machine was deleted") == "machine-6 was deleted")
        #expect(Self.hiding("devbox answered") == "machine-5 answered")
    }

    @Test func replacesShortNamesOnlyInPathsAndAfterAComputerName() {
        #expect(Self.hiding("xy and /Users/xy/ and /home/xy") == "xy and /Users/<guest-user>/ and /home/<guest-user>")
        #expect(Self.hiding(#"C:\Users\xy\Desktop"#) == #"C:\Users\<guest-user>\Desktop"#)
        #expect(Self.hiding(#"WINDEV\xy signed in"#) == #"machine-2\<guest-user> signed in"#)
        #expect(Self.hiding("guest ran it") == "<guest-user> ran it")
        #expect(Self.hiding("OSMates ran it") == "OSMates ran it", "OSMates' own name stays")
    }

    @Test func replacesFoldersWholeAndSnapshotNames() {
        #expect(Self.hiding("shared /Users/duc/src/client-project/build") == "shared <folder-1>/build")
        #expect(Self.hiding("~/src/client-project is the workspace") == "<folder-1> is the workspace")
        #expect(
            Self.hiding("reverted to before-upgrade") == "reverted to snapshot 5E0C9A1B-0000-4000-8000-000000000001")
    }

    @Test func replacesPublicAddressesOnly() {
        #expect(Self.hiding("dns 8.8.8.8 and 2001:4860:4860::8888") == "dns <ip-1> and <ip-2>")
        let kept = "192.168.64.2 10.0.0.1 100.64.0.1 127.0.0.1 169.254.1.1 fe80::1 fd00::1 ::1 0.0.0.0"
        #expect(Self.hiding(kept) == kept)
        #expect(Self.hiding("Windows 10.0.26100.9278 at 07:15:10") == "Windows 10.0.26100.9278 at 07:15:10")
        #expect(Self.hiding("connect to 2a01:4f8::1: no route") == "connect to <ip-1>: no route")
        #expect(Self.hiding("bound to fe80::1: ok, and 07:15:10:") == "bound to fe80::1: ok, and 07:15:10:")
        #expect(
            Self.hiding("en0 a4:83:e7:12:34:56, vm 52:54:00:12:34:56")
                == "en0 <hardware-address-1>, vm 52:54:00:12:34:56")
    }

    @Test func keepsOneNumberingAcrossEntries() {
        var redaction = Redaction(terms: Self.terms(), hidesPersonalDetails: true)
        #expect(redaction.apply("1.1.1.1 then 8.8.8.8") == "<ip-1> then <ip-2>")
        #expect(redaction.apply("8.8.8.8 again, ~/Work/a") == "<ip-2> again, ~/<path-1>/<path-2>")
        #expect(redaction.apply("~/Work") == "~/<path-1>")
        #expect(redaction.counts[.ipAddress] == 3 && redaction.counts[.path] == 3 && redaction.counts[.home] == nil)
    }

    @Test func scrubsSecretsWhateverTheChoice() {
        var redaction = Redaction(terms: Self.terms(), hidesPersonalDetails: false)
        let text = """
            -----BEGIN OPENSSH PRIVATE KEY-----
            b3BlbnNzaC1rZXktdjEAAAAABG5vbmUAAAAEbm9uZQ
            -----END OPENSSH PRIVATE KEY-----
            Authorization: Basic ZHVjOnNlY3JldA==
            curl -H "Bearer abc.def-ghi" password=hunter2 token: t0k3n
            https://duc:pa55@example.com/x ghp_0123456789abcdefghijABCDEFGHIJ sk-ant-api03-abcdefghijklmnopqrstuv
            AKIAIOSFODNN7EXAMPLE at /Users/duc on windev
            """
        let scrubbed = redaction.apply(text)
        for secret in [
            "b3BlbnNzaC1rZXk", "ZHVjOnNlY3JldA", "abc.def-ghi", "hunter2", "t0k3n", "pa55", "ghp_0123", "sk-ant-api03",
            "AKIAIOSFODNN7EXAMPLE",
        ] {
            #expect(!scrubbed.contains(secret), "\(secret) in \(scrubbed)")
        }
        #expect(scrubbed.contains("[private key left out]") && scrubbed.contains("/Users/duc on windev"))
        #expect((redaction.counts[.secret] ?? 0) >= 8)
        #expect(redaction.counts.keys.allSatisfy { $0 == .secret })
    }

    @Test func countsEachKind() {
        var redaction = Redaction(terms: Self.terms(), hidesPersonalDetails: true)
        _ = redaction.apply("duc on windev at /Users/duc/x from 8.8.8.8")
        #expect(redaction.counts[.userName] == 1 && redaction.counts[.machine] == 1)
        #expect(redaction.counts[.home] == 1 && redaction.counts[.path] == 1 && redaction.counts[.ipAddress] == 1)
    }

    @Test func saysWhenNamesAreNotKnown() {
        let terms = Self.terms(machines: [], guestUsers: [], folders: [], snapshots: [], namesKnown: false)
        let redaction = Redaction(terms: terms, hidesPersonalDetails: true)
        #expect(!redaction.namesKnown)
        #expect(Self.hiding("windev ran", terms: terms) == "windev ran")
    }
}
