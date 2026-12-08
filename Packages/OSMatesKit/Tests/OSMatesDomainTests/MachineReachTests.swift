import Foundation
import OSMatesDomain
import Testing

// What a machine reaches comes from its settings alone, for every combination of them (ADR-0243).
@Suite struct MachineReachTests {
    static let shareChoices: [[SharedFolder]] = [
        [], [SharedFolder(name: "src", folder: URL(filePath: "/Users/me/src"))],
        [SharedFolder(name: "docs", folder: URL(filePath: "/Users/me/docs"), readOnly: true)],
    ]
    static let egressChoices: [EgressPolicy?] = [
        nil, EgressPolicy(mode: .allowlist, rules: [try! EgressRule("pypi.org"), try! EgressRule("preset:github")]),
        EgressPolicy(mode: .blocked, rules: [try! EgressRule("pypi.org")]),
    ]
    static let usb = USBDeviceKey(vendorID: 0x046d, productID: 0xc52b)
    static let forward = PortForward(hostPort: 8080, guestPort: 80)

    @Test(arguments: GuestOperatingSystem.allCases)
    func everyCombinationGivesItsTable(_ system: GuestOperatingSystem) throws {
        var counted = 0
        for shares in Self.shareChoices {
            for clipboard in ClipboardSharing.allCases {
                for dragAndDrop in [nil, false] as [Bool?] {
                    for egress in Self.egressChoices {
                        for credentials in [[], ["github"]] as [[String]] {
                            for usbDevices in [[], [Self.usb]] as [[USBDeviceKey]] {
                                for forwards in [nil, [Self.forward]] as [[PortForward]?] {
                                    var machine = MachineConfiguration(
                                        name: "vm", operatingSystem: system, cpuCount: 2, memorySize: 4 << 30,
                                        diskSize: 32 << 30, network: nil, account: GuestAccount(user: "me"),
                                        clipboard: clipboard, dragAndDrop: dragAndDrop, shares: shares,
                                        forwards: forwards, egress: egress)
                                    machine.usbDevices = usbDevices
                                    let reach = MachineReach(
                                        machine, usbDevices: machine.usbDevices, credentials: credentials,
                                        agents: [])
                                    try check(reach, of: machine, credentials: credentials)
                                    counted += 1
                                }
                            }
                        }
                    }
                }
            }
        }
        #expect(counted == 3 * 4 * 2 * 3 * 2 * 2 * 2)
    }

    private func check(_ reach: MachineReach, of machine: MachineConfiguration, credentials: [String]) throws {
        let system = machine.operatingSystem
        #expect(reach.shares.map(\.name) == machine.shares.map(\.name))
        #expect(reach.shares.map(\.readOnly) == machine.shares.map(\.readOnly))
        #expect(reach.clipboard == (ClipboardSharing.sharesWithTheMac(system) ? machine.clipboard : nil))
        #expect(reach.dragAndDrop == (DragAndDrop.takesFiles(system) ? machine.dragAndDrop != false : nil))
        let policy = machine.egress ?? .open
        #expect(reach.network.mode == policy.mode)
        #expect(reach.network.rules == (policy.mode == .allowlist ? 2 : 0))
        #expect(reach.credentials == credentials)
        #expect(reach.usbDevices == (machine.usbDevices ?? []))
        #expect(reach.forwards == (machine.forwards ?? []))

        let crosses =
            !machine.shares.isEmpty || reach.clipboard.map { $0 != .off } == true || reach.dragAndDrop == true
            || !(machine.usbDevices ?? []).isEmpty || !(machine.forwards ?? []).isEmpty
        #expect(reach.isIsolated == (!crosses && policy.mode != .open))
        #expect(reach.reachesNothing == (!crosses && policy.mode == .blocked && credentials.isEmpty))
    }

    @Test func dragAndDropIsOnUntilTurnedOff() throws {
        var machine = MachineSettingChangeTests.machine(.windows)
        var spec = MachineSettingChangeTests.spec(of: machine)
        #expect(machine.dragAndDrop == nil && spec.dragAndDrop == nil)

        let off = MachineSettingChange.dragAndDrop(false)
        try off.validate(for: spec)
        off.apply(to: &machine)
        off.apply(to: &spec)
        #expect(machine.dragAndDrop == false && spec.dragAndDrop == false)
        #expect(off.timing == .live && off.description == "drag and drop off")

        MachineSettingChange.dragAndDrop(true).apply(to: &machine)
        #expect(machine.dragAndDrop == nil, "on is what absent means")
        #expect(MachineDetails(machine).dragAndDrop == nil)
    }

    // Off is never refused; on only where the guest takes files across its window.
    @Test func onlyWindowsAndMacOSTakeDragAndDrop() throws {
        for system in GuestOperatingSystem.allCases {
            let spec = MachineSettingChangeTests.spec(of: MachineSettingChangeTests.machine(system))
            try MachineSettingChange.dragAndDrop(false).validate(for: spec)
            if DragAndDrop.takesFiles(system) {
                try MachineSettingChange.dragAndDrop(true).validate(for: spec)
            } else {
                #expect(throws: DragAndDropError.notOnThisGuest(system)) {
                    try MachineSettingChange.dragAndDrop(true).validate(for: spec)
                }
            }
        }
        #expect(
            ManagedPolicy(dragAndDrop: false).refusal(of: .dragAndDrop(true), current: .open) == .allowDragAndDrop)
        #expect(ManagedPolicy(dragAndDrop: false).refusal(of: .dragAndDrop(false), current: .open) == nil)
    }
}

// ADR-0242.
@Suite struct EgressRequestTests {
    @Test func aRequestAddsItsRuleAndNeverNarrows() throws {
        let rule = try EgressRule("example.com")
        let request = EgressEdit.request(EgressRequest(rule: rule, reason: "curl example.com"))
        let policy = EgressPolicy(mode: .allowlist, rules: [try EgressRule("pypi.org")])

        #expect(request.applied(to: policy).rules == policy.rules + [rule])
        #expect(request.applied(to: policy).mode == .allowlist)
        #expect(!request.narrows(policy))
        #expect(request.description == "egress request for example.com: curl example.com")
    }

    @Test func aReasonIsSaidAndShort() throws {
        let rule = try EgressRule("example.com")
        #expect(throws: EgressRequestError.noReason) { try EgressRequest(rule: rule, reason: " \n").validate() }
        let long = String(repeating: "a", count: EgressRequest.maximumReason + 1)
        #expect(throws: EgressRequestError.reasonTooLong(long.count)) {
            try EgressRequest(rule: rule, reason: long).validate()
        }
        try EgressRequest(rule: rule, reason: "pip install needs it").validate()
    }

    // A preset or a range is more than the one destination the person answers for.
    @Test func aRequestNamesOneDestination() throws {
        for text in ["*.example.com", "tcp example.com:22", "203.0.113.7", "[2001:db8::7]:443", "tcp host:8080"] {
            try EgressRequest(rule: try EgressRule(text), reason: "the build needs it").validate()
        }
        for text in ["preset:packages", "203.0.113.0/24", "[2001:db8::/32]"] {
            let rule = try EgressRule(text)
            #expect(throws: EgressRequestError.notOneDestination(rule.description)) {
                try EgressRequest(rule: rule, reason: "the build needs it").validate()
            }
        }
    }

    // The model's words reach the person escaped, and the question is for that request alone.
    @Test func theQuestionShowsTheReasonEscaped() throws {
        let question = EgressQuestion(
            machine: VirtualMachineID(), machineName: "dev", rule: try EgressRule("example.com"),
            reason: "need it\u{202E}\u{1B}[2J")
        #expect(question.shownReason == "need it\\u{202e}\\u{1b}[2J")
        let subject = ApprovalSubject.egress(question)
        #expect(subject.isOneOperation)
        #expect(subject.summary == "let dev reach example.com")
        #expect(subject.machineName == "dev")
        #expect(subject.encodedCase == .egress)
    }

    @Test func aRefusalSaysItIsMeant() {
        let block = EgressBlock(destination: "example.com", port: 443, transport: .tcp, reason: .noRule)
        #expect(block.description == "its network access refused tcp example.com:443 on purpose: no rule allows it")
    }
}
