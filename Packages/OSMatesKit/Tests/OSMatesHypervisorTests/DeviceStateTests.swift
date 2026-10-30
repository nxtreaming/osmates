import Foundation
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesHypervisor

// Each device's saved state, captured while the machine holds its guest and restored into a device of a new machine
// over the same memory, as a revert to a snapshot with memory does (ADR-0064).

extension VirtqueueTests {
    @Test func restoresPositionsAndEventIndex() throws {
        descriptor(0, address: Self.buffers, length: 16, flags: 2)
        makeAvailable([0])
        var queue = queue(eventIndex: true)
        _ = try queue.takeAvailable(from: memory)
        let saved = queue.saved
        let restored = try Virtqueue(
            restoring: saved, maximumSize: 256, vectors: 2,
            features: VirtioPCIFunction.indirectDescriptors | VirtioPCIFunction.eventIndex, in: memory)
        #expect(restored.saved == saved)
        #expect(restored.saved.nextAvailable == 1 && restored.saved.nextUsed == 0)
    }

    @Test func rebuildsHeldChainsFromTheirHeads() throws {
        descriptor(2, address: Self.buffers, length: 12, flags: 1 | 2, next: 4)
        descriptor(4, address: Self.buffers + 0x100, length: 1514, flags: 2)
        makeAvailable([2])
        var queue = queue()
        let taken = try queue.takeAvailable(from: memory)
        let restored = try Virtqueue(
            restoring: queue.saved, maximumSize: 256, vectors: 1, features: VirtioPCIFunction.indirectDescriptors,
            in: memory)
        let held = try restored.heldChain(from: 2, in: memory)
        #expect(held.head == taken.first?.head)
        #expect(held.writable.map(\.length) == [12, 1514])
    }

    @Test func refusesAHeadOutsideTheRing() throws {
        let restored = try Virtqueue(
            restoring: queue(indirect: false).saved, maximumSize: 256, vectors: 1, features: 0, in: memory)
        #expect(throws: Virtqueue.Failure.self) { try restored.heldChain(from: Self.size, in: memory) }
    }

    @Test func refusesAQueueTheDriverCouldNotHaveSetUp() {
        var saved = queue(indirect: false).saved
        saved.size = 6
        #expect(throws: Virtqueue.Failure.self) {
            try Virtqueue(restoring: saved, maximumSize: 256, vectors: 1, features: 0, in: memory)
        }
        saved = queue(indirect: false).saved
        saved.deviceArea = Self.base + (1 << 20)
        #expect(throws: Virtqueue.Failure.self) {
            try Virtqueue(restoring: saved, maximumSize: 256, vectors: 1, features: 0, in: memory)
        }
        saved = queue(indirect: false).saved
        saved.nextAvailable = 9
        #expect(throws: Virtqueue.Failure.self, "more chains outstanding than the ring holds") {
            try Virtqueue(restoring: saved, maximumSize: 256, vectors: 1, features: 0, in: memory)
        }
        saved = queue(indirect: true).saved
        #expect(throws: Virtqueue.Failure.self, "indirect descriptors the driver did not take") {
            try Virtqueue(restoring: saved, maximumSize: 256, vectors: 1, features: 0, in: memory)
        }
    }
}

extension VirtioPCITests {
    @Test func restoresFeaturesStatusAndVectors() throws {
        let driver = VirtioDriver()
        let device = DeferredDevice(memory: driver.memory, driver: driver)
        driver.attach(device)
        driver.start(
            features: VirtioPCIFunction.version1 | VirtioPCIFunction.indirectDescriptors, queueSizes: [16],
            vectors: true)
        let room = driver.room(64)
        driver.post(on: 0, writable: [room])
        driver.notify(0)
        #expect(device.finish())
        #expect(driver.used(on: 0).map(\.written) == [64])
        let saved = device.deviceLock.withLock { device.capturedTransport() }
        let restored = DeferredDevice(memory: driver.memory, driver: driver)
        try restored.deviceLock.withLock { try restored.restoreTransport(saved, device: "the test's device") }
        restored.resumeTransport()
        driver.takeUp(restored)
        #expect(driver.common(0x14, width: 1) == 15, "DRIVER_OK and the rest")
        driver.setCommon(0x08, 0)
        #expect(driver.common(0x0C) == VirtioPCIFunction.indirectDescriptors)
        driver.setCommon(0x16, 0, width: 2)
        #expect(driver.common(0x1A, width: 2) == 1, "the queue's vector")
        #expect(driver.common(0x1C, width: 2) == 1, "enabled")
        // The device goes on where the saved one was: the next chain is the ring's second.
        let next = driver.room(32)
        driver.post(on: 0, writable: [next])
        driver.notify(0)
        #expect(restored.finish())
        #expect(driver.used(on: 0).map(\.written) == [32])
        #expect(driver.messages == [101, 101])
    }

    @Test func defersNotificationsWhileQuiesced() throws {
        let driver = VirtioDriver()
        let device = DeferredDevice(memory: driver.memory, driver: driver)
        driver.attach(device)
        driver.start(features: VirtioPCIFunction.version1, queueSizes: [16], vectors: true)
        device.quiesceTransport()
        device.change()
        #expect(driver.messages.isEmpty, "the configuration change waits")
        let saved = device.deviceLock.withLock { device.capturedTransport() }
        #expect(saved.deferred.vectors == [0])
        device.resumeTransport()
        #expect(driver.messages == [100])

        // A device restored from the save sends what waited once it resumes.
        let restored = DeferredDevice(memory: driver.memory, driver: driver)
        try restored.deviceLock.withLock { try restored.restoreTransport(saved, device: "the test's device") }
        #expect(driver.messages == [100])
        restored.resumeTransport()
        #expect(driver.messages == [100, 100])
    }

    @Test func refusesFeaturesTheDeviceDidNotOffer() throws {
        let driver = VirtioDriver()
        let device = DeferredDevice(memory: driver.memory, driver: driver)
        driver.attach(device)
        driver.start(features: VirtioPCIFunction.version1, queueSizes: [16])
        var saved = device.deviceLock.withLock { device.capturedTransport() }
        saved.negotiatedFeatures |= 1 << 40
        let restored = DeferredDevice(memory: driver.memory, driver: driver)
        #expect(throws: HypervisorError.self) {
            try restored.deviceLock.withLock { try restored.restoreTransport(saved, device: "the test's device") }
        }
    }

    // What a driver wrote before a FEATURES_OK the device refused, or after it cleared FEATURES_OK again, is its own
    // and restores; the queue keeps what the device took.
    @Test func restoresFeaturesADriverWroteOutsideFeaturesOK() throws {
        let driver = VirtioDriver()
        let device = DeferredDevice(memory: driver.memory, driver: driver)
        driver.attach(device)
        driver.start(features: VirtioPCIFunction.version1 | 1 << 40, queueSizes: [16])
        #expect(driver.common(0x14, width: 1) == 7, "FEATURES_OK did not stick")
        let refused = device.deviceLock.withLock { device.capturedTransport() }
        let first = DeferredDevice(memory: driver.memory, driver: driver)
        try first.deviceLock.withLock { try first.restoreTransport(refused, device: "the test's device") }
        #expect(first.deviceLock.withLock { first.capturedTransport() } == refused)

        driver.start(features: VirtioPCIFunction.version1 | VirtioPCIFunction.indirectDescriptors, queueSizes: [16])
        driver.setCommon(0x14, 7, width: 1)
        driver.setCommon(0x08, 0)
        driver.setCommon(0x0C, 0)
        driver.setCommon(0x08, 1)
        driver.setCommon(0x0C, 1 | 1 << 8)
        let cleared = device.deviceLock.withLock { device.capturedTransport() }
        #expect(cleared.queues[0].allowsIndirect && cleared.negotiatedFeatures == VirtioPCIFunction.version1 | 1 << 40)
        let second = DeferredDevice(memory: driver.memory, driver: driver)
        try second.deviceLock.withLock { try second.restoreTransport(cleared, device: "the test's device") }
        #expect(second.deviceLock.withLock { second.capturedTransport() } == cleared)
    }

    // While FEATURES_OK holds, a queue's flags are those of the features the driver took.
    @Test func refusesQueueFlagsTheDriverDidNotTake() throws {
        let driver = VirtioDriver()
        let device = DeferredDevice(memory: driver.memory, driver: driver)
        driver.attach(device)
        driver.start(features: VirtioPCIFunction.version1, queueSizes: [16])
        var saved = device.deviceLock.withLock { device.capturedTransport() }
        #expect(saved.status & VirtioPCIFunction.featuresOK != 0)
        saved.queues[0].allowsIndirect = true
        let restored = DeferredDevice(memory: driver.memory, driver: driver)
        #expect(throws: HypervisorError.self) {
            try restored.deviceLock.withLock { try restored.restoreTransport(saved, device: "the test's device") }
        }
    }
}

extension VirtioNetTests {
    // The run's link of a restored machine and its device, with the saved state in.
    func restored(on link: FakeLink) throws -> VirtioNet {
        device.quiesce()
        let saved = device.capture()
        device.resume()
        let sender = driver.interruptSender
        let restored = VirtioNet(
            memory: driver.memory, macAddress: try #require(Self.mac), link: link.link, linkDownTime: .seconds(1),
            interruptLine: sender.line, sendMessage: sender.message)
        try restored.restore(saved)
        driver.takeUp(restored)
        return restored
    }

    @Test func restoresReceiveBuffersAndBouncesTheLink() async throws {
        start(Self.netkvm, vectors: true)
        post(2, buffersOf: 1526)
        let generation = driver.common(0x15, width: 1)
        let next = FakeLink()
        let restored = try restored(on: next)
        defer { restored.stop() }
        restored.resume()
        #expect(driver.configuration(6, width: 2) == 0, "the link is down")
        #expect(driver.common(0x15, width: 1) == generation + 1)
        let arriving = TestFrames.udp(TestFrames.payload(21))
        next.arrive([arriving])
        let deadline = ContinuousClock.now + .seconds(5)
        while driver.usedIndex(on: 0) == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        // The frame went into a buffer the saved device held.
        #expect(received().map { Array($0[12...]) } == [arriving])
        #expect(driver.configuration(6, width: 2) == 1, "up again")
        #expect(driver.common(0x15, width: 1) == generation + 2)
    }

    @Test func transmitsAfterARestore() throws {
        start(Self.netkvm)
        let next = FakeLink()
        let restored = try restored(on: next)
        defer { restored.stop() }
        restored.resume()
        restored.drain()
        let frame = TestFrames.udp(TestFrames.payload(20))
        let before = network.frames.count
        driver.post(on: 1, readable: [driver.buffer(TestFrames.header()), driver.buffer(frame)])
        driver.notify(1)
        restored.drain()
        #expect(driver.used(on: 1).map(\.written) == [0])
        #expect(network.frames.count == before, "the saved run's link gets nothing")
        #expect(next.frames.isEmpty, "nothing goes while the link is down")
    }

    @Test func refusesAnotherMACAddress() throws {
        start(Self.netkvm)
        device.quiesce()
        let saved = device.capture()
        device.resume()
        let sender = driver.interruptSender
        let other = VirtioNet(
            memory: driver.memory, macAddress: try #require(MACAddress(bytes: [0x02, 0, 0, 0, 0, 0x99])),
            link: FakeLink().link, interruptLine: sender.line, sendMessage: sender.message)
        defer { other.stop() }
        #expect(throws: HypervisorError.self) { try other.restore(saved) }
    }

    // A driver that clears FEATURES_OK after DRIVER_OK and writes features without offloads keeps those it started
    // with, before and after FEATURES_OK holds again: its state restores. Offloads that are not the guest's do not.
    @Test func restoresOffloadsADriverKeptAfterRewritingItsFeatures() throws {
        func restores() throws -> VirtioNet.SavedState? {
            device.quiesce()
            defer { device.resume() }
            guard case .network(let saved) = device.capture() else { return nil }
            let restored = VirtioNet(
                memory: driver.memory, macAddress: try #require(Self.mac), link: FakeLink().link,
                interruptLine: { _ in }, sendMessage: { _, _ in })
            defer { restored.stop() }
            try restored.restore(.network(saved))
            #expect(restored.capture() == .network(saved))
            return saved
        }
        start(Self.netkvm)
        driver.setCommon(0x14, 7, width: 1)
        driver.setCommon(0x08, 0)
        driver.setCommon(0x0C, 0)
        driver.setCommon(0x08, 1)
        driver.setCommon(0x0C, 0)
        let cleared = try #require(try restores())
        #expect(cleared.guestOffloads == VirtioNet.guestOffloadFeatures && cleared.transport.negotiatedFeatures == 0)

        driver.setCommon(0x0C, 1)
        driver.setCommon(0x14, 15, width: 1)
        #expect(driver.common(0x14, width: 1) == 15, "FEATURES_OK again, on VERSION_1 alone")
        var again = try #require(try restores())
        #expect(again.guestOffloads == VirtioNet.guestOffloadFeatures)

        again.guestOffloads |= VirtioNet.Feature.checksum
        let other = VirtioNet(
            memory: driver.memory, macAddress: try #require(Self.mac), link: FakeLink().link,
            interruptLine: { _ in }, sendMessage: { _, _ in })
        defer { other.stop() }
        #expect(throws: HypervisorError.self) { try other.restore(.network(again)) }
    }

    @Test func takesNoFramesWhileQuiesced() throws {
        start(Self.netkvm)
        post(2, buffersOf: 1526)
        device.quiesce()
        receive([TestFrames.udp(TestFrames.payload(20))])
        #expect(driver.usedIndex(on: 0) == 0)
        device.resume()
        device.drain()
        #expect(received().count == 1)
    }
}

extension VirtioGPUTests {
    @Test func restoresResourcesScanoutAndPreferredSize() throws {
        start()
        makeScanout()
        memory.write(Data([255, 0, 0, 0, 0, 255, 0, 0, 0, 0, 255, 0, 255, 255, 255, 0]), at: Self.framebuffer)
        #expect(type(of: send(Self.header(0x0105) + Self.words(0, 0, 4, 2, 0, 0, 1, 0))) == 0x1100)
        #expect(type(of: send(Self.header(0x0104) + Self.words(0, 0, 4, 2, 1, 0))) == 0x1100)
        _ = gpu.setPreferredSize(width: 2560, height: 1600)
        gpu.quiesce()
        let saved = gpu.capture()
        gpu.resume()
        let restored = VirtioGPU(
            memory: memory, width: 1920, height: 1200, interruptLine: { _ in }, sendMessage: { _, _ in })
        try restored.restore(saved)
        restored.resume()
        #expect(restored.size?.width == 4 && restored.size?.height == 2)
        #expect(restored.isDrawn)
        let image = try #require(restored.image())
        #expect(Self.pixels(of: image).prefix(8) == [0, 0, 255, 255, 0, 255, 0, 255])
        #expect(restored.capture() == saved, "the saved size and events, not the new machine's")
    }

    @Test func refusesResourcesOverTheLimit() throws {
        start()
        makeScanout()
        guard case .gpu(var saved) = gpu.capture() else {
            Issue.record("not the GPU's state")
            return
        }
        let large = VirtioGPU.SavedResource(
            id: 7, format: 2, width: 8192, height: 8192, pixels: Data(count: 8192 * 8192 * 4), backing: nil)
        saved.resources.append(large)
        let restored = VirtioGPU(
            memory: memory, width: 1920, height: 1200, interruptLine: { _ in }, sendMessage: { _, _ in })
        #expect(throws: HypervisorError.self) { try restored.restore(.gpu(saved)) }
        saved.resources.removeLast()
        saved.resources[0].backing = [VirtioGPU.SavedBacking(address: Self.base + (1 << 20), length: 32)]
        #expect(throws: HypervisorError.self, "backing outside memory") { try restored.restore(.gpu(saved)) }
    }
}

extension VirtioFileSystemTests {
    @Test func carriesTheServersSession() throws {
        let driver = VirtioDriver()
        let server = FakeServer()
        let device = VirtioFileSystem(
            memory: driver.memory, server: server.server, interruptLine: driver.interruptSender.line,
            sendMessage: driver.interruptSender.message)
        driver.attach(device)
        driver.start(features: VirtioPCIFunction.version1, queueSizes: VirtioFileSystem.queueSizes)
        device.quiesce()
        let saved = try device.capture()
        device.resume()
        let restored = VirtioFileSystem(
            memory: driver.memory, server: server.server, interruptLine: { _ in }, sendMessage: { _, _ in })
        try restored.restore(saved)
        #expect(server.state.withLock { $0.restoredSessions } == [Data("session".utf8)])
        device.stop()
        restored.stop()
    }
}

extension XHCITests {
    // A controller of a new machine over the same memory: a reset gives the one the test has, then the saved state.
    func restoreTheController() throws {
        controller.quiesce()
        let saved = try controller.capture()
        controller.reset()
        try controller.restore(saved)
    }

    @Test(.timeLimit(.minutes(1))) func resumesAnInterruptTransferFromItsSavedState() async throws {
        let slot = try configuredHID(port: 1, armed: false)
        queueReportTD(into: Self.buffer + 0x100)
        ringReports(slot)
        #expect(nextEvent() == nil)
        try restoreTheController()
        controller.resume()
        input.keyboard.send(USBInput.keyboardReport(modifiers: 0, keys: [0x04]))
        #expect(tookAReport())
        #expect(memory.read(Self.buffer + 0x100, count: 8) == USBInput.keyboardReport(modifiers: 0, keys: [0x04]))
    }

    // FX-35: a report that waited in the keyboard at the save reaches the guest at resume, with no other key, from a
    // controller and devices of a new machine.
    @Test(.timeLimit(.minutes(1))) func servesAReportThatWaitedAtTheSave() throws {
        let slot = try configuredHID(port: 1, armed: false)
        queueReportTD(into: Self.buffer + 0x100)
        ringReports(slot)
        #expect(nextEvent() == nil)
        controller.quiesce()
        let report = USBInput.keyboardReport(modifiers: 0, keys: [0x06])
        input.keyboard.send(report)
        let saved = try controller.capture()
        let (clock, checks) = (clock, checks)
        let newInput = USBInput()
        let restored = XHCIController(
            memory: memory,
            devices: [
                newInput.keyboard, newInput.tablet, loopback, nil, nil, nil, nil, nil, isochronous, newInput.mouse,
            ],
            interruptLine: { _ in },
            sendMessage: { _, _ in }, guestClock: { clock.now.withLock { $0 } },
            after: { delay, work in checks.waiting.withLock { $0.append((delay, work)) } })
        try restored.restore(saved)
        restored.resume()
        #expect(tookAReport())
        #expect(memory.read(Self.buffer + 0x100, count: 8) == report)
    }

    // A keyboard the guest had suspended at the save says so in the new machine, and wakes its port for a key, which
    // the guest takes once it resumes the port and rings the stopped endpoint.
    @Test(.timeLimit(.minutes(1))) func wakesAPortSuspendedAtTheSave() throws {
        let slot = try configuredHID(port: 1, armed: true)
        queueReportTD(into: Self.buffer + 0x100)
        ringReports(slot)
        #expect(stopEndpoint(slot: slot, 3, suspend: true).map { $0.status >> 24 } == [26, 1])
        link(port: 1, 3)
        controller.quiesce()
        let saved = try controller.capture()
        let (clock, checks, notices) = (clock, checks, notices)
        notices.lines.withLock { $0 = [] }
        let newInput = USBInput()
        let restored = XHCIController(
            memory: memory,
            devices: [
                newInput.keyboard, newInput.tablet, loopback, nil, nil, nil, nil, nil, isochronous, newInput.mouse,
            ],
            interruptLine: { _ in },
            sendMessage: { _, _ in }, guestClock: { clock.now.withLock { $0 } },
            after: { delay, work in checks.waiting.withLock { $0.append((delay, work)) } },
            notice: { line in notices.lines.withLock { $0.append(line) } })
        try restored.restore(saved)
        restored.resume()
        #expect(nextEvent() == nil)

        let report = USBInput.keyboardReport(modifiers: 0, keys: [0x04])
        newInput.keyboard.send(report)
        #expect(checks.delays == [XHCIController.wakeDelay])
        advance(XHCIController.wakeDelay)
        checks.fire()
        #expect(nextEvent()?.kind == .portStatusChange)
        #expect(restored.readBAR(0, at: portRegister(1), width: 4) >> 5 & 0xF == 15, "Resume")
        restored.writeBAR(0, 1 << 22 | 1 << 9, at: portRegister(1), width: 4)
        restored.writeBAR(0, 1 << 16 | 1 << 9, at: portRegister(1), width: 4)
        #expect(nextEvent()?.kind == .portStatusChange)
        restored.writeBAR(0, 3, at: 0x2000 + UInt64(slot) * 4, width: 4)
        #expect(tookAReport())
        #expect(memory.read(Self.buffer + 0x100, count: 8) == report)
        #expect(
            notices.lines.withLock { $0 } == [
                "xHCI port 1 restored in U3, remote wakeup on",
                "xHCI port 1 resumed by its device after 5 ms in U3",
                "xHCI port 1 back in U0 after 5 ms in U3",
            ])
        restored.stop()
    }

    @Test(.timeLimit(.minutes(1))) func holdsWakesWhileQuiescedAndReplaysThem() throws {
        let slot = try configuredHID(port: 1, armed: false)
        queueReportTD(into: Self.buffer + 0x100)
        ringReports(slot)
        controller.quiesce()
        input.keyboard.send(USBInput.keyboardReport(modifiers: 0, keys: [0x05]))
        #expect(nextEvent() == nil, "the wake waits")
        controller.resume()
        #expect(tookAReport())
    }

    @Test func keepsTheEventRingBacklog() throws {
        start()
        // 20 completions without the driver reading any: the ring holds 15, the controller keeps the rest.
        for count in [12, 8] {
            for _ in 0..<count {
                enqueue(commandRing, 0, control: 23 << 10)
            }
            set(0x2000, 0)
        }
        try restoreTheController()
        controller.resume()
        var seen = 0
        while nextEvent() != nil {
            seen += 1
        }
        #expect(seen == 20)
    }

    // MFINDEX counts the guest's counter, which a restore continues from the saved one (ADR-0099).
    @Test func continuesTheMicroframeIndex() throws {
        start()
        advance(.milliseconds(20))
        #expect(register(0x1000) == 160)
        try restoreTheController()
        #expect(register(0x1000) == 160)
        advance(.milliseconds(1))
        #expect(register(0x1000) == 168)
    }

    @Test func keepsAtMostTheBacklogItRestores() throws {
        start()
        for _ in 0..<300 {
            for _ in 0..<14 {
                enqueue(commandRing, 0, control: 23 << 10)
            }
            set(0x2000, 0)
        }
        try restoreTheController()
        controller.resume()
        var seen = 0
        while nextEvent() != nil {
            seen += 1
        }
        #expect(seen == 15 + 4096, "the ring's 15 and the backlog's limit")
    }

    @Test func refusesEndpointsOfASlotWithoutAPort() throws {
        let slot = try configuredHID(port: 1, armed: false)
        controller.quiesce()
        guard case .xhci(var saved) = try controller.capture() else {
            Issue.record("not the controller's state")
            return
        }
        let index = try #require(saved.slots.firstIndex { $0.id == Int(slot) })
        saved.slots[index].port = 0
        saved.slots[index].context = 0
        #expect(throws: HypervisorError.self) { try controller.restore(.xhci(saved)) }
    }

    // As when software rewrites a TD shorter while its device is part way through it.
    @Test(.timeLimit(.minutes(1))) func endsATDShorterThanWhatMoved() throws {
        let slot = try configuredHID(port: 1, armed: false)
        queueReportTD(into: Self.buffer + 0x100)
        ringReports(slot)
        controller.quiesce()
        guard case .xhci(var saved) = try controller.capture() else {
            Issue.record("not the controller's state")
            return
        }
        let index = try #require(saved.slots.firstIndex { $0.id == Int(slot) })
        let endpoint = try #require(saved.slots[index].endpoints.firstIndex { $0.number == 3 })
        saved.slots[index].endpoints[endpoint].progress = 100
        controller.reset()
        try controller.restore(.xhci(saved))
        controller.resume()
        let event = try #require(nextEvent())
        #expect(event.kind == .transferEvent && event.status >> 24 == 5, "TRB Error")
    }

    @Test func refusesAnEventRingOutsideMemory() throws {
        start()
        controller.quiesce()
        guard case .xhci(var saved) = try controller.capture() else {
            Issue.record("not the controller's state")
            return
        }
        saved.interrupter.segments[0].base = Self.base + (1 << 20)
        #expect(throws: HypervisorError.self) { try controller.restore(.xhci(saved)) }
    }
}

extension USBInputTests {
    @Test func restoresQueuedReports() throws {
        let reports = [USBInput.keyboardReport(modifiers: 2, keys: [0x04]), USBInput.keyboardReport(modifiers: 0)]
        for report in reports {
            input.keyboard.send(report)
        }
        let saved = input.keyboard.capture()
        let restored = USBInput()
        try restored.keyboard.restore(saved)
        for report in reports {
            #expect(restored.keyboard.transferIn(endpoint: 1, length: 8) == .completed(report))
        }
        #expect(restored.keyboard.transferIn(endpoint: 1, length: 8) == .pending)
    }

    @Test func releasesHeldKeysAfterARestore() throws {
        input.keyboard.send(USBInput.keyboardReport(modifiers: 2, keys: [0x04]))
        _ = input.keyboard.transferIn(endpoint: 1, length: 8)
        input.tablet.send(USBInput.tabletReport(DisplayPoint(x: 5, y: 5), width: 10, height: 10, buttons: 1))
        _ = input.tablet.transferIn(endpoint: 1, length: 8)
        let restored = USBInput()
        try restored.keyboard.restore(input.keyboard.capture())
        try restored.tablet.restore(input.tablet.capture())
        restored.releaseAfterRestore()
        #expect(
            restored.keyboard.transferIn(endpoint: 1, length: 8) == .completed(USBInput.keyboardReport(modifiers: 0)))
        let released = USBInput.tabletReport(DisplayPoint(x: 5, y: 5), width: 10, height: 10, buttons: 0)
        #expect(restored.tablet.transferIn(endpoint: 1, length: 8) == .completed(released))
    }

    @Test func refusesReportsOfAnotherLength() throws {
        guard case .hid(var saved) = input.keyboard.capture() else {
            Issue.record("not a HID device's state")
            return
        }
        saved.reports = [Data(count: 9)]
        #expect(throws: HypervisorError.self) { try USBInput().keyboard.restore(.hid(saved)) }
    }

    // SET_REPORT takes the output report, the keyboard's LEDs, and no more, which a restore then takes too.
    @Test func stallsAnOutputReportLongerThanTheLEDs() throws {
        let setReport = USBSetup(requestType: 0x21, request: 0x09, value: 0x0200, length: 2)
        #expect(input.keyboard.control(setReport, data: Data([0b10, 0])) == nil)
        #expect(input.keyboard.control(setReport, data: Data([0b10])) != nil)
        #expect(input.tablet.control(setReport, data: Data([1])) == nil, "the tablet has no output report")
        let restored = USBInput()
        try restored.keyboard.restore(input.keyboard.capture())
        #expect(restored.keyboard.output == Data([0b10]))
    }
}

extension USBSerialPortTests {
    // A program the saved port served sees DCD and DSR drop, and gets the next connection once it lowers DTR and
    // raises it again (ADR-0028).
    @Test func dropsCarrierAfterARestore() throws {
        programWaits()
        let host = try port.open()
        defer { try? host.close() }
        #expect(notification() == Self.connected)
        let restored = USBSerialPort(serial: "0123456789AB")
        try restored.restore(port.capture())
        guard case .completed(let dropped) = restored.transferIn(endpoint: 3, length: 16) else {
            Issue.record("no notification")
            return
        }
        #expect([UInt8](dropped) == Self.disconnected)
        #expect(throws: HypervisorError.self, "no program waits yet") { try restored.open() }
        let lower = USBSetup(requestType: 0x21, request: 0x22, value: 0)
        let raise = USBSetup(requestType: 0x21, request: 0x22, value: 0b11)
        #expect(restored.control(lower, data: Data()) != nil && restored.control(raise, data: Data()) != nil)
        let next = try restored.open()
        try? next.close()
    }

    @Test func keepsTheLineCodingThroughARestore() throws {
        #expect(request(0x00, 0x09, value: 1) != nil)
        let coding: [UInt8] = [0x80, 0x25, 0, 0, 0, 0, 8]
        #expect(request(0x21, 0x20, length: 7, data: coding) != nil)
        let restored = USBSerialPort(serial: "0123456789AB")
        try restored.restore(port.capture())
        let read = restored.control(USBSetup(requestType: 0xA1, request: 0x21, length: 7), data: Data())
        #expect(read.map { [UInt8]($0) } == coding)
    }

    // Each notification says the whole state, so the oldest go past the limit, and a restore never adds one more
    // than the next restore takes.
    @Test func keepsTheLatestNotificationsPastTheLimit() throws {
        programWaits()
        let host = try port.open()
        defer { try? host.close() }
        guard case .serialPort(var saved) = port.capture() else {
            Issue.record("not the serial port's state")
            return
        }
        saved.notifications = Array(repeating: Data(Self.connected), count: 64)
        let restored = USBSerialPort(serial: "0123456789AB")
        try restored.restore(.serialPort(saved))
        guard case .serialPort(let again) = restored.capture() else {
            Issue.record("not the serial port's state")
            return
        }
        #expect(again.notifications.count == 64)
        #expect(again.notifications.last.map { [UInt8]($0) } == Self.disconnected)
        try USBSerialPort(serial: "0123456789AB").restore(.serialPort(again))
    }
}

extension USBMassStorageTests {
    // A READ (10) of two blocks, the first sent before the save and the second after it.
    @Test func continuesADataPhaseAfterARestore() throws {
        ready()
        let read: [UInt8] = [0x28, 0, 0, 0, 0, 2, 0, 0, 2, 0]
        #expect(command(read, expecting: 4096) == .completed(Data()))
        #expect(dataIn(2048)?.first == 2)
        let restored = USBMassStorage(
            drive: try OpticalDrive(image: image, serial: "0123456789AB"), serial: "0123456789AB")
        try restored.restore(device.capture())
        guard case .completed(let second) = restored.transferInWhenReady(endpoint: 1, length: 2048) else {
            Issue.record("no data")
            return
        }
        #expect(second.first == 3)
        guard case .completed(let wrapper) = restored.transferIn(endpoint: 1, length: 13) else {
            Issue.record("no status")
            return
        }
        #expect(wrapper.last == 0, "passed")
    }

    @Test func refusesADataPhaseOutsideTheDisc() throws {
        ready()
        guard case .massStorage(var saved) = device.capture() else {
            Issue.record("not a drive's state")
            return
        }
        saved.phase = .dataIn(USBMassStorage.DataIn(source: .medium(offset: 7 * 2048, count: 4096), left: 4096))
        let restored = USBMassStorage(
            drive: try OpticalDrive(image: image, serial: "0123456789AB"), serial: "0123456789AB")
        #expect(throws: HypervisorError.self) { try restored.restore(.massStorage(saved)) }
        saved.phase = .dataIn(USBMassStorage.DataIn(source: .good, sent: Int(UInt32.max), left: 1))
        #expect(throws: HypervisorError.self, "past a CBW's length") { try restored.restore(.massStorage(saved)) }
        saved.phase = .dataOut(USBMassStorage.DataOut(wanted: 0, left: Int(UInt32.max) + 1))
        #expect(throws: HypervisorError.self, "past a CBW's length") { try restored.restore(.massStorage(saved)) }
    }
}

extension OpticalDriveTests {
    @Test func keepsAttentionsPowerAndTimers() throws {
        #expect(sense() == [6, 0x29, 0], "one of the reset's attentions taken")
        #expect(drive.execute([0x00, 0, 0, 0, 0, 0]) == .checkCondition, "the other waits")
        _ = sense()
        #expect(drive.execute([0x00, 0, 0, 0, 0, 0]) == .good)
        #expect(drive.power == .active)
        // Idle after 1 s without a command that reads the disc; half of it went before the save.
        #expect(modeSelect([0x1A, 0x0A, 0, 0b10, 0, 0, 0, 10, 0, 0, 0, 0]))
        clock.time.withLock { $0 += .milliseconds(500) }
        let saved = drive.saved
        let later = Clock()
        later.time.withLock { $0 += .seconds(3600) }
        let restored = try OpticalDrive(image: image, serial: Self.serial, now: { later.time.withLock { $0 } })
        try restored.restore(saved)
        #expect(restored.power == .active, "the hour between the save and the restore does not count")
        later.time.withLock { $0 += .milliseconds(600) }
        #expect(restored.power == .idle)
    }

    @Test func refusesAModePageChangedWhereItCannotBe() throws {
        var saved = drive.saved
        saved.pages[2][5] = 99
        #expect(throws: HypervisorError.self) { try drive.restore(saved) }
        saved = drive.saved
        saved.blocks += 1
        #expect(throws: HypervisorError.self) { try drive.restore(saved) }
    }
}

extension TPMInterfaceTests {
    // TPM2_Startup in locality 0, as a driver sends it.
    func sendCommand(_ command: Data) {
        interface.write(1 << 1, at: 0x00, width: 1)
        interface.write(1 << 6, at: 0x18, width: 1)
        for byte in command {
            interface.write(UInt64(byte), at: 0x24, width: 1)
        }
        interface.write(1 << 5, at: 0x18, width: 1)
    }

    func readResponse(from interface: TPMInterface) -> Data {
        var response = Data()
        while interface.read(at: 0x18, width: 4) & 1 << 4 != 0 {
            response.append(UInt8(interface.read(at: 0x24, width: 1)))
        }
        return response
    }

    @Test(.timeLimit(.minutes(1))) func waitsForARunningCommandBeforeSaving() throws {
        tpm.delay.withLock { $0 = .milliseconds(300) }
        sendCommand(Self.startup)
        #expect(interface.isExecuting)
        #expect(throws: HypervisorError.self) { try interface.capture() }
        interface.drain()
        #expect(!interface.isExecuting)
        guard case .tpm(let saved) = try interface.capture() else {
            Issue.record("not the TPM's state")
            return
        }
        #expect(saved.volatileState == Data([0x76, 0x6F, 0x6C]))
    }

    @Test(.timeLimit(.minutes(1))) func restoresACompletedResponse() throws {
        sendCommand(Self.startup)
        interface.drain()
        let restored = TPMInterface(tpm: EchoTPM())
        try restored.restore(interface.capture())
        #expect(readResponse(from: restored) == Self.startup)
    }

    // Windows reads a response and readies the TPM for the next command, which leaves the offset past the empty buffer.
    @Test(.timeLimit(.minutes(1))) func restoresAReadyTPMAfterAResponse() throws {
        sendCommand(Self.startup)
        interface.drain()
        _ = readResponse(from: interface)
        interface.write(1 << 6, at: 0x18, width: 1)
        let restored = TPMInterface(tpm: EchoTPM())
        try restored.restore(interface.capture())
        #expect(restored.read(at: 0x18, width: 4) & 1 << 6 != 0, "ready")
    }

    // A response's reads never pass its end, which the burst count in TPM_STS counts down to.
    @Test(.timeLimit(.minutes(1))) func refusesAResponseReadPastItsEnd() throws {
        sendCommand(Self.startup)
        interface.drain()
        guard case .tpm(var saved) = try interface.capture() else {
            Issue.record("not the TPM's state")
            return
        }
        saved.offset = saved.buffer.count + 1
        #expect(throws: HypervisorError.self) { try TPMInterface(tpm: EchoTPM()).restore(.tpm(saved)) }
    }
}

extension TPMCommandResponseBufferTests {
    func page(of crb: TPMCommandResponseBuffer) -> [UInt64] {
        stride(from: 0, to: 0x1000, by: 8).map { crb.read(at: UInt64($0), width: 8) }
    }

    func savedState() throws -> TPMCommandResponseBuffer.SavedState {
        guard case .tpmCRB(let saved) = try crb.capture() else { throw HypervisorError.snapshotFailed("not a CRB's") }
        return saved
    }

    // TPM2_Startup as Linux sends it, saved with its response in the buffer while the locality is granted.
    @Test func restoresTheCRBWithItsResponse() throws {
        ready()
        writeAsLinux(Self.startup)
        start()
        crb.drain()
        set(0x48, 1)
        let saved = try savedState()
        #expect(saved.volatileState == Data([0x76, 0x6F, 0x6C]))
        let restored = TPMCommandResponseBuffer(tpm: EchoTPM())
        try restored.restore(.tpmCRB(saved))
        #expect(page(of: restored) == page(of: crb))
        #expect(restored.read(at: 0x0C, width: 4) == 1 && restored.read(at: 0x48, width: 4) == 1)
    }

    @Test func refusesACRBCaptureWhileACommandRuns() throws {
        tpm.delay.withLock { $0 = .milliseconds(300) }
        ready()
        writeAsLinux(Self.startup)
        start()
        #expect(throws: HypervisorError.self) { try crb.capture() }
        crb.drain()
        #expect(throws: Never.self) { try crb.capture() }
    }

    @Test func refusesACRBStateItCannotHave() throws {
        let saved = try savedState()
        for change in [{ $0.buffer.removeLast() }, { $0.buffer.append(0) }, { $0.cancel = 2 }]
            as [(inout TPMCommandResponseBuffer.SavedState) -> Void]
        {
            var state = saved
            change(&state)
            #expect(throws: HypervisorError.self) {
                try TPMCommandResponseBuffer(tpm: EchoTPM()).restore(.tpmCRB(state))
            }
        }
    }

    @Test func refusesAnotherInterfacesState() throws {
        let fifo = TPMInterface(tpm: EchoTPM())
        #expect(throws: HypervisorError.self) { try crb.restore(fifo.capture()) }
        #expect(throws: HypervisorError.self) { try fifo.restore(crb.capture()) }
    }
}

@Suite struct SavedDevicesTests {
    let pointer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 4096)
    let memory: GuestMemory

    init() {
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: 1 << 20)
        memory = GuestMemory(base: 0x4000_0000, size: 1 << 20, pointer: pointer)
    }

    // The ramfb's 28 bytes, written through fw_cfg's DMA as EDK2 writes them.
    func configureRamfb(_ device: FirmwareConfiguration, mode: [UInt32]) {
        var configuration = Data()
        for field in mode {
            configuration.append(contentsOf: field.bigEndianBytes)
        }
        memory.write(configuration, at: 0x4000_0100)
        var request = Data()
        for field: UInt32 in [0x0020_0000 | 0x08 | 0x10, 28, 0, 0x4000_0100] {
            request.append(contentsOf: field.bigEndianBytes)
        }
        memory.write(request, at: 0x4000_0000)
        device.write(UInt64(0x4000_0000).byteSwapped, at: 0x10, width: 8)
    }

    @Test func restoresWrittenFirmwareConfigurationFilesWithoutCallbacks() throws {
        let ramfb = Ramfb(memory: memory)
        let device = FirmwareConfiguration(base: 0x0902_0000, memory: memory, files: [ramfb.file])
        configureRamfb(device, mode: [0, 0x4000_1000, 0x3432_5258, 0, 64, 32, 256])
        let saved = device.capture()
        let otherRamfb = Ramfb(memory: memory)
        let restored = FirmwareConfiguration(base: 0x0902_0000, memory: memory, files: [otherRamfb.file])
        try restored.restore(saved)
        #expect(otherRamfb.mode == nil, "the file's callback did not run")
        #expect(restored.capture() == saved)
        guard case .firmwareConfiguration(var edited) = saved else { return }
        edited.written["etc/table-loader"] = Data(count: 4)
        #expect(throws: HypervisorError.self, "a file the guest cannot write") {
            try restored.restore(.firmwareConfiguration(edited))
        }
    }

    @Test func restoresTheRamfbMode() throws {
        let ramfb = Ramfb(memory: memory)
        let display = MachineDisplay(ramfb: ramfb, scale: 2)
        let device = FirmwareConfiguration(base: 0x0902_0000, memory: memory, files: [ramfb.file])
        configureRamfb(device, mode: [0, 0x4000_1000, 0x3432_5258, 0, 64, 32, 256])
        let restoredRamfb = Ramfb(memory: memory)
        let restored = MachineDisplay(ramfb: restoredRamfb, scale: 1)
        try restored.restore(display.saved)
        #expect(restoredRamfb.mode == ramfb.mode)
        #expect(restored.scale == 2, "the saved scale wins over the machine's")
        var outside = display.saved
        outside.ramfb?.address = 0x4010_0000
        #expect(throws: HypervisorError.self) { try restored.restore(outside) }
        var wide = display.saved
        wide.ramfb?.width = Int.max / 2
        #expect(throws: HypervisorError.self, "refused, not overflowed") { try restored.restore(wide) }
    }

    // Each size is checked before the framebuffer's, so that their product never overflows.
    @Test func ignoresARamfbModeTooLargeToHold() throws {
        let ramfb = Ramfb(memory: memory)
        let device = FirmwareConfiguration(base: 0x0902_0000, memory: memory, files: [ramfb.file])
        configureRamfb(device, mode: [0, 0x4000_1000, 0x3432_5258, 0, 64, 0xFFFF_FFFF, 0xFFFF_FFFF])
        #expect(ramfb.mode == nil)
    }

    @Test func restoresFlashCommandState() throws {
        let bank = UnsafeMutableRawPointer.allocate(byteCount: 0x40000, alignment: 4096)
        defer { bank.deallocate() }
        let flash = Flash(base: 0x0400_0000, memory: bank, size: 0x40000, writable: true)
        flash.write(0x90, at: 0, width: 4)
        let restored = Flash(base: 0x0400_0000, memory: bank, size: 0x40000, writable: true)
        try restored.restore(flash.capture())
        #expect(restored.read(at: 0, width: 4) == 0, "in the identifier mode")
        let firmware = Flash(base: 0, memory: bank, size: 0x40000, writable: false)
        #expect(throws: HypervisorError.self, "read-only flash takes no commands") {
            try firmware.restore(flash.capture())
        }
    }

    @Test func restoresTheUART() throws {
        let uart = PL011(base: MemoryMap.uart) { _ in }
        uart.write(0x10, at: 0x038, width: 4)
        uart.receive([0x41, 0x42])
        let restored = PL011(base: MemoryMap.uart) { _ in }
        try restored.restore(uart.capture())
        #expect(restored.read(at: 0x038, width: 4) == 0x10)
        #expect(restored.read(at: 0, width: 4) == 0x41)
        #expect(restored.read(at: 0, width: 4) == 0x42)
    }

    @Test func restoresTheClockOffset() throws {
        let clock = PL031(base: MemoryMap.rtc, file: nil)
        clock.load(25_200)
        let restored = PL031(base: MemoryMap.rtc, file: nil)
        try restored.restore(clock.capture())
        let difference =
            Int64(restored.read(at: 0, width: 4))
            - Int64(UInt32(truncatingIfNeeded: Int64(Date.now.timeIntervalSince1970)))
        #expect((25_199...25_201).contains(difference))
    }

    @Test func owesTheEdgeOfAnEventRaisedWhileSaved() throws {
        let edges = Mutex(0)
        let events = GenericEventDevice(line: { if $0 { edges.withLock { $0 += 1 } } }, isLineEnabled: { true })
        events.quiesce()
        events.raise(.batteryStatus)
        #expect(edges.withLock { $0 } == 0)
        let saved = events.capture()
        events.resume()
        #expect(edges.withLock { $0 } == 1)
        let restored = GenericEventDevice(line: { if $0 { edges.withLock { $0 += 1 } } }, isLineEnabled: { true })
        try restored.restore(saved)
        restored.resume()
        #expect(edges.withLock { $0 } == 2)
        #expect(restored.read(at: 0, width: 4) == UInt64(GenericEventDevice.Events.batteryStatus.rawValue))
    }

    @Test func keepsWhatTheGuestSawOfTheBattery() throws {
        let battery = HostBattery(isPresent: true, isOnExternalPower: false, isCharging: false, charge: 80)
        let supply = PowerSupply(battery: battery) { _ in }
        let restored = PowerSupply(battery: nil) { _ in }
        try restored.restore(supply.capture())
        #expect(restored.devices == 0x0F)
        #expect(restored.read(at: 0x08, width: 4) == 8000)
    }

    @Test func refusesAFunctionOfAnotherKind() throws {
        let function = HostBridge()
        let saved = function.capture()
        guard case .hostBridge(var edited) = saved else { return }
        edited.configuration[0] = 0x34
        #expect(throws: HypervisorError.self, "another vendor") { try HostBridge().restore(.hostBridge(edited)) }
        try HostBridge().restore(saved)
        #expect(throws: HypervisorError.self) { try HostBridge().restore(.stateless) }
    }
}
