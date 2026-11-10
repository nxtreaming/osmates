import Foundation
import Testing

@testable import OSMatesDomain

// A writable share's return paths: the git folder's rows, the sieve, a link's way to one, what a comparison tells and
// what the trail and the person get (ADR-0168).
@Suite struct ShareReturnPathsTests {
    static let share = SharedFolder(name: "repo", folder: URL(filePath: "/Users/dat/repo"))

    @Test func countsTheGitFolderOfAShare() {
        #expect(ReturnPathRules.shareGroups(of: ".git/hooks/pre-commit") == [.hooks])
        #expect(ReturnPathRules.shareGroups(of: "lib/.git/hooks/post-merge") == [.hooks])
        #expect(ReturnPathRules.shareGroups(of: ".git/config") == [.git])
        #expect(ReturnPathRules.shareGroups(of: ".git/config.worktree") == [.git])
        #expect(ReturnPathRules.shareGroups(of: ".git/modules/lib/hooks/pre-push") == [.hooks])
        #expect(ReturnPathRules.shareGroups(of: ".git/modules/lib/config") == [.git])
        #expect(ReturnPathRules.shareGroups(of: "sub/.git") == [.git])
        #expect(ReturnPathRules.shareGroups(of: ".vscode/tasks.json") == [.editorAndShell])
        #expect(ReturnPathRules.shareGroups(of: ".git/HEAD").isEmpty)
        #expect(ReturnPathRules.shareGroups(of: ".git/objects/ab/cdef").isEmpty)
        #expect(ReturnPathRules.shareGroups(of: "src/main.c").isEmpty)
        // A workspace's diff never carries .git, so its rules leave it out.
        #expect(ReturnPathRules.groups(of: ".git/hooks/pre-commit").isEmpty)
    }

    @Test func countsEveryHooksPathInsideTheShare() {
        #expect(ReturnPathRules.shareGroups(of: "tools/hooks/pre-commit", hooksPaths: ["tools/hooks"]) == [.hooks])
        #expect(ReturnPathRules.shareGroups(of: "a/h/x", hooksPaths: ["tools/hooks", "a/h"]) == [.hooks])
        #expect(ReturnPathRules.shareGroups(of: "tools/hooksx/pre-commit", hooksPaths: ["tools/hooks"]).isEmpty)
    }

    // The sieve lets through every file a rule matches, so it only saves work.
    @Test func theSieveLetsEveryReturnPathThrough() {
        let samples =
            Array(ReturnPathTests.samples.values) + [
                ".git/hooks/pre-commit", ".git/config", ".git/config.worktree", ".git/modules/a/b/hooks/x",
                ".git/modules/a/config", "sub/.git",
            ]
        for sample in samples {
            let names = sample.split(separator: "/").map(String.init)
            let underNamed = names.dropLast().contains { ReturnPathRules.shareSieve.names(folder: $0) }
            #expect(
                ReturnPathRules.shareSieve.passes(file: names.last ?? "", underNamedFolder: underNamed),
                "\(sample)")
        }
        #expect(!ReturnPathRules.shareSieve.passes(file: "main.c", underNamedFolder: false))
        #expect(!ReturnPathRules.shareSieve.passes(link: "tsc", underNamedFolder: false))
        #expect(ReturnPathRules.shareSieve.passes(link: ".vscode", underNamedFolder: false))
    }

    // A link where a rule's folder is leads the Mac's editor or git to what it names; one where any folder could be
    // does not count.
    @Test func aLinkCountsWhereARulesFolderIs() {
        #expect(ReturnPathRules.shareGroups(below: ".vscode") == [.agents, .editorAndShell])
        #expect(ReturnPathRules.shareGroups(below: ".git/hooks") == [.hooks])
        #expect(ReturnPathRules.shareGroups(below: ".git").contains(.hooks))
        #expect(ReturnPathRules.shareGroups(below: ".github") == [.agents, .ci])
        #expect(ReturnPathRules.shareGroups(below: "vendor/.github").contains(.agents))
        #expect(ReturnPathRules.shareGroups(below: "src").isEmpty)
        #expect(ReturnPathRules.shareGroups(below: "tools", hooksPaths: ["tools/hooks"]) == [.hooks])
    }

    @Test func readsCoreHooksPathAsGitDoes() {
        func hooks(_ text: String) -> String? { GitConfigFile.hooksPath(in: Array(text.utf8)) }
        #expect(hooks("[core]\n\thooksPath = .githooks\n") == ".githooks")
        #expect(hooks("[CORE]\n  HooksPath=tools/hooks  # a comment\n") == "tools/hooks")
        #expect(hooks("[core]\nhookspath = \"my hooks\" ; quoted\n") == "my hooks")
        #expect(hooks("[core]\nhooksPath = a\n[core]\nhooksPath = b\n") == "b")
        #expect(hooks("[core] hooksPath = same-line\n") == "same-line")
        #expect(hooks("[core]\nhooksPath = long\\\n-name\n") == "long-name")
        #expect(hooks("[core]\r\nhooksPath = crlf\r\n") == "crlf")
        #expect(hooks("[core]\nhooksPath = a\\tb\n") == "a\tb")
        // A subsection is another section, and an included file is not followed.
        #expect(hooks("[core \"x\"]\nhooksPath = no\n[core.y]\nhooksPath = no\n") == nil)
        #expect(hooks("[include]\npath = other\n") == nil)
        #expect(hooks("[remote \"origin\"]\nurl = x\n[core]\nbare = false\nhooksPath = /abs/hooks\n") == "/abs/hooks")
        // git refuses these files, so they set nothing.
        #expect(hooks("[core]\nhooksPath = \"open\n") == nil)
        #expect(hooks("[core]\nhooksPath = a\\q\n") == nil)
        #expect(hooks("[core\nhooksPath = x\n") == nil)
    }

    @Test func walksNamesInTheOrderOfTheirBytes() {
        #expect(ShareScan.walksBefore(".git", ".git/config"))
        #expect(ShareScan.walksBefore(".git/hooks/z", ".vscode"))
        #expect(ShareScan.walksBefore("A", "a"))
        #expect(!ShareScan.walksBefore("b", "a/z"))
    }

    @Test func toldAddedChangedAndRemovedFiles() {
        let before = ShareScan(items: [
            ".git/hooks/pre-commit": Self.item(.file(sha256: "a", executable: true), .hooks),
            ".git/hooks/post-merge": Self.item(.file(sha256: "b", executable: true), .hooks),
            "Makefile": Self.item(.file(sha256: "c", executable: false), .build),
        ])
        let after = ShareScan(items: [
            ".git/hooks/pre-commit": Self.item(.file(sha256: "a2", executable: true), .hooks),
            ".vscode/tasks.json": Self.item(.file(sha256: "d", executable: false), .editorAndShell),
            "Makefile": Self.item(.file(sha256: "c", executable: true), .build),
        ])
        let changes = after.changes(since: before, share: Self.share)
        #expect(
            changes.map(\.path) == [".git/hooks/post-merge", ".git/hooks/pre-commit", ".vscode/tasks.json", "Makefile"])
        #expect(changes.map(\.kind) == [.removed, .changed, .added, .changed])
        #expect(changes[1].before == "sha256 a, executable" && changes[1].now == "sha256 a2, executable")
        #expect(changes[0].now == nil && changes[2].before == nil)
        #expect(changes[3].now == "sha256 c, executable")
        #expect(changes[2].macPath == "/Users/dat/repo/.vscode/tasks.json")
        #expect(changes[0].shownInFinder == "/Users/dat/repo/.git/hooks")
    }

    // What a scan did not reach, past where it stopped or in a folder it could not list, is not told as gone or new.
    @Test func tellsNothingOfWhatAScanDidNotSee() {
        let before = ShareScan(items: [
            "a/Makefile": Self.item(.file(sha256: "1", executable: false), .build),
            "z/Makefile": Self.item(.file(sha256: "2", executable: false), .build),
            "u/Makefile": Self.item(.file(sha256: "3", executable: false), .build),
        ])
        let cut = ShareScan(
            items: ["a/Makefile": Self.item(.file(sha256: "1", executable: false), .build)], stoppedAt: "m",
            leftOut: "it holds more than 2 files and folders", unread: ["u"])
        #expect(cut.changes(since: before, share: Self.share).isEmpty)
        #expect(!cut.saw("z/Makefile") && !cut.saw("u/Makefile") && cut.saw("a/Makefile") && cut.saw("m"))
        let added = ["z/new/Makefile": Self.item(.link(target: "/x"), .build)]
        let full = ShareScan(items: before.items.merging(added) { $1 })
        #expect(full.changes(since: cut, share: Self.share).isEmpty)
    }

    @Test func theTrailGetsALineAFile() {
        let changes = (0..<3).map {
            ReturnPathChange(
                share: "repo", folder: "/r", path: "f\($0)", kind: .added, groups: [.hooks], now: "sha256 x")
        }
        let report = ReturnPathReport(moment: .stop, changes: changes)
        let lines = VirtualMachineEvent.Kind.returnPathsChanged(report).auditLines
        #expect(lines.map(\.op) == ["returnPathChanged", "returnPathChanged", "returnPathChanged"])
        #expect(lines[0].detail["path"] == "f0" && lines[0].detail["change"] == "added")
        #expect(lines[0].detail["groups"] == .array(["hooks"]) && lines[0].detail["at"] == "stop")
        #expect(lines[0].detail["now"] == "sha256 x" && lines[0].detail["before"] == nil)
        #expect(VirtualMachineEvent.Kind.returnPathsChanged(report).audited == nil)

        let many = (0..<300).map {
            ReturnPathChange(share: "repo", folder: "/r", path: "f\($0)", kind: .removed, groups: [.build])
        }
        let bounded = ReturnPathReport.bounded(many, moment: .sessionEnd)
        #expect(bounded.changes.count == ReturnPathReport.listed && bounded.more == 44 && bounded.count == 300)
        let boundedLines = bounded.auditLines
        #expect(boundedLines.count == ReturnPathReport.listed + 1)
        #expect(boundedLines.last?.op == "returnPathsLeftOut" && boundedLines.last?.detail["count"] == 44)

        let unwatched = VirtualMachineEvent.Kind.returnPathsUnwatched(share: "repo", reason: "denied").auditLines
        #expect(unwatched.map(\.op) == ["returnPathsUnwatched"])
    }

    @Test func theNoticeNamesTheFiles() {
        let id = VirtualMachineID()
        let changes = [".git/hooks/pre-commit", ".git/config", ".vscode/tasks.json"].map {
            ReturnPathChange(share: "repo", folder: "/r", path: $0, kind: .changed, groups: [.hooks])
        }
        let notice = Notice(
            id: .returnPaths(7, startedAt: Date(timeIntervalSince1970: 1)),
            sequence: 1, subject: .returnPathsChanged(machine: id, name: "deb", changes: changes, count: 3))
        #expect(notice.title == "deb changed files this Mac can run")
        #expect(
            notice.body
                == ".git/hooks/pre-commit, .git/config and .vscode/tasks.json changed in shared folder repo. Check them "
                + "before git or an editor on this Mac runs them.")
        #expect(notice.category == Notice.returnPathsCategory && notice.thread == "machine-\(id)")
        #expect(notice.id.rawValue == "paths-1000-7" && !notice.isWithdrawable && notice.actions.isEmpty)

        var two = changes
        two[1].share = "docs"
        let more = Notice(
            id: .returnPaths(8, startedAt: .now), sequence: 2,
            subject: .returnPathsChanged(machine: id, name: "deb", changes: two, count: 9))
        #expect(
            more.body
                == "repo/.git/hooks/pre-commit, docs/.git/config, repo/.vscode/tasks.json and 6 more changed in its "
                + "shared folders. Check them before git or an editor on this Mac runs them.")
    }

    // A name the guest gave shows escaped, in the notice and the events (ADR-0102).
    @Test func theGuestsNamesShowEscaped() {
        let change = ReturnPathChange(
            share: "repo", folder: "/r", path: "a\u{202E}b\nc", kind: .added, groups: [.build])
        let notice = Notice(
            id: .returnPaths(1, startedAt: .now), sequence: 1,
            subject: .returnPathsChanged(machine: VirtualMachineID(), name: "deb", changes: [change], count: 1))
        #expect(!notice.body.contains("\u{202E}") && !notice.body.contains("\n"))
        let text = VirtualMachineEvent.Kind.returnPathsChanged(ReturnPathReport(moment: .stop, changes: [change])).text
        #expect(text.quotesGuest && text.pieces.contains(.guest("a\u{202E}b\nc")))
    }

    static func item(_ mark: ShareFileMark, _ group: ReturnPathGroup) -> ShareScan.Item {
        ShareScan.Item(mark: mark, groups: [group])
    }
}
