import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// The account's refusals: what failed, the step, and Account Settings where it has the step.
@Suite(.timeLimit(.minutes(1))) struct AccountErrorWordsTests {
    @Test func aBuildWithoutAnAccountPointsAtTheOfficialApp() {
        let explanation = ServiceError.accountUnavailable.explanation
        #expect(explanation.problem == "This copy of OSMates has no account sign-in.")
        #expect(explanation.suggestion == "The official app from osmates.com signs in.")
        #expect(explanation.actions == [.openPage(.plans)])
        #expect(explanation.code == "accountUnavailable" && explanation.kind == .failed)
    }

    // Over SSH with nobody logged in at the Mac, the keychain is locked: log in once, or use a file.
    @Test func aLockedKeychainOffersTheActivationFile() {
        let explanation = ServiceError.accountKeychainUnavailable.explanation
        #expect(explanation.suggestion == "Log in at the Mac once, or use an activation file, which needs no keychain.")
        #expect(explanation.kind == .temporary)
    }

    // Each Mac reports its own name, so the names are the guest's words, which every surface marks.
    @Test func theMacLimitNamesTheMacsThatHoldIt() {
        let explanation = ServiceError.accountMacLimit(["Build Mac", "Studio", "Mini"]).explanation
        #expect(
            explanation.problem
                == "The account's 3 Macs are in use: \(guest: "Build Mac"), \(guest: "Studio") and \(guest: "Mini").")
        #expect(
            ServiceError.accountMacLimit(["Studio"]).explanation.problem
                == "The account's Mac is in use: \(guest: "Studio").")
        #expect(explanation.suggestion == "Remove one of them from the account, then try again.")
        #expect(explanation.actions == [.accountSettings])
        #expect(ServiceError.accountMacLimit([]).explanation.problem == "The account's Macs are all in use.")
    }

    @Test func aMacWithAnActivationFileStaysUntilItRunsOut() {
        let until = Date(timeIntervalSince1970: 1_827_619_200)
        let explanation = ServiceError.accountMacHeldOffline(name: "Studio", until: until).explanation
        #expect(
            explanation.problem
                == "\(guest: "Studio") can't be removed from the account until 2027-12-01, when its activation file "
                + "runs out.")
        #expect(explanation.kind == .failed)
    }

    @Test func onlyASignInThatMetNoAnswerIsTemporary() {
        let problems: [AccountSignInProblem] = [
            .denied, .expired, .cancelled, .notOpen, .callbackRefused, .refused(code: "invalid_grant"), .unreachable,
        ]
        #expect(Set(problems.map(\.encodedCase)) == Set(AccountSignInProblem.EncodedCase.allCases))
        for problem in problems {
            let explanation = ServiceError.accountSignInFailed(problem).explanation
            #expect(explanation.kind == (problem == .unreachable ? .temporary : .failed), "\(problem)")
            #expect(explanation.actions.isEmpty, "\(problem)")
        }
        #expect(
            ServiceError.accountSignInFailed(.refused(code: "invalid_grant")).explanation.problem
                == "The account service refused the sign-in (invalid_grant).")
    }

    @Test func aRefusedFileIsTheWrongFileAndSaysWhereToMakeOne() {
        let problems: [AccountFileProblem] = [
            .otherMac, .expired(on: Date(timeIntervalSince1970: 1_796_083_200)), .damaged, .notOSMates,
        ]
        #expect(Set(problems.map(\.encodedCase)) == Set(AccountFileProblem.EncodedCase.allCases))
        for problem in problems {
            #expect(ServiceError.accountFileRefused(problem).explanation.kind == .wrongInput, "\(problem)")
        }
        let other = ServiceError.accountFileRefused(.otherMac).explanation
        #expect(other.problem == "The activation file was made for another Mac.")
        #expect(
            other.suggestion
                == "Make one for this Mac's machine ID on account.osmates.com, in Account > Macs > Add a Mac without "
                + "internet.")
        #expect(other.actions == [.accountSettings])
        #expect(
            ServiceError.accountFileRefused(.expired(on: Date(timeIntervalSince1970: 1_796_083_200))).explanation
                .problem == "The activation file expired on 2026-12-01.")
    }

    @Test func signedOutTheAccountsCallsAskForASignIn() {
        let explanation = ServiceError.accountSignInRequired.explanation
        #expect(explanation.problem == "This Mac isn't signed in to an account.")
        #expect(explanation.actions == [.accountSettings])
    }

    // Each crosses XPC as itself.
    @Test func everyAccountErrorCrossesWhole() throws {
        let codes = ServiceError.EncodedCase.allCases.filter { $0.rawValue.hasPrefix("account") }
        #expect(codes.count == 8)
        for error in codes.flatMap(ServiceErrorSamples.samples(of:)) {
            #expect(try JSONDecoder().decode(ServiceError.self, from: JSONEncoder().encode(error)) == error)
        }
    }
}
