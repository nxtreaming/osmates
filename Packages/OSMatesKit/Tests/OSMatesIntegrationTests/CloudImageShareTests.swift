import CryptoKit
import Foundation
import OSMatesDomain
import Testing

// DV-02, ADR-0082: shares on a library Linux machine, which runs on Virtualization.framework. The account has the Mac
// user's ID; shares come and go while it runs, at /mnt/osmates; a git workload in the guest beside the Mac's edits
// leaves both sides' repositories whole and no Mac time stepped back; the Mac's edits reach an inotify watch within a
// second, and a deletion too, but for one in the share's root; a memory snapshot's revert keeps the shares, and files
// opened after it take the guest's writes.
extension IntegrationTests.CloudImages {
    // A Debian machine from the cached image, started, with git, whose account is `osmates`.
    func shareMachine(_ prefix: String, in environment: IntegrationEnvironment) throws -> String {
        let name = "\(prefix)-\(UUID().uuidString.prefix(6).lowercased())"
        try environment.run(
            environment.cli, "vm", "create", name, "--image", "debian-13", "--memory", "4G", "--disk", "16G",
            "--user", "osmates", timeout: .seconds(2700))
        try environment.run(environment.cli, "vm", "start", name, "--wait", "agent")
        return name
    }

    func installGit(in name: String, _ environment: IntegrationEnvironment) throws {
        _ = try environment.guestOutput(
            name, "sh", "-c", "DEBIAN_FRONTEND=noninteractive apt-get -qq update && apt-get -qq install -y git")
    }

    // Adds a share while the machine runs and waits for the guest to list it under the mount point.
    func share(_ share: String, _ folder: URL, with name: String, in environment: IntegrationEnvironment) async throws {
        let added = ContinuousClock.now
        try environment.run(
            environment.cli, "vm", "set", name, "--share", "\(share)=\(folder.path(percentEncoded: false))")
        #expect(
            try await environment.eventually(timeout: .seconds(60)) {
                (try? environment.guestOutput(name, "ls", "/mnt/osmates")).map { $0.contains(share) } ?? false
            }, "the guest lists \(share) under /mnt/osmates")
        print("The share \(share) appeared in the guest \(ContinuousClock.now - added) after vm set.")
    }

    // A repository of 20,000 files and 300 commits, made on the Mac without a network. Apple Git's detached automatic
    // maintenance raced the commits and dropped objects (group run 5), so the repository runs none, for both sides.
    func generatedRepository(at folder: URL, in environment: IntegrationEnvironment) throws {
        let script = """
            set -e
            mkdir -p "$1" && cd "$1"
            export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t \
              GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
            git init -q -b main .
            git config gc.auto 0
            git config maintenance.auto false
            for d in $(seq 0 199); do mkdir -p "d$d"; for f in $(seq 0 99); do echo "file $d $f" > "d$d/f$f.txt"; done; done
            git add -A && git commit -q -m c0
            for c in $(seq 1 299); do echo "commit $c" >> "d$((c % 200))/f0.txt"; git commit -q -am "c$c"; done
            git branch other HEAD~10
            """
        try IntegrationEnvironment.run(
            URL(filePath: "/bin/sh"), ["-c", script, "sh", folder.path(percentEncoded: false)],
            timeout: .seconds(900))
    }

    @Test(.timeLimit(.minutes(60))) func sharesAFolderUnderAGitWorkload() async throws {
        let environment = try #require(environment)
        let name = try shareMachine("it-share-git", in: environment)
        defer { environment.remove(name) }
        #expect(try environment.guestOutput(name, "id", "-u", "osmates") == String(getuid()), "the Mac user's ID")
        try installGit(in: name, environment)
        let folder = environment.workDirectory.appending(path: "\(name)-repo")
        defer { try? FileManager.default.removeItem(at: folder) }
        try generatedRepository(at: folder, in: environment)
        try await share("repo", folder, with: name, in: environment)
        let fixture = try WorkspaceFixture(in: environment.workDirectory, small: true)
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let started = Date.now

        let workload = """
            set -e
            cd /mnt/osmates/repo
            export GIT_AUTHOR_NAME=g GIT_AUTHOR_EMAIL=g@g GIT_COMMITTER_NAME=g GIT_COMMITTER_EMAIL=g@g
            git -c safe.directory='*' status --porcelain | wc -l
            for d in $(seq 100 119); do for f in $(seq 0 99); do echo guest >> "d$d/f$f.txt"; done; done
            git -c safe.directory='*' add -A
            git -c safe.directory='*' commit -q -m guest
            for i in 1 2 3 4 5; do git -c safe.directory='*' checkout -q other; git -c safe.directory='*' checkout -q main; done
            echo times:
            for d in $(seq 90 119); do stat -c '%n %.9Y' d$d/*.txt; done
            git -c safe.directory='*' gc -q
            """
        let guest = Task.detached {
            try environment.guestOutput(
                name, options: ["--user", "osmates", "--timeout", "1800"], "sh", "-c", workload)
        }
        // Meanwhile the Mac edits 200 other files, and keeps the time of each of its writes.
        var written: [String: timespec] = [:]
        for index in 0..<200 {
            let file = folder.appending(path: "d\(index / 100)/f\(index % 100).txt")
            try Data("mac \(index)\n".utf8).write(to: file)
            written[file.path(percentEncoded: false)] = try WorkspaceFixture.modified(file)
            try await Task.sleep(for: .milliseconds(20))
        }
        let output = try await guest.value
        // The replays of the guest's own writes, which come back as the Mac's changes on Virtualization.framework, end
        // within a few of FSEvents' windows.
        try await Task.sleep(for: .seconds(5))

        // Where the replay races the guest's writes: a replay that set a time it read before the guest's last write
        // would step the file back.
        let times = output.components(separatedBy: "times:\n").last?.split(separator: "\n") ?? []
        #expect(times.count == 30 * 100, "the guest's times of d90 to d119")
        for line in times {
            let fields = line.split(separator: " ")
            guard fields.count == 2 else { continue }
            let parts = fields[1].split(separator: ".")
            let guestTime = (Int(parts[0]) ?? 0, Int(parts.count > 1 ? parts[1] : "0") ?? 0)
            let now = try WorkspaceFixture.modified(folder.appending(path: String(fields[0])))
            #expect((now.tv_sec, now.tv_nsec) >= guestTime, "\(fields[0]) stepped back from the guest's last write")
        }

        _ = try fixture.git(["fsck", "--full"], in: folder)
        _ = try environment.guestOutput(
            name, options: ["--user", "osmates"], "git", "-c", "safe.directory=*", "-C", "/mnt/osmates/repo", "fsck",
            "--full")
        #expect(try fixture.git(["log", "-1", "--format=%s", "main"], in: folder).contains("guest"))
        // The guest's first: the Mac's status rewrites .git/index, which the guest would read within virtio-fs's window
        // for a stale entry. Compared by count and digest, as vm exec cuts its output at 256 KiB.
        let guestStatus = try environment.guestOutput(
            name, options: ["--user", "osmates"], "sh", "-c",
            "git -c safe.directory='*' -C /mnt/osmates/repo status --porcelain > /tmp/status && wc -l < /tmp/status "
                + "&& sha256sum < /tmp/status | cut -d' ' -f1"
        ).split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let macStatus = Data(try fixture.git(["status", "--porcelain"], in: folder).utf8)
        let macDigest = SHA256.hash(data: macStatus).map { String(format: "%02x", $0) }.joined()
        let macLines = macStatus.count(where: { $0 == UInt8(ascii: "\n") })
        if guestStatus != ["\(macLines)", macDigest] {
            let head = (try? environment.guestOutput(name, "head", "-c", "4096", "/tmp/status")) ?? ""
            let unreplayed = (try? environment.workerLog(of: name, since: started))?.filter {
                $0.contains("could not replay")
            }
            let differs =
                "the guest's status, \(guestStatus), differs from the Mac's, \(macLines) lines \(macDigest); the "
                + "guest's begins: \(head); the worker could not replay: \(unreplayed ?? [])"
            Issue.record(Comment(rawValue: differs))
        }
        for (path, time) in written {
            let now = try WorkspaceFixture.modified(URL(filePath: path))
            #expect((now.tv_sec, now.tv_nsec) >= (time.tv_sec, time.tv_nsec), "\(path)'s time stepped back")
        }

        // A remount while a shell's folder is on the share is refused, as Linux would keep the old mount's cache; once
        // it leaves, content the guest keeps stale comes right with a remount.
        _ = try environment.run(
            environment.cli, "vm", "exec", "--detach", name, "--", "sh", "-c", "cd /mnt/osmates/repo && sleep 20")
        try await Task.sleep(for: .seconds(2))
        #expect(throws: (any Error).self, "a remount while the mount is in use") {
            try environment.run(environment.cli, "vm", "remount-shares", name)
        }
        #expect(
            try await environment.eventually(timeout: .seconds(60)) {
                (try? environment.run(environment.cli, "vm", "remount-shares", name))?.contains("again at /mnt/osmates")
                    == true
            }, "the remount once nothing uses the mount")
        #expect(try environment.guestOutput(name, "ls", "/mnt/osmates/repo/d0").contains("f0.txt"))
    }

    // A python3 inotify watch, as editors' and file watchers' use, with ctypes: it prints the event's mask and the
    // time it came, or nothing within 5 seconds.
    static let inotifyWatch = """
        import ctypes, os, struct, sys, time
        libc = ctypes.CDLL(None, use_errno=True)
        fd = libc.inotify_init()
        libc.inotify_add_watch(fd, sys.argv[1].encode(), 0x2 | 0x4 | 0x100 | 0x200)
        open(sys.argv[2], 'w').close()
        import select
        ready, _, _ = select.select([fd], [], [], 5)
        if ready:
            data = os.read(fd, 4096)
            wd, mask, cookie, length = struct.unpack('iIII', data[:16])
            print(mask, int(time.time() * 1000))
        """

    @Test(.timeLimit(.minutes(30))) func replaysTheMacsChangesToAWatcher() async throws {
        let environment = try #require(environment)
        let name = try shareMachine("it-share-events", in: environment)
        defer { environment.remove(name) }
        let folder = environment.workDirectory.appending(path: "\(name)-events")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "watched.txt")
        try Data("one\n".utf8).write(to: file)
        let below = folder.appending(path: "sub/gone.txt")
        try FileManager.default.createDirectory(
            at: below.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("gone\n".utf8).write(to: below)
        try await share("events", folder, with: name, in: environment)

        func watch(_ target: String, then change: () throws -> Void) async throws -> (mask: UInt32, latency: Double) {
            let ready = "/tmp/ready-\(UUID().uuidString.prefix(6))"
            let watcher = Task.detached {
                try environment.guestOutput(name, "python3", "-c", Self.inotifyWatch, target, ready)
            }
            #expect(
                try await environment.eventually(timeout: .seconds(20)) {
                    (try? environment.exec(name, ["test", "-e", ready]).exitCode) == 0
                })
            try await Task.sleep(for: .milliseconds(500))
            let changed = Date.now
            try change()
            let fields = try await watcher.value.split(separator: " ")
            let mask = try #require(fields.first.flatMap { UInt32($0) }, "the watch heard nothing")
            let heard = try #require(fields.last.flatMap { Double($0) })
            return (mask, heard / 1000 - changed.timeIntervalSince1970)
        }

        let edit = try await watch("/mnt/osmates/events/watched.txt") {
            try Data("two, longer\n".utf8).write(to: file)
        }
        print("The guest heard the Mac's edit \(Int(edit.latency * 1000)) ms after it, mask \(edit.mask).")
        #expect(edit.mask & 0x2 != 0 && edit.latency < 1, "IN_MODIFY within a second")
        #expect(try environment.guestOutput(name, "cat", "/mnt/osmates/events/watched.txt") == "two, longer")

        // A save by rename gives the name a new file: a watch of its folder hears of it, and the guest reads it.
        let saved = try await watch("/mnt/osmates/events") {
            try Data("three, saved by rename\n".utf8).write(to: file, options: .atomic)
        }
        print("The guest heard the Mac's save by rename \(Int(saved.latency * 1000)) ms after it, mask \(saved.mask).")
        #expect(saved.latency < 1, "a save by rename reaches a watch of its folder within a second")
        #expect(
            try environment.guestOutput(name, "cat", "/mnt/osmates/events/watched.txt") == "three, saved by rename")

        let removal = try await watch("/mnt/osmates/events/sub") {
            try FileManager.default.removeItem(at: below)
        }
        #expect(removal.latency < 1, "a deletion reaches the guest as a change of its folder")

        // Virtualization.framework refuses a time on a share's own folder, so the worker replays nothing for a deletion
        // there (ADR-0082 point 4).
        await withKnownIssue("A deletion in a share's root reaches no watcher on Virtualization.framework") {
            _ = try await watch("/mnt/osmates/events") {
                try FileManager.default.removeItem(at: file)
            }
        }
    }

    @Test(.timeLimit(.minutes(30))) func keepsSharesThroughAMemorySnapshot() async throws {
        let environment = try #require(environment)
        let name = try shareMachine("it-share-snap", in: environment)
        defer { environment.remove(name) }
        let first = environment.workDirectory.appending(path: "\(name)-first")
        let second = environment.workDirectory.appending(path: "\(name)-second")
        for folder in [first, second] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer {
            for folder in [first, second] { try? FileManager.default.removeItem(at: folder) }
        }
        try await share("first", first, with: name, in: environment)
        let held = first.appending(path: "held.txt")
        try environment.run(
            environment.cli, "vm", "exec", "--detach", name, "--user", "osmates", "--", "sh", "-c",
            "exec 3>>/mnt/osmates/first/held.txt; while true; do echo tick >&3; sleep 1; done")
        #expect(
            try await environment.eventually(timeout: .seconds(20)) {
                ((try? Data(contentsOf: held))?.count ?? 0) > 0
            })

        let snapshot = try environment.run(environment.cli, "snapshot", "create", name, "--memory", "--name", "held")
        print("snapshot: \(snapshot)")
        try await share("second", second, with: name, in: environment)
        try environment.run(environment.cli, "snapshot", "revert", name, "held")
        #expect(
            try await environment.eventually(timeout: .seconds(120)) {
                (try? environment.exec(name, ["true"]).exitCode) == 0
            }, "the restored guest answers")
        #expect(
            try await environment.eventually(timeout: .seconds(60)) {
                let listed = (try? environment.guestOutput(name, "ls", "/mnt/osmates")) ?? ""
                return listed.contains("first") && listed.contains("second")
            }, "the shares the machine has now")
        // The restored share device has none of the files the guest opened before the save (ADR-0082).
        let size = (try Data(contentsOf: held)).count
        let writesOn = try await environment.eventually(timeout: .seconds(10)) {
            ((try? Data(contentsOf: held))?.count ?? 0) > size
        }
        print("After the revert, the program's file from before the save \(writesOn ? "grows" : "stays as it was").")
        _ = try environment.guestOutput(
            name, options: ["--user", "osmates"], "sh", "-c", "echo after > /mnt/osmates/first/after.txt")
        #expect(
            try String(contentsOf: first.appending(path: "after.txt"), encoding: .utf8) == "after\n",
            "a file opened after the revert takes the guest's writes")
        // SF-13: what a guest writes into a share carries no quarantine; the person shares that folder.
        Quarantine.expectNone(first.appending(path: "after.txt"))
    }
}
