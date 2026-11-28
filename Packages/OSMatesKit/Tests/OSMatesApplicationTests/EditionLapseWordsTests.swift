import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// The account's step comes first, never that a plan adds the feature (ADR-0164 point 13).
@Suite(.timeLimit(.minutes(1))) struct EditionLapseWordsTests {
    static let day = Date(timeIntervalSince1970: 1_796_083_200)
    static let renewed = Date(timeIntervalSince1970: 1_797_811_200)
    static let holders = ["Build Mac", "Studio", "Ada's MacBook Pro"]
    static let onTheAccount: [EditionLapse] = [
        .macLimit(holders: holders), .macLimit(holders: []), .removedFromAccount(on: day), .accountLocked,
    ]

    @Test func theMacSaysWhyItsAccountGivesItFree() {
        #expect(
            Entitlement.free(.account, lapse: .macLimit(holders: Self.holders)).standing
                == "This Mac runs OSMates Free: the account's 3 Macs are in use.")
        #expect(
            Entitlement.free(.account, lapse: .macLimit(holders: ["Studio"])).standing
                == "This Mac runs OSMates Free: the account's Mac is in use.")
        #expect(
            Entitlement.free(.account, lapse: .macLimit(holders: [])).standing
                == "This Mac runs OSMates Free: the account's Macs are all in use.")
        #expect(
            Entitlement.free(.account, lapse: .removedFromAccount(on: Self.day)).standing
                == "This Mac runs OSMates Free: it was signed out by its account on 2026-12-01.")
        #expect(
            Entitlement.free(.account, lapse: .accountLocked).standing
                == "This Mac runs OSMates Free: its account is locked.")
    }

    @Test func aRefusedFeatureNamesTheAccountsStepAndNoPlan() {
        let suggestions = [
            "Its settings stay, and it works again once one of the account's Macs is removed: Build Mac, Studio or "
                + "Ada's MacBook Pro.",
            "Its settings stay, and it works again once one of the account's Macs is removed.",
            "Its settings stay, and it works again once this Mac signs in again.",
            "Its settings stay, and it works again once the account is unlocked.",
        ]
        for (lapse, suggestion) in zip(Self.onTheAccount, suggestions) {
            for feature in [EditionFeature.keepMacAwake, .auditExport] {
                let entitlement = Entitlement.free(.account, lapse: lapse)
                let explanation = ServiceError.editionRequired(feature, entitlement).explanation
                #expect(explanation.problem.description.hasSuffix(entitlement.standing), "\(lapse)")
                #expect(explanation.suggestion == suggestion, "\(lapse)")
                #expect(explanation.actions == [.accountSettings, .openPage(.plans)], "\(lapse)")
                #expect(explanation.kind == .failed)
            }
        }
    }

    @Test func theMachineLimitSaysTheAccountLiftsIt() {
        let suggestions = [
            "Shut one of them down, or wait for one to stop. This Mac runs any number again once one of the account's "
                + "Macs is removed: Build Mac, Studio or Ada's MacBook Pro.",
            "Shut one of them down, or wait for one to stop. This Mac runs any number again once one of the account's "
                + "Macs is removed.",
            "Shut one of them down, or wait for one to stop. This Mac runs any number again once it signs in again.",
            "Shut one of them down, or wait for one to stop. This Mac runs any number again once the account is "
                + "unlocked.",
        ]
        for (lapse, suggestion) in zip(Self.onTheAccount, suggestions) {
            let entitlement = Entitlement.free(.account, lapse: lapse)
            let explanation = ServiceError.editionMachineLimit(
                machine: "dev3", running: ["dev1", "dev2"], entitlement, canWait: true
            ).explanation
            #expect(
                explanation.problem.description
                    == "dev3 can't start while dev1 and dev2 run: OSMates Free runs two machines at once. "
                    + entitlement.standing)
            #expect(explanation.suggestion == suggestion, "\(lapse)")
            #expect(
                explanation.actions == [.start(machine: "dev3", withoutNetwork: false, queue: true), .accountSettings])
            #expect(explanation.kind == .temporary)
        }
    }

    // A renewal paid now covers releases dated from that day, so it never gives Pro to the release that runs.
    @Test func aReleasePastTheYearPromisesNoRenewalForIt() {
        let entitlement = Entitlement.free(.account, lapse: .releaseAfterUpdates(updatesThrough: Self.day))
        #expect(
            ServiceError.editionRequired(.keepMacAwake, entitlement).explanation.suggestion
                == "Its settings stay. A release from before that date turns it on, and a renewal gives Pro to releases "
                + "dated from the day you pay.")
    }

    // A release dated between a year and a late renewal runs Free for good: renewing is no step, a later release is.
    @Test func aReleaseBetweenALateRenewalAndTheYearBeforeSaysRenewingDoesntHelp() {
        let entitlement = Entitlement.free(
            .account, lapse: .releaseBetweenUpdates(ended: Self.day, renewed: Self.renewed))
        #expect(
            entitlement.standing
                == "This Mac runs OSMates Free: this release came out between the end of its Pro updates on 2026-12-01 "
                + "and their renewal on 2026-12-21.")
        let refusal = ServiceError.editionRequired(.keepMacAwake, entitlement).explanation
        #expect(
            refusal.suggestion
                == "Its settings stay. Renewing doesn't change this release, and a later one dated within the current "
                + "year of updates turns it on.")
        #expect(refusal.actions == [.accountSettings, .openPage(.plans)])
        let limit = ServiceError.editionMachineLimit(
            machine: "dev3", running: ["dev1", "dev2"], entitlement, canWait: false)
        #expect(limit.explanation.problem.description.hasSuffix(entitlement.standing))
    }

    // A release dated in a year the token left out runs Free whatever is renewed now; a later release is the step.
    @Test func aReleaseBeforeTheOldestListedYearSaysRenewingDoesntHelp() {
        let entitlement = Entitlement.free(.account, lapse: .releaseBeforeListedUpdates(from: Self.renewed))
        #expect(
            entitlement.standing
                == "This Mac runs OSMates Free: this release came out before the oldest year of Pro updates its "
                + "account lists, from 2026-12-21.")
        let refusal = ServiceError.editionRequired(.keepMacAwake, entitlement).explanation
        #expect(
            refusal.suggestion
                == "Its settings stay. Renewing doesn't change this release, and a later one dated within the current "
                + "year of updates turns it on.")
        #expect(refusal.actions == [.accountSettings, .openPage(.plans)])
    }

    // A Mac that never had a plan still hears what adds it.
    @Test func aMacWithoutALapseStillHearsThePlans() {
        let explanation = ServiceError.editionRequired(.keepMacAwake, .free(.account)).explanation
        #expect(explanation.suggestion == "OSMates Pro and Team add it.")
        #expect(explanation.actions == [.openPage(.plans), .accountSettings])
    }

    @Test func everyLapseHasItsOwnStanding() {
        let lapses: [EditionLapse] =
            [.ended(on: Self.day), .unconfirmed(since: Self.day), .releaseAfterUpdates(updatesThrough: Self.day)]
            + [.releaseBetweenUpdates(ended: Self.day, renewed: Self.renewed)]
            + [.releaseBeforeListedUpdates(from: Self.renewed), .unreadable] + Self.onTheAccount
        #expect(Set(lapses.map(\.encodedCase)) == Set(EditionLapse.EncodedCase.allCases))
        let standings = lapses.map { Entitlement.free(.account, lapse: $0).standing }
        #expect(Set(standings).count == lapses.count)
        for standing in standings {
            #expect(!standing.contains("\u{2014}") && !standing.contains("$"), "\(standing)")
        }
    }
}
