import OSMatesDomain
import OSMatesTesting
import Testing

// What servicing-stop takes from the start after its forced stop (ADR-0060 decision 11).
struct ForcedStartOutcomeTests {
    // The ISO run of 2026-10-18: Windows RE's Startup Repair rolled the update back and powered the clone off.
    @Test func aGuestThatTurnsItselfOffAnswersOnlyThroughItsNextStart() {
        let outcome = ForcedStartOutcome(state: .stopped, detail: nil)
        #expect(outcome == .turnedItselfOff)
        #expect(outcome?.isAnswer == false)
        #expect(outcome?.description == "turned itself off")
    }

    @Test func aStartUnderWaySettlesNothing() {
        for state in [VirtualMachineState.starting, .running, .stopping] {
            #expect(ForcedStartOutcome(state: state, detail: "detail") == nil, "\(state)")
        }
        #expect(ForcedStartOutcome(screen: "Getting ready\nDon't turn off your PC") == nil)
    }

    @Test func aFailureAnswersOnlyAsALoopThatNamesItsStopCode() {
        let loop =
            "Windows restarted 5 times in a row, each within 3 minutes of starting, so OSMates turned it off. Its "
            + "screen showed Stop code: PHASE1_INITIALIZATION_FAILED (0x32)."
        #expect(ForcedStartOutcome(state: .failed, detail: loop)?.isAnswer == true)
        #expect(ForcedStartOutcome(state: .failed, detail: loop)?.description == loop)
        let exited = ForcedStartOutcome(state: .failed, detail: "The worker exited without reporting a final state.")
        #expect(exited?.isAnswer == false)
    }

    @Test func readsTheRecoveryKeyPromptBeforeWindowsRE() {
        let unlock = "BitLocker\nEnter the recovery key for this drive\nSkip this drive\nChoose an option"
        #expect(ForcedStartOutcome(screen: unlock) == .askedForTheRecoveryKey)
        #expect(ForcedStartOutcome(screen: "Automatic Repair\nYour PC did not start correctly") == .reachedWindowsRE)
        #expect(ForcedStartOutcome(screen: "Choose an option\nContinue\nTroubleshoot")?.isAnswer == true)
    }

    @Test func readsTheRepairsInStartupRepairsLog() {
        let log = """
            Startup Repair diagnosis and repair log\r
            ---------------------------\r
            Number of repair attempts: 1\r
            \r
            Test Performed: \r
            ---------------------------\r
            Name: Check for pending package install\r
            Result: Completed successfully. Error code =  0x0\r
            Time taken = 1797 ms\r
            \r
            Root cause found: \r
            ---------------------------\r
            A recently serviced boot binary is corrupt.\r
            \r
            Repair action: Abort pending update installations\r
            Result: Completed successfully. Error code =  0x0\r
            Time taken = 4329 ms\r
            """
        #expect(ForcedStartOutcome.repairs(inStartupRepairLog: log) == ["Abort pending update installations"])
        #expect(ForcedStartOutcome.repairs(inStartupRepairLog: "Startup Repair diagnosis and repair log\r\n").isEmpty)
    }
}
