import Foundation
import OSMatesDomain
import Testing

// Free runs two machines at once, Pro adds the features the answers of 2026-11-09 name, a lapse stops nothing running
// and keeps what protects, and Pro stays on the releases of its year (ADR-0164).
@Suite struct EditionTests {
    static let day: TimeInterval = 86_400
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    // The account starts a license's first year at 0.
    static let pro = Entitlement(
        edition: .pro, basis: .account, features: Set(EditionFeature.allCases),
        updateWindows: [UpdateWindow(from: Date(timeIntervalSince1970: 0), until: now.addingTimeInterval(200 * day))],
        validThrough: now.addingTimeInterval(14 * day))

    // Turning a Pro setting on is a new use, turning it off never needs the edition, and a grant renewed changes what
    // is set (ADR-0164 point 9).
    @Test func eachProSettingIsAUseOfItsFeature() {
        #expect(MachineSettingChange.keepsMacAwake(true).editionUse! == (.keepMacAwake, .add))
        #expect(MachineSettingChange.keepsMacAwake(false).editionUse! == (.keepMacAwake, .remove))
        #expect(MachineSettingChange.startsAtLogin(true).editionUse! == (.startAtLogin, .add))
        #expect(MachineSettingChange.watchdog(false).editionUse! == (.watchdog, .remove))
        #expect(MachineSettingChange.revokeCredential(CredentialID()).editionUse! == (.proxyCredentials, .remove))
        #expect(MachineSettingChange.egress(.mode(.allowlist)).editionUse == nil, "the allowlist is Free")
        #expect(MachineSettingChange.acceleratedGraphics(true).editionUse == nil)
    }

    @Test func theMacSaysWhatItRunsAndWhy() {
        let ended = Date(timeIntervalSince1970: 1_796_083_200)
        #expect(
            Entitlement.free(.builtFromSource).standing == "This Mac runs OSMates Free: this copy is built from source."
        )
        #expect(Entitlement.free(.account).standing == "This Mac runs OSMates Free.")
        #expect(
            Entitlement.beta.standing
                == "This Mac runs OSMates Pro: before 1.0, a copy without account sign-in runs everything.")
        #expect(
            Entitlement.free(.account, lapse: .ended(on: ended)).standing
                == "This Mac runs OSMates Free: its license ended on 2026-12-01.")
        #expect(
            Entitlement.free(.account, lapse: .releaseAfterUpdates(updatesThrough: ended)).standing
                == "This Mac runs OSMates Free: this release came out after its Pro updates ended on 2026-12-01.")
        #expect(
            Entitlement.free(.account, lapse: .releaseBetweenUpdates(ended: ended, renewed: Self.now)).standing
                == "This Mac runs OSMates Free: this release came out between the end of its Pro updates on 2026-12-01 "
                + "and their renewal on 2027-01-15.")
        #expect(
            Entitlement.free(.account, lapse: .releaseBeforeListedUpdates(from: ended)).standing
                == "This Mac runs OSMates Free: this release came out before the oldest year of Pro updates its "
                + "account lists, from 2026-12-01.")
        #expect(
            Entitlement.free(.account, lapse: .unreadable).standing
                == "This Mac runs OSMates Free: its account couldn't be read.")
    }

    @Test func freeRunsTwoMachinesAtOnceAndProDropsTheLimit() {
        let free = Entitlement.free(.builtFromSource)
        #expect(free.machineLimit == 2)
        #expect(Self.pro.machineLimit == nil)
    }

    @Test func aLapsedMacFallsBackToTwoMachinesAtOnce() {
        let lapsed = Self.pro.inForce(at: Self.now.addingTimeInterval(15 * Self.day), released: nil)
        #expect(lapsed.machineLimit == 2)
    }

    // The egress allowlist is no feature: it is Free (answer 3). There is no trial (answer 5). Team adds its own to
    // Pro's (ADR-0195, ADR-0196, ADR-0197).
    @Test func proAddsTheDecidedFeaturesOnly() {
        #expect(
            Set(EditionFeature.allCases.filter { $0.edition == .pro }) == [
                .moreMachines, .startAtLogin, .keepMacAwake, .unattendedUpdate, .watchdog, .recordingExport,
                .proxyCredentials, .agentSandbox, .templates, .ciRunners,
                .testMatrix, .templatePush, .trajectories,
            ])
        #expect(
            Set(EditionFeature.allCases.filter { $0.edition == .team }) == [
                .managedPolicy, .auditExport, .sharedImages,
            ])
        #expect(!EditionBasis.allCases.map(\.rawValue).contains("trial"))
        #expect(Entitlement.free(.account).features.isEmpty)
    }

    // The account names each feature in snake_case, as its products list them; a code this build lacks reads as none.
    @Test func eachFeatureHasTheCodeTheAccountUses() {
        #expect(
            EditionFeature.allCases.map(\.code) == [
                "more_machines", "start_at_login", "keep_mac_awake", "unattended_update", "watchdog",
                "recording_export", "proxy_credentials", "agent_sandbox", "templates", "template_push", "test_matrix",
                "ci_runners", "trajectories", "managed_policy", "audit_export", "shared_images",
            ])
        for feature in EditionFeature.allCases {
            #expect(EditionFeature(code: feature.code) == feature, "\(feature)")
        }
        for unknown in ["", "moreMachines", "More_Machines", "more-machines", " more_machines", "remote"] {
            #expect(EditionFeature(code: unknown) == nil, "\(unknown)")
        }
    }

    @Test func aGateTurnsOnWithTheFeatureAndOffAlways() {
        let free = Entitlement.free(.account, lapse: .ended(on: Self.now))
        for feature in EditionFeature.allCases {
            #expect(Self.pro.allows(feature, .add), "\(feature)")
            #expect(Self.pro.allows(feature, .keep), "\(feature)")
            #expect(!free.allows(feature, .add), "\(feature)")
            #expect(free.allows(feature, .remove), "\(feature)")
        }
    }

    // A credential already granted keeps serving after a lapse, as an organization's policy does (ADR-0195);
    // keep-awake, Start at Login and the watchdog stop at their next use, with their settings kept (answer 9).
    @Test func aLapseKeepsTheProtectionsSetAndStopsTheRestAtTheirNextUse() {
        let lapsed = Self.pro.inForce(at: Self.now.addingTimeInterval(15 * Self.day), released: nil)
        #expect(lapsed.allows(.proxyCredentials, .keep))
        #expect(!lapsed.allows(.proxyCredentials, .add))
        #expect(lapsed.allows(.managedPolicy, .keep))
        for feature in EditionFeature.allCases where !feature.keepsWhatIsSet {
            #expect(!lapsed.allows(feature, .keep), "\(feature)")
        }
        #expect(EditionFeature.allCases.filter(\.keepsWhatIsSet) == [.proxyCredentials, .managedPolicy])
    }

    @Test func theAccountsWordHoldsUntilItsDateThenTheMacRunsFree() {
        let valid = Self.now.addingTimeInterval(14 * Self.day)
        #expect(Self.pro.inForce(at: valid, released: nil) == Self.pro)
        let after = Self.pro.inForce(at: valid.addingTimeInterval(1), released: nil)
        #expect(after == .free(.account, lapse: .unconfirmed(since: valid)))
        #expect(after.edition == .free && after.features.isEmpty && after.updatesThrough == nil)
        #expect(after.inForce(at: valid.addingTimeInterval(90 * Self.day), released: nil) == after)
    }

    // Pro stays, for good, on every release dated up to the end of its year, before the purchase too; a later one runs
    // Free (answer 10, decided 2026-11-28).
    @Test func proStaysOnTheReleasesOfItsYear() throws {
        let through = try #require(Self.pro.updatesThrough)
        #expect(through == Self.now.addingTimeInterval(200 * Self.day))
        #expect(Self.pro.covers(released: through))
        #expect(Self.pro.covers(released: through.addingTimeInterval(-300 * Self.day)))
        #expect(Self.pro.covers(released: through.addingTimeInterval(-3_000 * Self.day)), "dated before the purchase")
        #expect(!Self.pro.covers(released: through.addingTimeInterval(1)))
        #expect(Self.pro.inForce(at: Self.now, released: through) == Self.pro)
        let later = Self.pro.inForce(at: Self.now, released: through.addingTimeInterval(Self.day))
        #expect(later == .free(.account, lapse: .releaseAfterUpdates(updatesThrough: through)))
        var settled = Self.pro
        settled.validThrough = nil
        #expect(settled.inForce(at: through.addingTimeInterval(3_000 * Self.day), released: through) == settled)
    }

    // A renewal paid after the year ended leaves the releases dated in between Free for good, renewing again or not,
    // and those of the new year Pro (decided 2026-11-28).
    @Test func aReleaseBetweenAYearAndALateRenewalRunsFree() throws {
        let ended = Self.now.addingTimeInterval(-40 * Self.day)
        let renewed = Self.now.addingTimeInterval(-10 * Self.day)
        var pro = Self.pro
        pro.updateWindows = [
            UpdateWindow(from: Date(timeIntervalSince1970: 0), until: ended),
            UpdateWindow(from: renewed, until: renewed.addingTimeInterval(365 * Self.day)),
        ]
        #expect(pro.updatesThrough == renewed.addingTimeInterval(365 * Self.day))
        #expect(pro.lateRenewals.map(\.ended) == [ended] && pro.lateRenewals.map(\.renewed) == [renewed])
        let between = EditionLapse.releaseBetweenUpdates(ended: ended, renewed: renewed)
        for released in [ended.addingTimeInterval(1), Self.now.addingTimeInterval(-20 * Self.day), renewed - 1] {
            #expect(!pro.covers(released: released))
            #expect(pro.inForce(at: Self.now, released: released) == .free(.account, lapse: between), "\(released)")
        }
        for released in [ended, renewed, Self.now, ended.addingTimeInterval(-3_000 * Self.day)] {
            #expect(pro.inForce(at: Self.now, released: released) == pro, "\(released)")
        }
        let last = try #require(pro.updatesThrough)
        #expect(
            pro.inForce(at: Self.now, released: last + 1)
                == .free(.account, lapse: .releaseAfterUpdates(updatesThrough: last)))
    }

    // A token cut to fit the service's signing budget leaves out a license's oldest year, so a release dated before
    // the next one gets nothing and is said to be before the years listed, never after the last.
    @Test func aReleaseBeforeTheOldestListedYearRunsFree() throws {
        let renewed = Self.now.addingTimeInterval(-10 * Self.day)
        let later = Self.now.addingTimeInterval(400 * Self.day)
        var pro = Self.pro
        pro.updateWindows = [
            UpdateWindow(from: renewed, until: renewed.addingTimeInterval(365 * Self.day)),
            UpdateWindow(from: later, until: later.addingTimeInterval(365 * Self.day)),
        ]
        let before = EditionLapse.releaseBeforeListedUpdates(from: renewed)
        for released in [renewed - 1, Self.now.addingTimeInterval(-500 * Self.day), Date(timeIntervalSince1970: 0)] {
            #expect(!pro.covers(released: released))
            #expect(pro.inForce(at: Self.now, released: released) == .free(.account, lapse: before), "\(released)")
        }
        #expect(pro.inForce(at: Self.now, released: renewed) == pro)
        #expect(
            UpdateWindow.lapse(released: later - 1, in: try #require(pro.updateWindows))
                == .releaseBetweenUpdates(ended: renewed.addingTimeInterval(365 * Self.day), renewed: later))
        let last = try #require(pro.updatesThrough)
        #expect(
            pro.inForce(at: Self.now, released: last + 1)
                == .free(.account, lapse: .releaseAfterUpdates(updatesThrough: last)))
    }

    // A Debug build or one from source has no release date; Team and the beta have no year of updates.
    @Test func aBuildWithoutADateOrALicenceWithoutAYearIsCovered() {
        #expect(Self.pro.covers(released: nil))
        let team = Entitlement(edition: .team, basis: .account, features: Set(EditionFeature.allCases))
        #expect(team.covers(released: .distantFuture))
        #expect(Entitlement.beta.covers(released: .distantFuture))
    }

    // A build without the private package before 1.0.0: everything, no limit, no account and no end.
    @Test func aBuildWithoutThePrivatePackageBeforeOnePointZeroRunsEverything() {
        let beta = Entitlement.beta
        #expect(beta.basis == .beta)
        #expect(beta.features == EditionFeature.allCases.sorted())
        #expect(beta.machineLimit == nil)
        #expect(beta.validThrough == nil && beta.updatesThrough == nil && beta.lapse == nil)
        #expect(beta.inForce(at: .distantFuture, released: .distantFuture) == beta)
    }

    @Test func featuresAreSortedOnceAndCrossWhole() throws {
        let entitlement = Entitlement(
            edition: .pro, basis: .account, features: [.watchdog, .agentSandbox, .moreMachines],
            updateWindows: [UpdateWindow(from: Self.now, until: Self.now)], validThrough: Self.now, lapse: nil,
            renewalPrice: RenewalPrice(amount: Decimal(string: "12.34") ?? 0, currency: "USD"))
        #expect(entitlement.features == [.agentSandbox, .moreMachines, .watchdog])
        for value in [
            entitlement, .beta, .free(.builtFromSource), .free(.account, lapse: .ended(on: Self.now)),
            .free(.account, lapse: .unconfirmed(since: Self.now)),
            .free(.account, lapse: .releaseAfterUpdates(updatesThrough: Self.now)),
            .free(.account, lapse: .releaseBetweenUpdates(ended: Self.now, renewed: Self.now + Self.day)),
            .free(.account, lapse: .releaseBeforeListedUpdates(from: Self.now)), .free(.account, lapse: .unreadable),
            .free(.account, lapse: .macLimit(holders: ["Studio", "Mini"])),
            .free(.account, lapse: .removedFromAccount(on: Self.now)), .free(.account, lapse: .accountLocked),
        ] {
            let decoded = try JSONDecoder().decode(Entitlement.self, from: JSONEncoder().encode(value))
            #expect(decoded == value)
        }
        #expect(
            Set(EditionLapse.EncodedCase.allCases.map(\.rawValue)) == [
                "ended", "unconfirmed", "releaseAfterUpdates", "releaseBetweenUpdates", "releaseBeforeListedUpdates",
                "unreadable", "macLimit", "removedFromAccount", "accountLocked",
            ])
        let encoded = try JSONEncoder().encode(EditionLapse.releaseBetweenUpdates(ended: Self.now, renewed: Self.now))
        let object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: [String: Double]])
        #expect(object["releaseBetweenUpdates"].map { Set($0.keys) } == ["ended", "renewed"])
    }

    // `updatesThrough` is the last window's end and never stored, so a file written by hand, such as a Debug
    // osmatesd's TestEdition, can't make the two disagree.
    @Test func updatesThroughComesFromTheWindows() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let windows = #""updateWindows":[{"from":"1970-01-01T00:00:00Z","until":"2027-01-01T00:00:00Z"}]"#
        let pro = #"{"edition":"pro","basis":"account","features":["watchdog","moreMachines","watchdog"],"#
        let decoded = try decoder.decode(Entitlement.self, from: Data((pro + windows + "}").utf8))
        let end = try Date("2027-01-01T00:00:00Z", strategy: .iso8601)
        #expect(decoded.updatesThrough == end)
        #expect(decoded.features == [.moreMachines, .watchdog])
        for written in ["2027-01-01T00:00:00Z", "2026-06-01T00:00:00Z", "2031-01-01T00:00:00Z"] {
            let text = pro + windows + #","updatesThrough":"\#(written)"}"#
            let read = try decoder.decode(Entitlement.self, from: Data(text.utf8))
            #expect(read == decoded && read.updatesThrough == end, "\(written)")
        }
        let withoutWindows = try decoder.decode(
            Entitlement.self, from: Data((pro + #""updatesThrough":"2027-01-01T00:00:00Z"}"#).utf8))
        #expect(withoutWindows.updatesThrough == nil && withoutWindows.updateWindows == nil)
        let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(decoded)) as? [String: Any]
        #expect(encoded?["updatesThrough"] == nil && encoded?["updateWindows"] != nil)
        var renewed = decoded
        renewed.updateWindows?.append(
            UpdateWindow(from: Self.now, until: Self.now.addingTimeInterval(365 * Self.day)))
        #expect(renewed.updatesThrough == Self.now.addingTimeInterval(365 * Self.day))
    }

    // Pro bought before 1.0 covers every release until 1.0's date starts its year, and says which release that is
    // (ADR-0222); an entitlement written before the field reads as before.
    @Test func proWhoseYearWaitsForAReleaseCoversEveryRelease() throws {
        let waiting = Entitlement(
            edition: .pro, basis: .account, features: Set(EditionFeature.allCases), updatesFrom: "1.0.0",
            validThrough: Self.now.addingTimeInterval(14 * Self.day))
        #expect(waiting.covers(released: .distantFuture) && waiting.updatesThrough == nil)
        #expect(waiting.inForce(at: Self.now, released: Self.now) == waiting)
        #expect(waiting.standing == "This Mac runs OSMates Pro.")
        #expect(waiting.updatesFromName == "1.0")
        let encoded = try JSONEncoder().encode(waiting)
        #expect(try JSONDecoder().decode(Entitlement.self, from: encoded) == waiting)
        let object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(object["updatesFrom"] as? String == "1.0.0" && object["updateWindows"] == nil)
        let pro = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Self.pro)) as? [String: Any]
        #expect(pro?["updatesFrom"] == nil && Self.pro.updatesFromName == nil)
        let before = #"{"edition":"pro","basis":"account","features":["watchdog"]}"#
        #expect(try JSONDecoder().decode(Entitlement.self, from: Data(before.utf8)).updatesFrom == nil)
        for (version, name) in [("2.0.0", "2.0"), ("1.2.3", "1.2.3"), ("1.0.10", "1.0.10"), ("1.0", "1.0")] {
            var later = waiting
            later.updatesFrom = version
            #expect(later.updatesFromName == name, "\(version)")
        }
    }

    // The version alone tells whether a build is before 1.0.0: a beta of Sparkle's channel from 1.0.0 on is not.
    @Test func onlyTheVersionSaysABuildIsBeforeOnePointZero() {
        #expect(EditionBuild(version: "0.1.0", channel: nil, released: nil).isBeforeOnePointZero)
        #expect(EditionBuild(version: "0.9.0", channel: "", released: nil).isBeforeOnePointZero)
        #expect(EditionBuild(version: "0.9.0", channel: "beta", released: nil).isBeforeOnePointZero)
        #expect(!EditionBuild(version: "1.2.0", channel: "beta", released: nil).isBeforeOnePointZero)
        #expect(!EditionBuild(version: "1.0.0", channel: "beta", released: nil).isBeforeOnePointZero)
        #expect(!EditionBuild(version: "1.0.0", channel: "", released: nil).isBeforeOnePointZero)
        #expect(!EditionBuild(version: "2.3.4", channel: nil, released: nil).isBeforeOnePointZero)
    }

    @Test func readsTheReleaseDateTheReleaseWrites() {
        let build = EditionBuild(version: "1.0.0", channel: "", releaseDate: "2026-11-10T08:30:00Z")
        #expect(build.released == Date(timeIntervalSince1970: 1_794_299_400))
        for unreadable in [nil, "", "$(OSMATES_RELEASE_DATE)", "10 November 2026"] {
            #expect(EditionBuild(version: "1.0.0", channel: nil, releaseDate: unreadable).released == nil)
        }
    }
}
