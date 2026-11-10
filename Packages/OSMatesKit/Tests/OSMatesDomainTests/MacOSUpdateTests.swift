import Foundation
import OSMatesDomain
import Testing

// `softwareupdate --list` as macOS 27 prints it, the versions it names, and when the watch lists and saves (ADR-0133).
@Suite struct MacOSUpdateTests {
    // This Mac's own listing on 2026-11-10, macOS 27.0.1 (26A434): the tools' item does not restart it.
    static let listing = [
        "Software Update Tool", "", "Finding available software",
        "Software Update found the following new or updated software:",
        "* Label: Command Line Tools for Xcode 27.2-27.2",
        "\tTitle: Command Line Tools for Xcode 27.2, Version: 27.2, Size: 521120KiB, Recommended: YES, ",
        "* Label: macOS 27.2.1-26B131",
        "\tTitle: macOS 27.2.1, Version: 27.2.1, Size: 6065189KiB, Recommended: YES, Action: restart, ", "",
    ].joined(separator: "\n")

    static func version(_ text: String) throws -> MacOSVersion {
        try #require(MacOSVersion(text))
    }

    static func item(_ label: String, _ version: String?, restarts: Bool = true) -> SoftwareUpdateItem {
        SoftwareUpdateItem(
            label: label, title: label, version: version.flatMap { MacOSVersion($0) }, restarts: restarts)
    }

    @Test func readsThisMacsListing() throws {
        let items = SoftwareUpdateListing.parse(Data(Self.listing.utf8))

        #expect(items.count == 2)
        #expect(items[0].label == "Command Line Tools for Xcode 27.2-27.2")
        #expect(items[0].title == "Command Line Tools for Xcode 27.2")
        #expect(!items[0].restarts && items[0].isRecommended)
        #expect(items[1].label == "macOS 27.2.1-26B131")
        #expect(items[1].title == "macOS 27.2.1")
        #expect(items[1].version == (try Self.version("27.2.1")))
        #expect(items[1].size == 6_065_189 * 1024)
        #expect(items[1].restarts && items[1].isRecommended)
    }

    @Test func nothingOfferedListsNothing() {
        let text = "Software Update Tool\n\nFinding available software\nNo new software available.\n"
        #expect(SoftwareUpdateListing.parse(Data(text.utf8)).isEmpty)
        #expect(SoftwareUpdateListing.parse(Data()).isEmpty)
    }

    @Test func aDashIsNotRecommendedAndATitleKeepsItsCommas() {
        let text = """
            - Label: Safari 27.1
            \tTitle: Safari, for macOS 27, Version: 27.1, Size: 120KiB, Action: shut down,
            """
        let item = SoftwareUpdateListing.parse(Data(text.utf8)).first
        #expect(item?.isRecommended == false)
        #expect(item?.title == "Safari, for macOS 27")
        #expect(item?.restarts == true, "shutting down to install changes the system too")
    }

    // The guest is untrusted: a label reaches softwareupdate's arguments, a title the person's screen.
    @Test func leavesOutWhatTheGuestCannotSay() throws {
        let long = String(repeating: "a", count: 129)
        var text = """
            * Label: \(long)
            * Label: -all
            * Label: bad\u{07}bell
            * Label: hidden\u{202E}order
            * Label: macOS 27.3-26C100
            \tTitle: macOS 27.3, Version: 27.x, Size: 12KB, Recommended: YES, Action: restart,
            * Label: macOS 27.4-26D1
            \tTitle: \(String(repeating: "é", count: 200)), Version: 27.4.1.1.1, Recommended: YES, Action: restart,

            """
        var data = Data(text.utf8)
        data.append(contentsOf: [0x2A, 0x20, 0x4C, 0x61, 0x62, 0x65, 0x6C, 0x3A, 0x20, 0xFF, 0xFE, 0x0A])
        let items = SoftwareUpdateListing.parse(data)

        #expect(items.map(\.label) == ["macOS 27.3-26C100", "macOS 27.4-26D1"])
        #expect(items[0].version == nil && items[0].size == nil, "27.x and KB are not what softwareupdate prints")
        let signed = SoftwareUpdateListing.parse(Data("* Label: a\n\tTitle: a, Size: +12KiB, Action: restart\n".utf8))
        #expect(signed.first?.size == nil, "no sign in a number")
        #expect(items[1].version == nil, "five numbers")
        #expect(items[1].title.utf8.count <= SoftwareUpdateListing.maximumTitleBytes)
        text = (1...33).map { "* Label: item \($0)\n" }.joined()
        #expect(SoftwareUpdateListing.parse(Data(text.utf8)).count == SoftwareUpdateListing.maximumItems)
    }

    @Test func versionsCompareNumberByNumber() throws {
        #expect(try Self.version("27.0.1") < Self.version("27.2"))
        #expect(try Self.version("27.2") < Self.version("27.10"))
        #expect(try Self.version("27.2") == Self.version("27.2.0"))
        #expect(try Self.version("27.2").major == 27)
        #expect(try Self.version("27").description == "27")
        for bad in ["", "27.", ".1", "1234.1", "27.x", "27.1.1.1.1", "-1", " 27.1"] {
            #expect(MacOSVersion(bad) == nil, "\(bad)")
        }
        #expect(MacOSVersion(operatingSystem: "macOS 27.0.1") == (try Self.version("27.0.1")))
        #expect(MacOSVersion(operatingSystem: "Debian GNU/Linux 13") == nil)
        let encoded = try JSONEncoder().encode(try Self.version("27.2.1"))
        #expect(String(decoding: encoded, as: UTF8.self) == "\"27.2.1\"")
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(MacOSVersion.self, from: Data("\"x\"".utf8)) }
    }

    @Test func choosesTheHighestUpdateOfItsOwnMajor() throws {
        let items = [
            Self.item("tools", "27.2", restarts: false), Self.item("macOS 27.1", "27.1"),
            Self.item("macOS 27.2.1", "27.2.1"), Self.item("macOS 26.9", "26.9"), Self.item("macOS 28.0", "28.0"),
        ]
        let choice = MacOSUpdateChoice(items, current: try Self.version("27.0.1"))

        #expect(choice.update?.label == "macOS 27.2.1")
        #expect(choice.upgrade?.label == "macOS 28.0")
        #expect(choice.offer(since: .now)?.update == (try Self.version("27.2.1")))
    }

    @Test func neverChoosesAnUpgradeAndTakesOneWithoutAVersion() throws {
        let current = try Self.version("27.2")
        let upgradeOnly = MacOSUpdateChoice([Self.item("macOS 28.0", "28.0")], current: current)
        #expect(upgradeOnly.update == nil && upgradeOnly.upgrade?.label == "macOS 28.0")

        let improvement = MacOSUpdateChoice(
            [Self.item("macOS 27.2", "27.2"), Self.item("Background Security Improvement", nil)], current: current)
        #expect(improvement.update?.label == "Background Security Improvement")
        #expect(improvement.offer(since: .now) == MacOSOffer(update: nil, upgrade: nil, since: .now))

        let nothing = MacOSUpdateChoice([Self.item("tools", "27.3", restarts: false)], current: current)
        #expect(!nothing.offersSomething && nothing.offer(since: .now) == nil)
    }

    @Test func anOfferKeepsItsFirstDayAndAnotherVersionDropsIt() throws {
        let start = Date(timeIntervalSince1970: 2_000_000_000)
        let current = try Self.version("27.0.1")
        let offered = MacOSUpdateChoice([Self.item("macOS 27.2", "27.2")], current: current)
        var record = MacOSRecord(version: current, reportedAt: start).listed(offered, at: start)
        record = record.listed(offered, at: start + 3600)
        #expect(record.offer?.since == start)
        #expect(record.listedAt == start + 3600)

        let newer = MacOSUpdateChoice([Self.item("macOS 27.3", "27.3")], current: current)
        #expect(record.listed(newer, at: start + 7200).offer?.since == start + 7200)
        #expect(record.listed(MacOSUpdateChoice(), at: start + 7200).offer == nil)

        #expect(record.reported(current, at: start + 9000).offer == record.offer)
        let updated = record.reported(try Self.version("27.2"), at: start + 9000)
        #expect(updated.offer == nil && updated.listedAt == nil)
    }

    @Test func listsTwoMinutesIntoAStartThenEverySixHours() {
        let connected = Date(timeIntervalSince1970: 2_000_000_000)
        func due(listed: Date?, failed: Date? = nil, at seconds: TimeInterval) -> Bool {
            MacOSUpdateSchedule.listingDue(
                connectedAt: connected, listedAt: listed, failedAt: failed, now: connected + seconds)
        }
        #expect(!due(listed: nil, at: 119))
        #expect(due(listed: nil, at: 120))
        #expect(!due(listed: connected - 20 * 60, at: 120), "a listing 22 minutes ago stands")
        #expect(due(listed: connected - 30 * 60, at: 120))
        #expect(!due(listed: connected + 120, at: 6 * 3600 + 119))
        #expect(due(listed: connected + 120, at: 6 * 3600 + 120))
        #expect(!due(listed: nil, failed: connected + 120, at: 120 + 29 * 60), "a failed listing waits")
        #expect(due(listed: nil, failed: connected + 120, at: 120 + 30 * 60))
    }

    @Test func savesEverySixHoursOnTheOffersFirstDayThenDaily() {
        let since = Date(timeIntervalSince1970: 2_000_000_000)
        let offer = MacOSOffer(update: MacOSVersion("27.2"), upgrade: nil, since: since)
        func due(saved: TimeInterval?, failed: TimeInterval? = nil, at seconds: TimeInterval) -> Bool {
            MacOSUpdateSchedule.savingDue(
                offer: offer, lastSaved: saved.map { since + $0 }, failedAt: failed.map { since + $0 },
                now: since + seconds)
        }
        let hour: TimeInterval = 3600
        #expect(due(saved: nil, at: 0))
        #expect(!due(saved: 0, at: 6 * hour - 1))
        #expect(due(saved: 0, at: 6 * hour))
        #expect(due(saved: 18 * hour, at: 24 * hour + 6 * hour) == false, "daily once the offer is a day old")
        #expect(due(saved: 18 * hour, at: 42 * hour))
        #expect(!due(saved: nil, failed: 60, at: 60 + 29 * 60), "a failed save waits")
        #expect(due(saved: nil, failed: 60, at: 60 + 30 * 60))
        #expect(
            !MacOSUpdateSchedule.savingDue(offer: nil, lastSaved: nil, failedAt: nil, now: since),
            "nothing offered")
    }

    @Test func namesTheSnapshotByWhatItSavesFor() throws {
        let from = try Self.version("27.0.1")
        let update = MacOSUpdateMark(from: from, to: try Self.version("27.2"), requested: true)
        let upgrade = MacOSUpdateMark(from: from, to: nil, upgrade: try Self.version("28.0"), requested: false)
        let improvement = MacOSUpdateMark(from: from, to: nil, requested: false)

        #expect(SnapshotOrigin.beforeMacOSUpdate(update).automaticName == "Before macOS 27.2")
        #expect(SnapshotOrigin.beforeMacOSUpdate(upgrade).automaticName == "Before macOS 28.0")
        #expect(SnapshotOrigin.beforeMacOSUpdate(improvement).automaticName == "Before a macOS update")
        #expect(update.reason == "before OSMates installed macOS 27.2 over 27.0.1")
        #expect(upgrade.reason == "while Software Update offered macOS 28.0 to 27.0.1")
        #expect(
            update.afterRevert
                == "Software Update may install macOS 27.2 again. To stay on 27.0.1, turn off automatic updates in the "
                + "machine's System Settings.")
        #expect(improvement.afterRevert == nil)
        #expect(SnapshotOrigin.beforeMacOSUpdate(update).kind == .beforeMacOSUpdate)
        #expect(SnapshotOrigin.beforeMacOSUpdate(update).isAutomatic)
    }

    // Kept by the policy's Keep as their own kind, never pushing out the person's or a schedule's (ADR-0079).
    @Test func retentionKeepsTheNewestSavesBeforeAnUpdate() throws {
        var policy = SnapshotPolicy.standard
        policy.keep = 2
        let mark = SnapshotOrigin.beforeMacOSUpdate(
            MacOSUpdateMark(from: try Self.version("27.0.1"), to: try Self.version("27.2"), requested: false))
        let saves = (1...4).map { SnapshotPolicyTests.snapshot(mark, minute: $0) }
        let others = [
            SnapshotPolicyTests.snapshot(.manual, minute: 0),
            SnapshotPolicyTests.snapshot(.schedule(.hourly), minute: 0),
            SnapshotPolicyTests.snapshot(mark, minute: 0, isKept: true),
        ]
        #expect(policy.prunable(saves + others).map(\.name) == ["s1", "s2"])
    }

    // After an update the new version's saves would push out the one that goes back, within days at Keep 5.
    @Test func pruneLeavesTheWayBack() throws {
        var policy = SnapshotPolicy.standard
        policy.keep = 1
        let older = SnapshotOrigin.beforeMacOSUpdate(
            MacOSUpdateMark(from: try Self.version("27.0.1"), to: try Self.version("27.2"), requested: true))
        let newer = SnapshotOrigin.beforeMacOSUpdate(
            MacOSUpdateMark(from: try Self.version("27.2"), to: try Self.version("27.2.1"), requested: false))
        let back = SnapshotPolicyTests.snapshot(older, minute: 0)
        let saves = [back] + (1...3).map { SnapshotPolicyTests.snapshot(newer, minute: $0) }
        #expect(policy.prunable(saves).map(\.name) == ["s0", "s1", "s2"])
        #expect(policy.prunable(saves, sparing: [back.id]).map(\.name) == ["s1", "s2"])

        var machine = MachineConfiguration(
            name: "mac", operatingSystem: .macOS, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, network: nil,
            account: GuestAccount(user: "ana"))
        #expect(machine.sparedSnapshots.isEmpty)
        let date = Date(timeIntervalSince1970: 2_000_000_000)
        let first = MacOSRecord(version: try Self.version("27.0.1"), reportedAt: date)
        machine.macOS = first.reported(try Self.version("27.2"), at: date, wayBack: SnapshotReference(back))
        #expect(machine.sparedSnapshots == [back.id])

        // The same version keeps its way back; the next change takes the newer one, or keeps it when nothing was
        // saved from the version between.
        let record = try #require(machine.macOS)
        let next = SnapshotReference(id: UUID(), name: "Before macOS 27.2.1")
        #expect(record.reported(try Self.version("27.2"), at: date, wayBack: next).wayBack == SnapshotReference(back))
        #expect(record.reported(try Self.version("27.2.1"), at: date, wayBack: next).wayBack == next)
        #expect(record.reported(try Self.version("27.2.1"), at: date).wayBack == SnapshotReference(back))
    }

    // A download of several GB and its preparation can pass the hour a timeout allows; the agent would kill it then.
    @Test func theInstallRunsWithoutATimeout() throws {
        let install = SoftwareUpdateCommand.install("macOS 27.2-26B123", account: "ana")
        #expect(install.timeout == nil)
        #expect(
            install.arguments == [
                "/usr/sbin/softwareupdate", "--install", "macOS 27.2-26B123", "--restart", "--user", "ana",
                "--stdinpass",
            ])
        #expect(install.user == "ana" && install.takesInput && !install.runsOnDesktop)
        try install.validate()
    }

    @Test func aMachineWithoutTheRecordDecodesWithoutIt() throws {
        var machine = MachineConfiguration(
            name: "mac", operatingSystem: .macOS, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, network: nil,
            account: GuestAccount(user: "ana"))
        let plain = try machine.encoded()
        #expect(!String(decoding: plain, as: UTF8.self).contains("\"macOS\" :"))
        #expect(try MachineConfiguration.decode(plain).macOS == nil)

        machine.macOS = MacOSRecord(
            version: try Self.version("27.0.1"), reportedAt: Date(timeIntervalSince1970: 2_000_000_000),
            offer: MacOSOffer(
                update: MacOSVersion("27.2"), upgrade: nil, since: Date(timeIntervalSince1970: 2_000_000_100)),
            listedAt: Date(timeIntervalSince1970: 2_000_000_100))
        #expect(try MachineConfiguration.decode(try machine.encoded()).macOS == machine.macOS)
    }

    // A change OSMates did not make is in the audit trail, with the snapshot that goes back (ADR-0098, ADR-0133).
    @Test func aChangedVersionIsAuditedWithItsWayBack() throws {
        let id = UUID()
        let kind = VirtualMachineEvent.Kind.macOSChanged(
            from: try Self.version("27.0.1"), to: try Self.version("27.2"),
            wayBack: SnapshotReference(id: id, name: "Before macOS 27.2"))
        let audited = try #require(kind.audited)
        #expect(audited.op == "macOSChanged")
        #expect(audited.detail["from"] == AuditValue("27.0.1") && audited.detail["to"] == AuditValue("27.2"))
        #expect(audited.detail["snapshot"] == AuditValue(id.uuidString))
        #expect(
            kind.description == "macOS went from 27.0.1 to 27.2; to go back, revert to \"Before macOS 27.2\" (\(id))")
        let none = VirtualMachineEvent.Kind.macOSChanged(
            from: try Self.version("27.0.1"), to: try Self.version("27.2"), wayBack: nil)
        #expect(none.description == "macOS went from 27.0.1 to 27.2; no snapshot was saved before it")
    }

    @Test func theResultSaysWhatHappenedAndHowToGoBack() throws {
        let snapshot = SnapshotRecord(
            name: "Before macOS 27.2", includesMemory: false,
            hardware: MachineHardware(cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30, display: nil))
        var result = MacOSUpdateResult(
            machine: "mac", version: try Self.version("27.0.1"), items: [],
            update: Self.item("macOS 27.2-26B123", "27.2"), snapshot: snapshot,
            outcome: .updated(to: try Self.version("27.2")))
        #expect(
            result.text.description
                == "macOS in mac went from 27.0.1 to 27.2. To go back, revert to \"Before macOS 27.2\" "
                + "(\(snapshot.id)).")
        result.outcome = .notBack
        #expect(result.text.description.contains("If it shows a black screen, revert to \"Before macOS 27.2\""))
        let upToDate = MacOSUpdateResult(
            machine: "mac", version: try Self.version("27.2"), items: [], upgrade: Self.item("macOS 28", "28.0"))
        #expect(
            upToDate.text.description
                == "macOS 27.2 in mac is up to date. macOS 28.0 is offered as an upgrade; install it from System "
                + "Settings in the machine.")
        let title = MacOSUpdateResult(
            machine: "mac", version: try Self.version("27.0.1"), items: [],
            update: SoftwareUpdateItem(label: "x", title: "macOS\u{202E} 27.2", version: MacOSVersion("27.2")))
        #expect(title.text.quotesGuest, "the title is the guest's words")
    }
}
