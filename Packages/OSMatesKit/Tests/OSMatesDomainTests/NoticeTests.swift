import Foundation
import OSMatesDomain
import Testing

// osmatesd's words for the person, their threads, categories and actions (ADR-0110 points 6, 10 and 11).
@Suite struct NoticeTests {
    static let machine = VirtualMachineID()

    func notice(_ subject: NoticeSubject, id: NoticeID? = nil) -> Notice {
        Notice(id: id ?? .ready(Self.machine), sequence: 1, subject: subject)
    }

    func stopped(_ actions: [RecoveryAction]) -> Notice {
        notice(
            .creationStopped(
                machine: Self.machine, name: "win11",
                explanation: Explanation(problem: "Windows Setup stopped.", actions: actions)),
            id: .creation(Self.machine))
    }

    @Test func namesItsIdThreadAndCategory() {
        let ready = notice(.ready(machine: Self.machine, name: "win11", kind: .installed(.windows)))
        #expect(NoticeID.ready(Self.machine).rawValue == "ready-\(Self.machine)")
        #expect(NoticeID.creation(Self.machine).rawValue == "creation-\(Self.machine)")
        #expect(NoticeID.hang(Self.machine).rawValue == "hang-\(Self.machine)")
        #expect(NoticeID.watchdog(Self.machine).rawValue == "watchdog-\(Self.machine)")
        #expect(NoticeID.watchdog(Self.machine).isWithdrawable && !NoticeID.watchdog(Self.machine).isHang)
        #expect(NoticeID.diff(42, startedAt: Date(timeIntervalSince1970: 10)).rawValue == "diff-10000-42")
        #expect(NoticeID.diff(42, startedAt: Date(timeIntervalSince1970: 10)) != .diff(42, startedAt: .now))
        #expect(NoticeID.hang(Self.machine).isHang && !NoticeID.ready(Self.machine).isHang && !NoticeID.room.isHang)
        #expect(NoticeID.room.rawValue == "room")
        #expect(ready.thread == "machine-\(Self.machine)" && ready.machine == Self.machine)
        #expect(ready.category == "notice.start")

        let room = notice(.roomRunningLow(volume: "Macintosh HD", free: 12 << 30), id: .room)
        #expect(room.thread == "volume" && room.machine == nil && room.category == "notice")
        let hang = notice(
            .notResponding(machine: Self.machine, name: "dev", hasDisplay: true, worker: 7), id: .hang(Self.machine))
        #expect(hang.thread == "machine-\(Self.machine)" && hang.category == "notice" && hang.actions.isEmpty)
        let diff = notice(
            .diffTaken(machine: Self.machine, name: "sbx", path: "/d/sbx.patch", changes: 3, returnPaths: 1),
            id: .diff(9, startedAt: .now))
        #expect(diff.thread == "machine-\(Self.machine)" && diff.category == "workspace-diff")
        #expect(Set(Notice.categories).count == 8)
        let left = Watchdog.leftStopped(name: "server")
        let watchdog = notice(
            .stoppedByWatchdog(machine: Self.machine, name: "server", explanation: left), id: .watchdog(Self.machine))
        #expect(watchdog.thread == "machine-\(Self.machine)" && watchdog.category == "notice.start")
        #expect(watchdog.actions == [.start(machine: "server", withoutNetwork: false, queue: false)])
        #expect(watchdog.title == "server stopped responding" && !watchdog.makesSound)
        #expect(watchdog.body == left.description)
        for subject in [
            ready, room, hang, stopped([.resumeCreation(name: "win11", file: .iso), .openPage(.windowsArm64Download)]),
            watchdog,
        ]
        where subject.category != Notice.diffCategory {
            #expect(Notice.categories.contains(subject.category), "\(subject.category)")
        }
    }

    @Test func titlesInTitleCaseWithoutEndingPunctuation() {
        let titles = [
            notice(.ready(machine: Self.machine, name: "win11", kind: .installed(.windows))).title,
            stopped([]).title,
            notice(.notResponding(machine: Self.machine, name: "dev", hasDisplay: true, worker: nil)).title,
            notice(.roomRunningLow(volume: "Macintosh HD", free: 1)).title,
            notice(.pausedForRoom(volume: "Macintosh HD", names: ["dev"], full: false, resumesAt: 6 << 30)).title,
            notice(.pausedForRoom(volume: "Macintosh HD", names: ["a", "b"], full: false, resumesAt: 6 << 30)).title,
        ]
        #expect(
            titles == [
                "win11 is ready", "Creating win11 stopped", "dev isn’t responding", "Macintosh HD is almost full",
                "dev paused for disk space", "2 machines paused for disk space",
            ])
        #expect(titles.allSatisfy { !$0.hasSuffix(".") })
    }

    @Test func wordsItsBodiesWithTheirFigures() {
        #expect(
            notice(.ready(machine: Self.machine, name: "w", kind: .installed(.windows))).body
                == "Windows finished installing.")
        #expect(
            notice(.ready(machine: Self.machine, name: "m", kind: .installed(.macOS))).body
                == "macOS finished installing.")
        #expect(
            notice(.ready(machine: Self.machine, name: "d", kind: .downloaded)).body
                == "Its disk image finished downloading.")
        #expect(
            notice(.ready(machine: Self.machine, name: "i", kind: .imported)).body == "Its disk finished converting.")
        #expect(
            notice(.notResponding(machine: Self.machine, name: "dev", hasDisplay: true, worker: 7)).body
                == "Its guest agent has not answered for 2 minutes and its screen has not changed.")
        #expect(
            notice(.notResponding(machine: Self.machine, name: "dev", hasDisplay: false, worker: 7)).body
                == "Its guest agent has not answered for 2 minutes.")
        let free = UInt64(12 << 30).formatted(.byteCount(style: .file))
        #expect(
            notice(.roomRunningLow(volume: "Macintosh HD", free: 12 << 30)).body
                == "\(free) free, not counting purgeable space. Running machines pause if it runs out.")
        #expect(
            notice(.diffTaken(machine: Self.machine, name: "sbx", path: "/d", changes: 3, returnPaths: 1)).body
                == "3 files changed, 1 of them a return path. The diff was taken as the machine stopped.")
        #expect(
            notice(.diffTaken(machine: Self.machine, name: "sbx", path: "/d", changes: 1, returnPaths: 1)).body
                == "1 file changed, 1 of them a return path. The diff was taken as the machine stopped.")
        #expect(
            notice(.diffTaken(machine: Self.machine, name: "sbx", path: "/d", changes: 2, returnPaths: 0)).body
                == "2 files changed, 0 of them return paths. The diff was taken as the machine stopped.")
    }

    @Test func wordsOneOrSeveralPausedMachines() {
        let mark: UInt64 = 6 << 30
        let size = mark.formatted(.byteCount(style: .file))
        #expect(
            notice(.pausedForRoom(volume: "Data", names: ["dev"], full: false, resumesAt: mark)).body
                == "Data is nearly full. It continues by itself once Data has \(size) free, not counting purgeable space."
        )
        #expect(
            notice(.pausedForRoom(volume: "Data", names: ["dev"], full: true, resumesAt: nil)).body
                == "Data is full. It continues by itself once there is room.")
        #expect(
            notice(.pausedForRoom(volume: "Data", names: ["a", "b", "c"], full: false, resumesAt: mark)).body
                == "a, b and c paused. Data is nearly full; they continue by themselves once it has \(size) free, "
                + "not counting purgeable space.")
        #expect(
            notice(.pausedForRoom(volume: "Data", names: ["a", "b", "c", "d", "e"], full: true, resumesAt: nil)).body
                == "a, b, c and 2 more paused. Data is full; they continue by themselves once there is room.")
        #expect(
            notice(.pausedForRoom(volume: "Data", names: ["a", "b"], full: false, resumesAt: mark)).body.hasPrefix(
                "a and b paused."))
    }

    // A guest's words show escaped and cut, as in the library's alerts (ADR-0102).
    @Test func aStoppedCreationSaysItsExplanation() {
        let explanation = Explanation(problem: "Setup said \(guest: "bad\u{202E}text").")
        let stopped = notice(.creationStopped(machine: Self.machine, name: "w", explanation: explanation))
        #expect(stopped.body == explanation.description)
        #expect(!stopped.body.contains("\u{202E}"))
    }

    @Test func keepsOnlyNondestructiveActionsTheLibraryPerforms() {
        #expect(
            stopped([.resumeCreation(name: "win11", file: nil), .delete(name: "win11")]).actions
                == [.resumeCreation(name: "win11", file: nil)])
        #expect(stopped([.startFromDisk(machine: "win11")]).actions.isEmpty)
        #expect(stopped([.listImages]).actions.isEmpty)
        let both = stopped([.openPage(.windowsArm64Download), .resumeCreation(name: "win11", file: .iso)])
        #expect(both.actions == [.resumeCreation(name: "win11", file: .iso), .openPage(.windowsArm64Download)])
        #expect(both.category == "notice.resume-file.page")
        #expect(stopped([.resumeCreation(name: "win11", file: nil)]).category == "notice.resume")
        #expect(stopped([]).category == "notice")
    }

    @Test func aReadyNoticeOffersStart() {
        let ready = notice(.ready(machine: Self.machine, name: "win11", kind: .installed(.windows)))
        #expect(ready.actions == [.start(machine: "win11", withoutNetwork: false, queue: false)])
        #expect(NoticeAction(ready.actions[0]) == .start)
    }

    // ADR-0123 point 10: a machine left out at login, by its explanation, with its nondestructive actions.
    @Test func aMachineThatDidNotStartAtLogin() {
        let explanation = Explanation(
            problem: "dev cannot start.", suggestion: "Start it later.",
            actions: [.startFromDisk(machine: "dev"), .start(machine: "dev", withoutNetwork: false, queue: false)])
        let login = notice(
            .notStartedAtLogin(machine: Self.machine, name: "dev", explanation: explanation), id: .login(Self.machine))
        #expect(NoticeID.login(Self.machine).rawValue == "login-\(Self.machine)")
        #expect(login.isWithdrawable && !login.makesSound)
        #expect(login.thread == "machine-\(Self.machine)" && login.machine == Self.machine)
        #expect(login.title == "dev didn’t start at login")
        #expect(login.body == "dev cannot start. Start it later.")
        #expect(login.actions == [.start(machine: "dev", withoutNetwork: false, queue: false)])
        #expect(login.category == "notice.start" && Notice.categories.contains(login.category))
        let deleting = Explanation(problem: "p", actions: [.delete(name: "dev")])
        #expect(notice(.notStartedAtLogin(machine: Self.machine, name: "dev", explanation: deleting)).actions.isEmpty)
    }

    // ADR-0232: a person's machine osmatesd could not start once made, in the ready notice's place.
    @Test func aMachineThatDidNotStartOnceMade() {
        let explanation = Explanation(
            problem: "dev cannot start.", suggestion: "Start it later.",
            actions: [.start(machine: "dev", withoutNetwork: false, queue: false)])
        let subject = NoticeSubject.notStartedWhenReady(machine: Self.machine, name: "dev", explanation: explanation)
        let ready = notice(subject, id: .ready(Self.machine))
        #expect(ready.isWithdrawable && !ready.makesSound && ready.machine == Self.machine)
        #expect(ready.title == "dev is ready but didn’t start")
        #expect(ready.body == "dev cannot start. Start it later.")
        #expect(ready.actions == [.start(machine: "dev", withoutNetwork: false, queue: false)])
        #expect(ready.category == "notice.start")
    }

    static let overMemory = MachineMemory(
        footprint: (7 << 30) + (200 << 20), peak: (7 << 30) + (300 << 20),
        budget: MemoryBudget(for: MachineMemoryTests.spec(.hypervisor, memory: 6 << 30)), isOverBudget: true)

    // Machine's thread, no sound or button, gone once back within budget (ADR-0149).
    @Test func wordsAMachineOverItsMemoryBudget() {
        let id = NoticeID.memory(Self.machine)
        let memory = notice(.overMemoryBudget(machine: Self.machine, name: "win", memory: Self.overMemory), id: id)
        #expect(id.rawValue == "memory-\(Self.machine)" && id.isWithdrawable && memory.isWithdrawable)
        #expect(memory.thread == "machine-\(Self.machine)" && memory.machine == Self.machine)
        #expect(memory.title == "win uses too much memory")
        #expect(memory.body == Self.overMemory.noticeBody)
        #expect(memory.body.hasSuffix(". Shut it down and start it again to give the memory back."))
        #expect(!memory.makesSound && memory.actions.isEmpty && memory.category == "notice")
    }

    // ADR-0170: one notice for the Mac, in its own thread, without a sound or an action.
    @Test func wordsTheMacLowOnMemory() {
        let gigabyte: UInt64 = 1 << 30
        func body(_ sizes: [(String, UInt64)]) -> String {
            notice(.macLowOnMemory(machines: sizes.map { MemoryHolder(name: $0.0, memory: $0.1) }), id: .hostMemory)
                .body
        }
        let one = notice(.macLowOnMemory(machines: [MemoryHolder(name: "deb", memory: 4 * gigabyte)]), id: .hostMemory)
        #expect(NoticeID.hostMemory.rawValue == "host-memory" && NoticeID.hostMemory.isWithdrawable)
        #expect(one.thread == "memory" && one.machine == nil && one.category == "notice")
        #expect(!one.makesSound && one.actions.isEmpty)
        #expect(one.title == "Your Mac is low on memory")
        let four = MachineMemory.spoken(4 * gigabyte)
        let eight = MachineMemory.spoken(8 * gigabyte)
        #expect(one.body == "deb runs with \(four). Shut it down or suspend it to give its memory back.")
        #expect(
            body([("win", 8 * gigabyte), ("deb", 4 * gigabyte)])
                == "win runs with \(eight) and deb with \(four). Shut one down or suspend it to give its memory back.")
        #expect(
            body([("a", 8 * gigabyte), ("b", 4 * gigabyte), ("c", 4 * gigabyte), ("d", 2 * gigabyte)])
                == "a runs with \(eight), b with \(four), c with \(four) and 1 more. "
                + "Shut one down or suspend it to give its memory back.")
    }

    @Test func onlyTheVolumeMakesASound() {
        #expect(notice(.roomRunningLow(volume: "V", free: 1), id: .room).makesSound)
        #expect(notice(.pausedForRoom(volume: "V", names: ["a"], full: true, resumesAt: nil), id: .room).makesSound)
        #expect(!notice(.ready(machine: Self.machine, name: "a", kind: .downloaded)).makesSound)
        #expect(!notice(.notResponding(machine: Self.machine, name: "a", hasDisplay: true, worker: 1)).makesSound)
    }

    @Test func diffsAreNotWithdrawable() {
        #expect(
            !notice(
                .diffTaken(machine: Self.machine, name: "s", path: "/d", changes: 1, returnPaths: 0),
                id: .diff(3, startedAt: .now)
            )
            .isWithdrawable)
        #expect(NoticeID.room.isWithdrawable && NoticeID.hang(Self.machine).isWithdrawable)
        #expect(NoticeID.ready(Self.machine).isWithdrawable && NoticeID.creation(Self.machine).isWithdrawable)
        #expect(!NoticeID(rawValue: "0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0").isWithdrawable)
    }

    @Test(arguments: [
        NoticeSubject.ready(machine: machine, name: "w", kind: .installed(.windows)),
        .creationStopped(
            machine: machine, name: "w",
            explanation: Explanation(
                code: "x", problem: "p \(guest: "g")", actions: [.resumeCreation(name: "w", file: .iso)])),
        .notResponding(machine: machine, name: "d", hasDisplay: false, worker: 7),
        .roomRunningLow(volume: "V", free: 9),
        .pausedForRoom(volume: "V", names: ["a", "b"], full: false, resumesAt: 6),
        .diffTaken(machine: machine, name: "s", path: "/p", changes: 2, returnPaths: 1),
        .notStartedAtLogin(
            machine: machine, name: "d",
            explanation: Explanation(problem: "p", actions: [.start(machine: "d", withoutNetwork: false, queue: false)])
        ),
        .overMemoryBudget(machine: machine, name: "win", memory: overMemory),
        .macLowOnMemory(machines: [MemoryHolder(name: "win", memory: 8 << 30)]),
    ])
    func roundTrips(_ subject: NoticeSubject) throws {
        let notice = Notice(
            id: .room, sequence: 5, subject: subject, date: Date(timeIntervalSince1970: 100), isHandled: true)
        let page = NoticePage(startedAt: Date(timeIntervalSince1970: 50), notices: [notice])
        #expect(try JSONDecoder().decode(NoticePage.self, from: JSONEncoder().encode(page)) == page)
    }
}
