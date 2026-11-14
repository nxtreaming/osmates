---
status: proposed
date: 2026-11-12
---

# ADR-0192: The engine plugs a USB device of the Mac into a port of its own and passes its transfers through IOUSBHost

## Context

[ADR-0191](0191-usb-devices-of-the-mac-in-virtualization-machines.md) gives a running machine's worker the devices the
person chose for OSMates in macOS's Virtual Machine Accessories menu, and Virtualization.framework passes them through
itself. An engine run took none (point 12). `AAUSBAccessory.open(serviceQueue:)` gives this worker alone an
`IOUSBHostDevice`, and IOUSBHost documents the rest:

- `IOUSBHostDevice`: requests on the default control endpoint, enqueued with a completion on a queue; the device and
  configuration descriptors from its cache; `configureWithValue:matchInterfaces:`, after which "the interfaces are not
  guaranteed to be immediately available"; `IOUSBHostObjectDestroyOptions` and `reset`, which re-enumerates the device
  as a new IOService and ends the object.
- `IOUSBHostInterface`, made from the interface's `io_service_t`: `selectAlternateSetting`, which ends the pipes of the
  setting before, and `copyPipeWithAddress`.
- `IOUSBHostPipe`: bulk and interrupt transfers enqueued with a completion, no timeout for interrupt pipes; `clearStall`,
  which also resets the data toggle; isochronous transfers by frame or transaction lists at the Mac controller's frame
  numbers.
- Errors are IOReturn codes in `IOUSBHostErrorDomain`. `tIOUSBHostConnectionSpeed` names the speeds the matching
  dictionary of `IOUSBHostDevice` takes.

A developer on Apple's forums reported an interface open failing with `kIOReturnNotReady` until the device answered a
`GET_STATUS`, after which it opened. Another product's users reported game controllers plugged into a running Windows
guest that got no driver: Windows reads the Microsoft OS string descriptor (index `0xEE`) at a device's first connection
and keeps the answer, so a hot plug that answers it differently from a device at boot is remembered so.

The engine's xHCI ([ADR-0020](0020-hypervisor-devices.md) point 5, [ADR-0099](0099-engine-uses-usb-audio.md),
[ADR-0113](0113-precise-scrolling-and-relative-pointer-capture.md) point 10) had ten USB 2.0 root hub ports, each with
one of OSMates' own devices for the machine's life. Its devices answered every request at once, with the controller's
lock held. A SuperSpeed device's descriptors (`bMaxPacketSize0` of 9, bulk endpoints of 1024 bytes) are invalid on a
USB 2.0 port.

## Decision

1. **Ports.** The root hub has 26 ports. OSMates' own devices keep 1 to 10. Ports 11 to 18 are USB 2.0 ports for the
   Mac's low, full and high speed devices, ports 19 to 26 USB 3.0 ports for its SuperSpeed devices; a faster link
   shows as SuperSpeed. Two Supported Protocol capabilities say so, and the controller has 32 device slots. A device
   goes on the first free port of its kind; the ninth of a kind is refused with the reason. No device of the Mac's
   takes port 9, port 10 or a disc's port.
2. **Hot plug.** A plugged device sets Current Connect Status, its speed and Connect Status Change, with a Port Status
   Change Event while the controller runs, or once Run/Stop is set. A USB 2.0 port then waits for the guest's reset; a
   USB 3.0 port trains its link and is enabled in U0 at once, and takes a warm reset with its own change bit. An
   unplugged device leaves the port empty, disabled and in RxDetect, with Connect Status Change and its event. Its slot
   stays until the guest disables it; its TDs reach nothing and end at the guest's Stop Endpoint. Saved state keeps
   such a slot, and a restore takes it on the empty port, owning nothing. Wake on Connect and
   Wake on Disconnect send a PME to a guest that sleeps ([ADR-0178](0178-linux-wakes-through-root-port-pme.md)).
   Nothing plugs while the controller is saved or stopped, and an unplug after the stop writes no guest memory.
3. **Speed.** The Mac's connection decides the port: the adapter matches `IOUSBHostDevice`'s dictionary with each
   speed of `tIOUSBHostConnectionSpeed` against the device's registry ID. Without a match, the descriptors decide, as
   ADR-0191 point 2 reads them: SuperSpeed by an endpoint 0 of 2^9 bytes on USB 3, high or full by the bulk endpoints,
   else full speed, since an endpoint 0 of 64 bytes is full speed's as well as high speed's.
4. **Requests.** The device answers GET_DESCRIPTOR of the device and of each configuration from the descriptors the
   Mac read when it was attached, `bNumConfigurations` of them up to the first the Mac cannot read; a configuration's
   set that does not parse may be read but not chosen. Every other GET_DESCRIPTOR, the Microsoft OS string descriptor
   and BOS among them, GET_STATUS, class and vendor requests go to the device as the guest sent them, so a device
   plugged in while the guest runs answers as it does at boot. Three requests go through the Mac's stack, which keeps
   the device's pipes in step:
   - SET_CONFIGURATION: `configureWithValue:matchInterfaces:` with NO, so that no driver of the Mac's takes an
     interface; then each interface of the configuration opens, with the pipes of its alternate setting 0.
   - SET_INTERFACE: `selectAlternateSetting`, and the pipes of the new setting.
   - CLEAR_FEATURE(ENDPOINT_HALT): `clearStall`, which resets the data toggle.
   The device's own state answers SET_ADDRESS, which the controller's Address Device did, GET_CONFIGURATION,
   GET_INTERFACE, DEVICE_REMOTE_WAKEUP, the U1, U2 and LTM enables and FUNCTION_SUSPEND. SET_SEL and SET_ISOCH_DELAY
   time the Mac's link and are answered too. TEST_MODE, SET_DESCRIPTOR, SYNCH_FRAME and a configuration or alternate
   setting the descriptors do not have stall.
5. **Waiting.** A request or transfer that waits on the device leaves its TD on the ring, as a NAK does; the
   completion records the result and wakes the port, and the controller asks again. The device gives the result to the
   same request, or to the endpoint's next TD. The controller's control endpoint can now wait too: a wake serves it
   while its TD waits. Work that waits on the Mac's stack runs on the device's own serial queue, never on a vCPU or with
   the controller's lock held. An IN TD with less room than the data that came is babble. An OUT TD the guest gave up
   on finishes on the device first, and the next TD of other data goes after it; so does a control request.
6. **Results.** A STALL halts the endpoint with a Stall Error. Data past the room of the transfer is Babble Detected.
   A device that left, did not answer or timed out, an aborted transfer and any other IOReturn end the TD with a USB
   Transaction Error and halt the endpoint. A short read is a short packet.
7. **Not ready.** An interface that answers `kIOReturnNotReady`, or is not yet a child of the device in the service
   plane, opens again once the device answers GET_STATUS: polled every 25 ms, 40 times at most, for up to 5 opens. Past
   that, SET_CONFIGURATION ends with a USB Transaction Error and the device stays unconfigured.
8. **Isochronous devices.** The engine refuses them before it opens them, as `USBRefusal.isochronous`, whose words name
   the engine. IOUSBHost moves isochronous data at the Mac controller's frame numbers, while the guest's schedule runs on
   its own counter, which stands still while the machine is held (ADR-0099 point 7); passing one through would need a
   rate-matching buffer per endpoint, as OSMates Audio has for the one device the engine makes itself. The listing's
   warning before the attach stays (ADR-0191 point 5).
9. **Resets.** A port reset and a controller reset give the guest an unconfigured device: what was under way finishes
   nothing, and the interfaces close. The device stays configured on the Mac until the guest's next SET_CONFIGURATION.
   The engine never resets the device on the Mac, which would end the connection.
10. **Back to macOS.** `MachineUSBPassthrough` keeps a machine's devices by registry ID. The device goes back to macOS,
    its interfaces destroyed and the accessory closed, on every way out: its detach; its removal from the Mac, which
    IOKit's termination interest reports and which reaches the run as `usbDeviceLeft`; the machine's end; and an attach
    that fails once the device was opened, as when every port of its kind is taken. An attach of a device under way or
    attached is `alreadyAttached`.
11. **Ports and adapters.** `USBHostConnection`, `USBHostInterface` and `USBHostPipe` are application ports.
    `AccessoryAccessDevices.open` returns the IOUSBHost adapter, `IOUSBHostConnection`, and maps AccessoryAccess's
    codes as the framework's attach does (`inUse`, `notReady`). The worker's composition root hands it to
    `HypervisorEngine(openUSB:)`; the engine imports neither AccessoryAccess nor IOUSBHost. OSMates' own devices are
    `USBBuiltInDevice`s, which answer every request at once.
12. **Surfaces.** Nothing special-cases the engine: an engine run's `usbRefusal` is nil once its worker can open
    devices, and the CLI, MCP, the pane and the window's menu are ADR-0191's. Saved memory never holds a device of
    the Mac's: the runner refuses a suspend or a memory snapshot first (ADR-0191 point 8), and the controller's
    capture fails while one is plugged.
13. **Every configuration.** A guest may choose any configuration it reads, and macOS reports only the one the device
    has now. On a machine whose policy is allowlist or blocked, and on a sandbox, the engine judges every configuration
    it read by ADR-0086 decision 17: a device with a network adapter's class in any of them is refused once they are
    read, before it is plugged, as `networkClass`. The machine takes the limit from the spec it starts with, and from
    the runner at each policy change (`limitUSB`), which names the devices in that it now refuses; the runner takes
    them out as ADR-0191 point 4 does.

## Consequences

- Windows machines, and Linux machines on the engine, take the Mac's drives, keys and other devices that have no
  isochronous endpoints, plugged in and unplugged while they run, with the drivers a device present at boot gets.
- Guests see 16 more root hub ports, empty until a device comes.
- A slow or silent device holds only its own TDs; OSMates' own keyboard and the vCPUs go on.
- Cameras, microphones and other isochronous devices are refused on the engine with the reason.
- Data a device sent for an IN TD the guest stopped goes to the endpoint's next TD. An OUT transfer the guest gave up
  on may still have reached the device.
- A device whose interfaces never get ready fails its SET_CONFIGURATION, and the guest shows it with a problem.
- That interfaces open while no driver matched them is not yet seen with a real device; a USB drive on a Windows machine shows it first.
- A new fuzz target, `usb-passthrough`, drives the device with every request a guest can send and every answer the
  Mac's stack can give ([ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md)). `xhci` plugs and unplugs devices of the
  Mac's that answer at once, later, with a stall or with the bus's failure, on all 26 ports.
- A drive that is also a modem in another configuration is refused on a limited machine on the engine, though macOS
  reports only its drive.

## Alternatives

- A SuperSpeed device at high speed on a USB 2.0 port, with `bMaxPacketSize0` and bulk sizes rewritten: the device
  still sends 1024-byte packets, which babble into a TD sized for 512, and Windows checks descriptors against the
  port's speed.
- Hot plug on the free disc ports 4 to 8: USB 2.0 only, fewer when discs are there, and Windows Setup looks for its
  disc at port 4 ([ADR-0051](0051-firmware-trust-setup-and-tpm-state.md)).
- Requests answered with the controller's lock held: a slow device would hold a vCPU and every other device.
- SET_CONFIGURATION, SET_INTERFACE and CLEAR_FEATURE sent as the guest wrote them: the Mac's pipes and data toggles would
  no longer match the device.
- `matchInterfaces` YES: the Mac's drivers would take the interfaces first, and macOS would mount a drive the guest has.
- Resetting the device on the Mac at the guest's port reset: `reset` ends the `IOUSBHostDevice` and re-enumerates it
  under another registry ID.
- Isochronous transfers through frame lists: the two clocks above.

## Amendments

- [ADR-0020](0020-hypervisor-devices.md) point 5: the root hub has 26 ports, 11 to 26 for the Mac's devices, and 32
  slots; a device comes and goes while the machine runs.
- [ADR-0064](0064-hypervisor-memory-and-suspend.md) point 9: the xHCI saves its 26 ports, and its capture fails while a
  device of the Mac's is plugged.
- [ADR-0099](0099-engine-uses-usb-audio.md) decision 1: sound keeps port 9; hot plug is this ADR's, on ports of its own.
- [ADR-0086](0086-worker-enforces-network-egress-policy.md) decision 17: the engine judges every configuration of a
  device.
- [ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md) point 7: `usb-passthrough` joins the hypervisor's targets, and
  `xhci` plugs and unplugs devices.
- [ADR-0113](0113-precise-scrolling-and-relative-pointer-capture.md) point 10: OSMates' own devices keep ports 1 to
  10 of 26.
- [ADR-0191](0191-usb-devices-of-the-mac-in-virtualization-machines.md) point 12: the engine passes devices through;
  point 5: the engine refuses isochronous devices.
- Point 1 is amended by [ADR-0198](0198-usb-camera-on-the-engine.md) on 2026-11-13: ports 11 and 12 are OSMates' own
  devices that come and go with a setting, the camera and the security key; the Mac's devices take ports 13 to 20 (USB
  2.0) and 21 to 28 (USB 3.0), of 28.
- Point 8 is amended by [ADR-0208](0208-isochronous-usb-devices-on-the-engine.md) on 2026-11-14: the engine passes
  devices with isochronous endpoints through, each isochronous endpoint streaming through a bounded ring of its own at
  the Mac's frames, and `USBRefusal.isochronous` is gone. The rejected alternative of isochronous transfers is taken up
  with transaction lists, which replace the deprecated frame lists, and with a ring between the two clocks.
- Point 4 is amended by [ADR-0208](0208-isochronous-usb-devices-on-the-engine.md) on 2026-11-14: every IN reply, the
  device's own answers and forwarded ones, is at most its wLength.

Tests: `XHCIHotPlugTests`, `USBPassthroughDeviceTests`, `IOUSBHostStatusTests`, `XHCITests.describesItselfAndItsPorts`,
`XHCITests.reportsItsPortsAndIST`, `HypervisorFuzzTests` (`usb-passthrough`, `xhci`), `DeviceIdentifiersTests`,
`RunnerUSBTests.theEngineIsHeldToThePolicyOverEveryConfiguration`.
