import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// ADR-0151 point 4.
@MainActor @Suite(.timeLimit(.minutes(1))) struct PairingModelTests {
    static let fingerprint = DeviceFingerprint(spki: Data("laptop".utf8))

    @Test func theHostWaitsThenTakesTheCodeTheOtherMacShows() async throws {
        let service = FakeRemoteDeviceService()
        let model = PairingModel(service: service, connect: { _ in FakeLineChannel() })
        await model.openWindow()
        guard case .waiting(let until)? = model.host else {
            Issue.record("not waiting: \(String(describing: model.host))")
            return
        }
        #expect(until != nil)

        await service.asked(by: "Laptop", fingerprint: Self.fingerprint, code: "042917")
        try await eventually(timeout: .seconds(10)) {
            if case .asking("Laptop", Self.fingerprint, 5, false)? = model.host { true } else { false }
        }
        await model.type("000000")
        #expect(model.host == .asking(name: "Laptop", fingerprint: Self.fingerprint, triesLeft: 4, wrong: true))
        await model.type("042 917")
        guard case .paired(let mac)? = model.host else {
            Issue.record("not paired")
            return
        }
        #expect(mac.name == "Laptop")
        #expect(await service.typed == ["000000", "042 917"])
        await model.closeWindow()
        #expect(model.host == nil)
    }

    @Test func theOtherMacShowsTheCodeAndKeepsOnlyWhatThePersonConfirms() async throws {
        let channel = FakeLineChannel()
        let asked = Locked<[RemoteMacRequest]>([])
        let model = PairingModel(service: FakeRemoteDeviceService()) { request in
            asked.withLock { $0.append(request) }
            return channel
        }
        await model.join("100.64.0.2")
        #expect(asked.withLock { $0 } == [RemoteMacRequest(mac: "100.64.0.2", route: .pair)])
        channel.deliver(
            DeviceFrames.encode(PairingProgress.code("042917", host: "Studio", fingerprint: Self.fingerprint)))
        try await eventually(timeout: .seconds(10)) {
            model.joining == .code("042917", host: "Studio", fingerprint: Self.fingerprint)
        }

        channel.deliver(DeviceFrames.encode(PairingProgress.hostPaired(host: "Studio", as: "Laptop")))
        try await eventually(timeout: .seconds(10)) { model.joining == .confirm(host: "Studio", as: "Laptop") }
        await model.confirm(true)
        #expect(channel.sent == [DeviceFrames.encode(PairingProgress.keep(true))])

        let kept = RemoteMac(name: "Studio", fingerprint: Self.fingerprint, address: "100.64.0.2", pairedAt: .now)
        channel.deliver(DeviceFrames.encode(PairingProgress.kept(kept)))
        try await eventually(timeout: .seconds(10)) { model.joining == .kept(kept) }
        channel.end()
        try await Task.sleep(for: .milliseconds(20))
        #expect(model.joining == .kept(kept), "the end after a kept pairing changes nothing")
    }

    @Test func aConnectionThatEndsEarlySaysSo() async throws {
        let channel = FakeLineChannel()
        let model = PairingModel(service: FakeRemoteDeviceService(), connect: { _ in channel })
        await model.join("studio.local")
        channel.end()
        try await eventually(timeout: .seconds(10)) {
            if case .failed? = model.joining { true } else { false }
        }

        let refusing = PairingModel(service: FakeRemoteDeviceService()) { _ in
            throw ServiceError.remoteUnavailable("studio.local didn't answer on port 7331")
        }
        await refusing.join("studio.local")
        guard case .failed(let reason)? = refusing.joining else {
            Issue.record("no failure")
            return
        }
        #expect(reason.contains("studio.local didn't answer"))
    }

    // A host on another version of the device protocol: the sheet says which Mac to update.
    @Test func aRefusalIsExplainedByItsCode() async throws {
        let channel = FakeLineChannel()
        let model = PairingModel(service: FakeRemoteDeviceService(), connect: { _ in channel })
        await model.join("studio.local")
        channel.deliver(
            DeviceFrames.encode(
                PairingProgress.refused(
                    DeviceRefusal(code: "deviceProtocolMismatch", message: "studio.local", version: 2))))
        try await eventually(timeout: .seconds(10)) { if case .failed? = model.joining { true } else { false } }
        guard case .failed(let reason)? = model.joining else { return }
        #expect(reason.contains("Update OSMates on studio.local"))
    }

    // A close while osmatesd opens the window waits for it, closes it, and shows nothing of it.
    @Test func aCloseBeforeTheWindowOpensClosesItOnceItOpens() async throws {
        let service = FakeRemoteDeviceService()
        await service.hold()
        let model = PairingModel(service: service, connect: { _ in FakeLineChannel() })
        let opening = Task { await model.openWindow() }
        try await eventually(timeout: .seconds(10)) { await service.waiting == 1 }
        #expect(model.host == .opening)

        let closing = Task { await model.closeWindow() }
        try await eventually(timeout: .seconds(10)) { model.host == nil }
        await service.release()
        await opening.value
        await closing.value

        #expect(model.host == nil && model.failure == nil, "the late window shows nothing")
        #expect(await service.closes == 1)
        #expect(await service.status.open == false)
    }

    // The sheet closed and opened again before the first open answered: the close runs between the two opens.
    @Test func aLateOpenLeavesAWindowOpenedAgain() async throws {
        let service = FakeRemoteDeviceService()
        await service.hold()
        let model = PairingModel(service: service, connect: { _ in FakeLineChannel() })
        let first = Task { await model.openWindow() }
        try await eventually(timeout: .seconds(10)) { await service.waiting == 1 }
        let closing = Task { await model.closeWindow() }
        try await eventually(timeout: .seconds(10)) { model.host == nil }
        let second = Task { await model.openWindow() }
        try await eventually(timeout: .seconds(10)) { model.host == .opening }

        await service.release()
        await first.value
        await closing.value
        await second.value

        guard case .waiting? = model.host else {
            Issue.record("not waiting: \(String(describing: model.host))")
            return
        }
        #expect(await service.closes == 1, "only the person's close")
        #expect(await service.status.open)
        await model.closeWindow()
    }

    // osmatesd answers each request on its own task: an open sent while it still closes could land first and be closed.
    @Test func anOpenAfterACloseWaitsForTheClose() async throws {
        let service = FakeRemoteDeviceService()
        let model = PairingModel(service: service, connect: { _ in FakeLineChannel() })
        await model.openWindow()
        await service.hold()
        let closing = Task { await model.closeWindow() }
        try await eventually(timeout: .seconds(10)) { await service.waiting == 1 }
        let opening = Task { await model.openWindow() }
        try await eventually(timeout: .seconds(10)) { model.host == .opening }
        try await Task.sleep(for: .milliseconds(50))
        #expect(await service.waiting == 1, "the open isn't sent while osmatesd closes")

        await service.release()
        await closing.value
        await opening.value

        guard case .waiting? = model.host else {
            Issue.record("not waiting: \(String(describing: model.host))")
            return
        }
        #expect(await service.closes == 1)
        #expect(await service.status.open, "the close ended the first window, not the second")
        await model.closeWindow()
    }

    // A long poll osmatesd answers after the sheet closed, or closed and opened again, changes nothing: neither its
    // window nor its failure.
    @Test func aStatusAnsweredLateChangesNothing() async throws {
        let asking = PairingStatus(
            open: true, askingName: "Studio", askingFingerprint: Self.fingerprint, sequence: 99)
        let answers: [Result<PairingStatus, ServiceError>] = [
            .success(asking), .failure(.remoteUnavailable("osmatesd restarted")),
        ]
        for answer in answers {
            let service = FakeRemoteDeviceService()
            await service.holdStatuses()
            let model = PairingModel(service: service, connect: { _ in FakeLineChannel() })
            await model.openWindow()
            try await eventually(timeout: .seconds(10)) { await service.waitingStatuses == 1 }
            await model.closeWindow()
            await model.openWindow()
            try await eventually(timeout: .seconds(10)) { await service.waitingStatuses == 2 }

            await service.answerStatus(answer)
            try await Task.sleep(for: .milliseconds(50))
            guard case .waiting? = model.host else {
                Issue.record("\(answer): not waiting: \(String(describing: model.host))")
                return
            }
            #expect(model.failure == nil, "\(answer) for the closed window")

            await model.closeWindow()
            await service.answerStatus(answer)
            try await Task.sleep(for: .milliseconds(50))
            #expect(model.host == nil && model.failure == nil, "\(answer) after the close")
            await service.releaseStatuses()
        }
    }

    @Test func aCodeAnsweredAfterACloseChangesNothing() async throws {
        let service = FakeRemoteDeviceService()
        let model = PairingModel(service: service, connect: { _ in FakeLineChannel() })
        await model.openWindow()
        await service.asked(by: "Mac mini", fingerprint: Self.fingerprint, code: "042917")
        try await eventually(timeout: .seconds(10)) { if case .asking? = model.host { true } else { false } }
        await service.hold()
        let typing = Task { await model.type("042917") }
        try await eventually(timeout: .seconds(10)) { await service.waiting == 1 }

        let closing = Task { await model.closeWindow() }
        try await eventually(timeout: .seconds(10)) { model.host == nil }
        await service.release()
        await typing.value
        await closing.value

        #expect(model.host == nil && model.failure == nil)
        #expect(await service.typed == ["042917"])
        #expect(await service.closes == 1, "the close went after the code")
    }

    // The keep the person chose never reached the other Mac.
    @Test func aConfirmationThatIsNotSentSaysSo() async throws {
        let channel = FakeLineChannel()
        let model = PairingModel(service: FakeRemoteDeviceService(), connect: { _ in channel })
        await model.join("studio.local")
        channel.deliver(DeviceFrames.encode(PairingProgress.hostPaired(host: "Studio", as: "Laptop")))
        try await eventually(timeout: .seconds(10)) { model.joining == .confirm(host: "Studio", as: "Laptop") }

        channel.refuse()
        await model.confirm(true)

        guard case .failed? = model.joining else {
            Issue.record("no failure: \(String(describing: model.joining))")
            return
        }
        #expect(channel.closed && channel.sent.isEmpty)
    }

    // Connections the test answers when it chooses, one waiting per address.
    actor Connections {
        private var waiting: [String: CheckedContinuation<any LineChannel, any Error>] = [:]

        func connect(_ request: RemoteMacRequest) async throws -> any LineChannel {
            try await withCheckedThrowingContinuation { waiting[request.mac] = $0 }
        }

        func isWaiting(_ mac: String) -> Bool {
            waiting[mac] != nil
        }

        func answer(_ mac: String, with result: Result<any LineChannel, any Error>) {
            waiting.removeValue(forKey: mac)?.resume(with: result)
        }
    }

    static let refused = ServiceError.remoteUnavailable("studio.local didn't answer on port 7331")

    @Test func aConnectionOrFailureThatComesAfterCancelOrAnotherJoinChangesNothing() async throws {
        let connections = Connections()
        let model = PairingModel(service: FakeRemoteDeviceService()) { try await connections.connect($0) }
        let code = DeviceFrames.encode(PairingProgress.code("042917", host: "Studio", fingerprint: Self.fingerprint))

        for outcome in ["connection", "failure"] {
            let cancelled = Task { await model.join("studio.local") }
            try await eventually(timeout: .seconds(10)) { await connections.isWaiting("studio.local") }
            #expect(model.joining == .connecting)
            model.leave()
            let late = FakeLineChannel()
            await connections.answer(
                "studio.local", with: outcome == "connection" ? .success(late) : .failure(Self.refused))
            await cancelled.value
            #expect(model.joining == nil, "\(outcome) after a cancel")
            #expect(late.closed == (outcome == "connection"), "\(outcome) after a cancel")
        }

        for outcome in ["connection", "failure"] {
            let replaced = Task { await model.join("studio.local") }
            try await eventually(timeout: .seconds(10)) { await connections.isWaiting("studio.local") }
            let replacing = Task { await model.join("100.64.0.2") }
            try await eventually(timeout: .seconds(10)) { await connections.isWaiting("100.64.0.2") }
            let current = FakeLineChannel()
            await connections.answer("100.64.0.2", with: .success(current))
            await replacing.value
            current.deliver(code)
            try await eventually(timeout: .seconds(10)) {
                model.joining == .code("042917", host: "Studio", fingerprint: Self.fingerprint)
            }

            let late = FakeLineChannel()
            await connections.answer(
                "studio.local", with: outcome == "connection" ? .success(late) : .failure(Self.refused))
            await replaced.value
            #expect(late.closed == (outcome == "connection"), "\(outcome) after another join")
            current.deliver(DeviceFrames.encode(PairingProgress.hostPaired(host: "Studio", as: "Laptop")))
            try await eventually(timeout: .seconds(10)) { model.joining == .confirm(host: "Studio", as: "Laptop") }
            await model.confirm(true)
            #expect(current.sent == [DeviceFrames.encode(PairingProgress.keep(true))] && late.sent.isEmpty)
            model.leave()
            #expect(current.closed)
        }

        // A join whose lines are being read, then another: the first reader's end says nothing of the second.
        let first = FakeLineChannel()
        let reading = Task { await model.join("studio.local") }
        try await eventually(timeout: .seconds(10)) { await connections.isWaiting("studio.local") }
        await connections.answer("studio.local", with: .success(first))
        await reading.value
        let next = Task { await model.join("100.64.0.2") }
        try await eventually(timeout: .seconds(10)) { await connections.isWaiting("100.64.0.2") }
        try await Task.sleep(for: .milliseconds(50))
        #expect(first.closed && model.joining == .connecting)
        await connections.answer("100.64.0.2", with: .failure(Self.refused))
        await next.value
        guard case .failed(let reason)? = model.joining else {
            Issue.record("no failure: \(String(describing: model.joining))")
            return
        }
        #expect(reason.contains("studio.local didn't answer"))
    }
}
