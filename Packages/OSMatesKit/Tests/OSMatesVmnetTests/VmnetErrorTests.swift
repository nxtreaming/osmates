import OSMatesDomain
import Testing
import vmnet

@testable import OSMatesVmnet

@Suite struct VmnetErrorTests {
    @Test func namesTheStepAndTheCause() {
        #expect(
            VmnetError.noAnswer(.createNetwork, after: .seconds(8)).problem(at: .createNetwork)
                == HostNetworkProblem(step: .createNetwork, cause: .noAnswer(afterMilliseconds: 8000)))
        #expect(
            VmnetError.pending(.startInterface, waited: .milliseconds(12_500)).problem(at: .startInterface)
                == HostNetworkProblem(step: .startInterface, cause: .pending(waitedMilliseconds: 12_500)))
        let busy = VmnetError(operation: .startInterface, status: .VMNET_SHARING_SERVICE_BUSY)
        #expect(
            busy.problem(at: .startInterface)
                == HostNetworkProblem(
                    step: .startInterface,
                    cause: .refused(status: 1009, meaning: "the network sharing service is busy")))
    }

    @Test(arguments: [
        vmnet_return_t.VMNET_FAILURE, .VMNET_MEM_FAILURE, .VMNET_INVALID_ARGUMENT, .VMNET_SETUP_INCOMPLETE,
        .VMNET_INVALID_ACCESS, .VMNET_PACKET_TOO_BIG, .VMNET_BUFFER_EXHAUSTED, .VMNET_TOO_MANY_PACKETS,
        .VMNET_SHARING_SERVICE_BUSY, .VMNET_NOT_AUTHORIZED,
    ])
    func wordsEveryStatus(_ status: vmnet_return_t) {
        let problem = VmnetError(operation: .createNetwork, status: status).problem(at: .createNetwork)
        guard case .refused(let raw, let meaning) = problem.cause else {
            Issue.record("\(problem)")
            return
        }
        #expect(raw == status.rawValue)
        #expect(meaning != "unknown status")
    }

    @Test func describesTheLimitInSeconds() {
        #expect(
            VmnetError.noAnswer(.createNetwork, after: .seconds(8)).description
                == "Could not create the network: vmnet did not answer within 8 seconds.")
        #expect(
            VmnetError.pending(.startInterface, waited: .milliseconds(61_500)).description
                == "Did not start an interface on the network: an earlier vmnet call has not answered for 61.5 seconds."
        )
    }
}
