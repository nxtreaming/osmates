import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesHypervisor

// The test plays Linux's virtio_console on port 0, without features (VIRTIO 1.3, 5.3, ADR-0223).
@Suite(.timeLimit(.minutes(1))) final class VirtioConsoleTests {
    let driver = VirtioDriver()
    let transmitted = Locked<[UInt8]>([])
    var device: VirtioConsole!

    init() {
        device = makeDevice()
        driver.attach(device)
    }

    deinit {
        device.stop()
    }

    func makeDevice() -> VirtioConsole {
        let sender = driver.interruptSender
        return VirtioConsole(
            memory: driver.memory, output: { [transmitted] bytes in transmitted.withLock { $0 += bytes } },
            interruptLine: sender.line, sendMessage: sender.message)
    }

    // In the device's place, as the machine's own does.
    func makeDevice(output: @escaping @Sendable (UnsafeRawBufferPointer) -> Void) -> VirtioConsole {
        let sender = driver.interruptSender
        let console = VirtioConsole(
            memory: driver.memory, output: output, interruptLine: sender.line, sendMessage: sender.message)
        device.stop()
        device = console
        return console
    }

    func start() {
        driver.start(features: VirtioPCIFunction.version1, queueSizes: [16, 16])
    }

    func give(receiveBuffers count: Int, of room: Int = 4096) {
        for _ in 0..<count {
            driver.post(on: VirtioConsole.Queue.receive, writable: [driver.room(room)])
        }
        driver.notify(VirtioConsole.Queue.receive)
    }

    func send(_ text: String) {
        driver.post(on: VirtioConsole.Queue.transmit, readable: [driver.buffer(Array(text.utf8))])
        driver.notify(VirtioConsole.Queue.transmit)
    }

    // What the device wrote into receive buffers since the last call.
    func received() -> String {
        let bytes = driver.used(on: VirtioConsole.Queue.receive).flatMap { head, written in
            driver.read(driver.buffers(ofChain: head, on: VirtioConsole.Queue.receive)[0], count: written)
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    @Test func describesItself() {
        #expect(device.readConfiguration(at: 0, width: 4) == 0x1043_1AF4, "virtio-console, non-transitional")
        #expect(device.readConfiguration(at: 0x08, width: 4) >> 8 == 0x07_8000, "other communications device")
        #expect(driver.offeredFeatures & 0b111 == 0, "no size, ports or emergency write")
    }

    // Linux's hvc console spins until each write comes back, so it comes back on the notifying thread.
    @Test func passesOnWhatTheGuestWritesAtOnce() {
        start()
        send("OSMATES_PROGRESS 10\r\n")
        #expect(String(decoding: transmitted.value, as: UTF8.self) == "OSMATES_PROGRESS 10\r\n")
        #expect(driver.used(on: VirtioConsole.Queue.transmit).map(\.written) == [0])
    }

    @Test func inputWaitsForReceiveBuffers() {
        start()
        device.receive(Data("root\n".utf8))
        device.receive(Data("pw\n".utf8))
        #expect(received() == "")
        give(receiveBuffers: 1)
        #expect(received() == "root\npw\n")
        device.receive(Data("x".utf8))
        give(receiveBuffers: 1)
        #expect(received() == "x")
    }

    @Test func spreadsInputOverSmallBuffers() {
        start()
        give(receiveBuffers: 3, of: 2)
        device.receive(Data("hello".utf8))
        #expect(received() == "hello")
    }

    @Test func aResetDropsBuffersAndInput() {
        start()
        device.receive(Data("lost".utf8))
        driver.setCommon(0x14, 0, width: 1)
        start()
        give(receiveBuffers: 1)
        #expect(received() == "")
    }

    @Test func aRestoreKeepsBuffersAndInput() throws {
        start()
        give(receiveBuffers: 2)
        device.quiesce()
        device.receive(Data("typed".utf8))
        let saved = device.capture()
        let restored = makeDevice()
        defer { restored.stop() }
        try restored.restore(saved)
        #expect(restored.capture() == saved)
        driver.takeUp(restored)
        restored.resume()
        #expect(received() == "typed")
    }

    @Test func refusesAnotherDevicesState() {
        let other = makeDevice()
        defer { other.stop() }
        #expect(throws: HypervisorError.self) { try other.restore(.stateless) }
    }

    // A Linux guest has its socket device and its console; the console takes a disk's slot.
    @Test func takesTheSlotAfterTheSocket() throws {
        let slots = try #require(PCISlots(diskCount: 2, socket: true, console: true))
        #expect(slots.socket == 7 && slots.console == 8)
        #expect(PCISlots(diskCount: 2, socket: true)?.console == nil)
        #expect(PCISlots(diskCount: 25, socket: true, console: true)?.console == 31)
        #expect(PCISlots(diskCount: 26, socket: true, console: true) == nil)
    }

    // The engine hands the prompts the console's own output, and their replies reach the guest's receive buffers.
    @Test func typesAConsoleSignIn() async throws {
        let signIn = ConsoleSignIn(prompt: "archlinux login:", user: "root", password: "pw", command: "sh /run/setup")
        let typedInto = Locked<VirtioConsole?>(nil)
        let prompts = ConsolePrompts(.signIn(signIn), type: { reply in typedInto.value?.receive(reply) })
        let watched = makeDevice(output: { prompts.read($0) })
        typedInto.withLock { $0 = watched }
        driver.takeUp(watched)
        start()
        give(receiveBuffers: 4)
        let exchange = [
            ("\r\narchlinux login: ", "root\n"), ("Password: ", "pw\n"), ("\r\n[root@archiso ~]# ", "sh /run/setup\n"),
        ]
        for (shown, reply) in exchange {
            send(shown)
            let deadline = ContinuousClock.now + .seconds(10)
            var seen = ""
            while seen != reply, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
                seen += received()
            }
            #expect(seen == reply)
        }
        #expect(prompts.isDone)
    }
}

// The PL011's and hvc0's lines in one log (ADR-0223).
@Suite(.timeLimit(.minutes(1))) struct ConsoleMergeTests {
    let url = URL(filePath: "/machines/dev/serial.log")

    func merged() throws -> (ConsoleMerge, FakeConsoleLog, Locked<[String]>) {
        let logs = FakeConsoleLogs()
        let lines = Locked<[String]>([])
        let merge = ConsoleMerge(log: try logs.open(url) { line in lines.withLock { $0.append(line) } })
        return (merge, try #require(logs.log(at: url)), lines)
    }

    func append(_ text: String, to merge: ConsoleMerge, from source: ConsoleMerge.Source) {
        Array(text.utf8).withUnsafeBytes { merge.append($0, from: source) }
    }

    func text(_ log: FakeConsoleLog) -> String {
        String(decoding: log.bytes, as: UTF8.self)
    }

    // The PL011 writes a byte at a time; hvc0's line never lands inside it.
    @Test func keepsEachSourcesLinesWhole() throws {
        let (merge, log, lines) = try merged()
        for character in "[    1.0] Linux" {
            append(String(character), to: merge, from: .uart)
        }
        append("Installing the desktop, 40%\r\n", to: merge, from: .virtio)
        append("\n", to: merge, from: .uart)
        #expect(text(log) == "Installing the desktop, 40%\r\n[    1.0] Linux\n")
        #expect(lines.value == ["Installing the desktop, 40%", "[    1.0] Linux"])
        merge.close()
    }

    @Test func writesAPromptAfterQuiet() async throws {
        let (merge, log, _) = try merged()
        append("archlinux login: ", to: merge, from: .virtio)
        #expect(text(log) == "")
        let deadline = ContinuousClock.now + .seconds(5)
        while text(log).isEmpty, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(text(log) == "archlinux login: ")
        merge.close()
    }

    @Test func cutsALongLineAtAKiB() throws {
        let (merge, log, _) = try merged()
        append(String(repeating: "x", count: ConsoleMerge.lineLimit + 10), to: merge, from: .virtio)
        #expect(log.bytes.count == ConsoleMerge.lineLimit)
        merge.close()
        #expect(log.bytes.count == ConsoleMerge.lineLimit + 10)
    }

    @Test func theEndWritesWhatWaitsAndCloses() throws {
        let (merge, log, _) = try merged()
        append("Kernel panic - not syncing", to: merge, from: .uart)
        append("login: ", to: merge, from: .virtio)
        merge.close()
        #expect(text(log) == "Kernel panic - not syncinglogin: ")
        #expect(log.isClosed)
        append("late\n", to: merge, from: .uart)
        #expect(text(log) == "Kernel panic - not syncinglogin: ")
    }
}
