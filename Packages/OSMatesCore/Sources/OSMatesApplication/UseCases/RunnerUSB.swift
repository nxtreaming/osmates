import Foundation
import OSMatesDomain

// The devices macOS gives OSMates, followed while the machine runs, and the ones it remembers, attached again whenever
// they come back (ADR-0191).
struct RunnerUSB {
    var follower: Task<Void, Never>?
    // The devices given now, by registry ID, in the order they came.
    var given: [HostUSBDevice] = []
    var attached: Set<UInt64> = []
    // Nil until the source first answers.
    var listed = false
    // Why macOS gives OSMates no device, as without the app's entitlement.
    var unavailable: String?
    // Why the run's engine takes no device, as it last said.
    var engineRefusal: USBRefusal?
}

extension VirtualMachineRunner {
    // Once the machine runs; a creation, or a Mac without USB passthrough, takes no device (ADR-0221).
    func startUSB() async {
        guard installation == nil, usb.follower == nil else { return }
        guard usbOnThisMac == nil else { return publishUSB() }
        usb.engineRefusal = await machine?.usbRefusal
        _ = await machine?.limitUSB(usbLimit)
        defer { publishUSB() }
        guard let usbAccessories else {
            usb.unavailable = "this worker follows no USB devices"
            return
        }
        let events = usbAccessories.follow()
        usb.follower = Task { [weak self] in
            for await event in events {
                await self?.take(event)
            }
        }
    }

    // At the run's end: the engine lets the devices go with the machine.
    func stopUSB() {
        usb.follower?.cancel()
        usb.follower = nil
        usb.given = []
        usb.attached = []
        usb.listed = false
        publish { $0.usb = nil }
    }

    // The window's USB menu reads it from the report.
    func publishUSB() {
        let listing = usbListing()
        publish { $0.usb = listing }
    }

    func take(_ event: USBAccessoryEvent) async {
        switch event {
        case .listed(let devices):
            usb.given = devices
            usb.listed = true
            usb.unavailable = nil
            log("macOS gives OSMates \(devices.count) USB device\(devices.count == 1 ? "" : "s").")
            await attachRemembered()
        case .connected(let device):
            usb.given.removeAll { $0.registryID == device.registryID }
            usb.given.append(device)
            log("\(device.displayName) (\(device.hexID)) is given to OSMates.")
            await attachRemembered()
        case .disconnected(let registryID):
            let device = usb.given.first { $0.registryID == registryID }
            usb.given.removeAll { $0.registryID == registryID }
            await deviceLeft(registryID, device: device)
        case .unavailable(let reason):
            usb.unavailable = reason
            usb.listed = true
            log("macOS gives OSMates no USB device: \(reason)")
        }
        publishUSB()
    }

    // The engine's own word that a device left, or the source's; either is recorded once.
    func deviceLeft(_ registryID: UInt64, device: HostUSBDevice? = nil) async {
        guard usb.attached.remove(registryID) != nil else { return }
        try? await machine?.detachUSB(registryID: registryID)
        let name = device?.displayName ?? "A USB device"
        log("\(name) left the machine.")
        await record(.usbDetached(device: name, reason: .unplugged))
        await publishCanSuspend()
        publishUSB()
    }

    // Each remembered device that is given and not in, while nothing holds the run: a refusal is recorded once a
    // connection.
    func attachRemembered() async {
        guard usbOnThisMac == nil, usbTakesDevicesNow == nil, let machine else { return }
        let keys = assignment?.spec.usbDevices ?? []
        for device in usb.given where !usb.attached.contains(device.registryID) {
            guard keys.contains(where: { $0.matches(device) }) else { continue }
            let label = device.label(among: usb.given)
            if let refusal = await refusal(of: device, on: machine) {
                log("\(label) is remembered but not attached: \(refusal.reason).")
                await record(.usbNotAttached(device: label, reason: refusal.reason))
                continue
            }
            do {
                try await withLifecycleTurn { try await machine.attachUSB(device) }
                usb.attached.insert(device.registryID)
                log("\(label) came back and is attached again.")
                await record(.usbAttached(device: label, again: true))
                await publishCanSuspend()
                publishUSB()
            } catch {
                let reason = Self.usbReason(error)
                log("\(label) is remembered but not attached: \(reason).")
                await record(.usbNotAttached(device: label, reason: reason))
            }
        }
    }

    // This Mac's macOS, as osmatesd read it, has no USB passthrough: the machine keeps its remembered devices.
    var usbOnThisMac: USBAvailability? {
        assignment.flatMap { USBAvailability.on($0.macOS) }
    }

    // Why nothing goes in now, as a listing says; nil once the machine runs and nothing holds it.
    var usbTakesDevicesNow: USBAvailability? {
        if installation != nil { return .notNow(.creating) }
        if isSuspending || isShuttingDown || state == .stopping { return .notNow(.stopping) }
        if state == .starting || machine == nil { return .notNow(.starting) }
        if pauseReason != nil { return .notNow(.paused) }
        guard state == .running else { return .notRunning }
        return nil
    }

    private func refusal(of device: HostUSBDevice, on machine: any RunningMachine) async -> USBRefusal? {
        usb.engineRefusal = await machine.usbRefusal
        if let refusal = usb.engineRefusal { return refusal }
        return USBRefusal.policy(
            for: device, egress: egressPolicy.mode, sandbox: assignment?.spec.isSandbox == true)
    }

    // MARK: - Requests

    public func usbDevices() async throws -> USBDeviceListing {
        if let machine {
            usb.engineRefusal = await machine.usbRefusal
        }
        return usbListing()
    }

    func usbListing() -> USBDeviceListing {
        let keys = assignment?.spec.usbDevices ?? []
        var availability = usbOnThisMac ?? usbTakesDevicesNow ?? .ready
        let engineRefusal = machine == nil ? nil : usb.engineRefusal
        if availability == .ready, let reason = usb.unavailable {
            availability = .unavailable(reason)
        } else if availability == .ready, let engineRefusal {
            availability = .refused(engineRefusal)
        }
        var entries: [USBDeviceEntry] = []
        for device in usb.given {
            let refusal =
                engineRefusal
                ?? USBRefusal.policy(
                    for: device, egress: egressPolicy.mode, sandbox: assignment?.spec.isSandbox == true)
            entries.append(
                USBDeviceEntry(
                    device: device, label: device.label(among: usb.given),
                    attached: usb.attached.contains(device.registryID),
                    remembered: keys.contains { $0.matches(device) }, refusal: refusal))
        }
        return USBDeviceListing(
            machine: machineName, availability: availability, devices: entries,
            remembered: keys.map { key in
                USBRememberedDevice(key: key, present: usb.given.contains { key.matches($0) })
            })
    }

    // The person's or an agent's attach, which the machine remembers; a run without the controller remembers the
    // device for its next start.
    public func attachUSB(_ selector: USBDeviceSelector) async throws -> USBDeviceChange {
        if let notNow = usbOnThisMac ?? usbTakesDevicesNow {
            throw ServiceError.usbNotNow(machine: machineName, notNow)
        }
        if let reason = usb.unavailable { throw ServiceError.usbNotNow(machine: machineName, .unavailable(reason)) }
        guard let machine else { throw ServiceError.workerNotReady(machineName) }
        let device = try pick(selector)
        let label = device.label(among: usb.given)
        if usb.attached.contains(device.registryID) {
            return USBDeviceChange(entry: try await entry(of: device), key: rememberedKey(of: device), remembered: true)
        }
        if let refusal = await refusal(of: device, on: machine) {
            let remembers = refusal.waitsForRestart
            if remembers {
                remember(device)
            }
            throw ServiceError.usbDeviceRefused(
                machine: machineName, device: label, reason: refusal, remembered: remembers)
        }
        do {
            try await withLifecycleTurn {
                if let notNow = usbTakesDevicesNow { throw ServiceError.usbNotNow(machine: machineName, notNow) }
                try await machine.attachUSB(device)
            }
        } catch let refusal as USBRefusal {
            throw ServiceError.usbDeviceRefused(machine: machineName, device: label, reason: refusal, remembered: false)
        } catch let failure as USBAttachFailure {
            throw ServiceError.usbDeviceNotAttached(machine: machineName, device: label, reason: failure)
        } catch let error as ServiceError {
            throw error
        } catch {
            throw ServiceError.usbDeviceNotAttached(
                machine: machineName, device: label, reason: .refused(Self.usbReason(error)))
        }
        usb.attached.insert(device.registryID)
        let key = remember(device)
        log("\(label) is attached.")
        await record(.usbAttached(device: label, again: false))
        await publishCanSuspend()
        return USBDeviceChange(entry: try await entry(of: device), key: key, remembered: true)
    }

    // Out of the guest at once, and forgotten, so that it does not come back by itself.
    public func detachUSB(_ selector: USBDeviceSelector) async throws -> USBDeviceChange {
        let keys = assignment?.spec.usbDevices ?? []
        let attached = usb.given.filter { usb.attached.contains($0.registryID) && selector.matches($0) }
        let remembered = keys.filter(selector.matches)
        guard attached.count <= 1, attached.isEmpty ? remembered.count <= 1 : true else {
            let serials = attached.isEmpty ? remembered.map { $0.serial ?? "" } : attached.map { $0.serial ?? "" }
            throw ServiceError.ambiguousUSBDevice(device: selector.hexID, serials: serials)
        }
        guard let target = attached.first.map(\.key) ?? remembered.first else {
            throw ServiceError.usbDeviceNotRemembered(
                machine: machineName, device: selector.description, remembered: keys.map(\.displayName))
        }
        var entry: USBDeviceEntry?
        if let device = attached.first {
            let label = device.label(among: usb.given)
            if let notNow = usbTakesDevicesNow, notNow != .notNow(.paused) {
                throw ServiceError.usbNotNow(machine: machineName, notNow)
            }
            do {
                try await withLifecycleTurn { try await machine?.detachUSB(registryID: device.registryID) }
            } catch {
                throw ServiceError.controlFailed("\(label) did not leave \(machineName): \(Self.usbReason(error)).")
            }
            usb.attached.remove(device.registryID)
            log("\(label) was detached.")
            await record(.usbDetached(device: label, reason: .asked))
            await publishCanSuspend()
            forget(device.key)
            entry = try await self.entry(of: device)
        } else {
            forget(target)
        }
        return USBDeviceChange(entry: entry, key: target, remembered: false)
    }

    // A policy that now limits the network takes out every device a network adapter's class could carry
    // (ADR-0086 decision 17); a device that stays in turns the machine off, since its network bypasses the filter.
    func enforceUSBPolicy() async {
        guard let machine else { return }
        let sandbox = assignment?.spec.isSandbox == true
        // The engine's own judgement covers the configurations macOS does not report.
        let refusedByEngine = await machine.limitUSB(usbLimit)
        for device in usb.given where usb.attached.contains(device.registryID) {
            guard
                let refusal = USBRefusal.policy(for: device, egress: egressPolicy.mode, sandbox: sandbox)
                    ?? refusedByEngine[device.registryID]
            else { continue }
            let label = device.label(among: usb.given)
            do {
                try await machine.detachUSB(registryID: device.registryID)
            } catch {
                await turnOffAsFailed(Self.usbStayed(label, refusal: refusal, error: error))
                return
            }
            usb.attached.remove(device.registryID)
            log("\(label) was detached: \(refusal.reason).")
            await record(.usbDetached(device: label, reason: .policy))
            await publishCanSuspend()
            publishUSB()
        }
    }

    static func usbStayed(_ label: String, refusal: USBRefusal, error: any Error) -> String {
        "\(label) stayed in the machine, as its detach failed (\(usbReason(error))): \(refusal.reason). OSMates turned "
            + "the machine off."
    }

    private func pick(_ selector: USBDeviceSelector) throws -> HostUSBDevice {
        do {
            return try selector.pick(from: usb.given)
        } catch .ambiguous(_, let serials) {
            throw ServiceError.ambiguousUSBDevice(device: selector.hexID, serials: serials)
        } catch {
            throw ServiceError.noSuchUSBDevice(
                device: selector.description, given: usb.given.map { "\($0.label(among: usb.given)) (\($0.hexID))" })
        }
    }

    private func entry(of device: HostUSBDevice) async throws -> USBDeviceEntry? {
        try await usbDevices().devices.first { $0.device.registryID == device.registryID }
    }

    private func rememberedKey(of device: HostUSBDevice) -> USBDeviceKey {
        (assignment?.spec.usbDevices ?? []).first { $0.matches(device) } ?? named(device)
    }

    private func named(_ device: HostUSBDevice) -> USBDeviceKey {
        var key = device.key
        key.name = device.displayName
        return key
    }

    // The run's spec keeps the list, which osmatesd records and a rejoin brings to a restarted osmatesd.
    @discardableResult
    private func remember(_ device: HostUSBDevice) -> USBDeviceKey {
        let key = named(device)
        recordUSB(USBDeviceKey.remembering(key, in: assignment?.spec.usbDevices ?? []))
        publishUSB()
        return key
    }

    private func forget(_ key: USBDeviceKey) {
        recordUSB(USBDeviceKey.forgetting(key, in: assignment?.spec.usbDevices ?? []))
        publishUSB()
    }

    var usbLimit: USBNetworkLimit? {
        USBNetworkLimit(egress: egressPolicy.mode, sandbox: assignment?.spec.isSandbox == true)
    }

    // Saved memory cannot hold them, so a snapshot with memory and a suspend wait for their detach.
    var attachedUSBNames: [String] {
        usb.given.filter { usb.attached.contains($0.registryID) }.map { $0.label(among: usb.given) }
    }

    static func usbReason(_ error: any Error) -> String {
        switch error {
        case let failure as USBAttachFailure: failure.reason
        case let refusal as USBRefusal: refusal.reason
        case let error as ServiceError: Explanation(error).description
        default: String(describing: error)
        }
    }
}
