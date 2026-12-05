---
status: accepted
date: 2026-11-12
---

# ADR-0191: The person gives OSMates a USB device in macOS's menu, and a running machine's worker passes it through

## Context

macOS 27 lets an app pass a USB device of the Mac to a virtual machine through two public frameworks:

- AccessoryAccess. `AAUSBAccessoryManager.shared` registers a listener with matching criteria, an empty list matching
  every device. Its completion hands over the devices already connected; `usbAccessoryDidConnect` and
  `usbAccessoryDidDisconnect` follow on arbitrary threads. An `AAUSBAccessory` has the device's `registryID`, its device
  descriptor and its current configuration's descriptor set (nil while it is not configured), and
  `open(serviceQueue:)`, which gives an exclusive `IOUSBHostDevice` and fails with `accessoryNotAccessible` when another
  worker process of the same app opened it, or `invalidAccessoryState`. It codes itself for XPC. A fast user switch or a
  logout disconnects every device, and the return connects them again.
- The manager "presents UI on behalf of your application, which means you can only use it from an application that
  implements a UI, that is, one that appears in the Dock". No API lets an app ask for a device: the person gives one to
  the app in the Virtual Machine Accessories menu that macOS shows in the menu bar while such a listener is registered.
- Virtualization. `VZUSBPassthroughDeviceConfiguration(device:)` takes an `AAUSBAccessory` and captures the device when
  the machine starts with it on a `VZUSBControllerConfiguration`, or when `VZUSBController.attach(device:)` takes a
  `VZUSBPassthroughDevice` on the machine's queue. Attach fails with `VZErrorDeviceAlreadyAttached` or
  `VZErrorDeviceInitializationFailure`, detach with `VZErrorDeviceNotFound`. `VZUSBControllerDelegate`'s
  `usbPassthroughDeviceDidDisconnect` says the framework detached a device whose IOService went away.
- The entitlement. AccessoryAccess needs `com.apple.developer.accessory-access.usb`, Xcode's Claim USB Accessory
  capability; without it every call fails with `AAErrorCode.internalError`, "Unable to communicate with service".
  Apple's DTS calls it a restricted entitlement in that a provisioning profile must authorize it, so it needs an app
  bundle with an embedded profile; it is added in Signing & Capabilities, with no request to Apple. Apple documents no
  Info.plist key for it. `com.apple.security.device.usb` is the App Sandbox's, which a process outside the sandbox does
  not need. `com.apple.vm.device-access`, the older entitlement for capturing devices through IOUSBHost, needs Apple's
  approval and is not used.
- What passes through. Apple keeps no list of devices. Developers on Apple's forums report USB drives working and an
  iPhone, a camera and a microphone failing, one with the framework's "A USB passthrough device with isochronous
  endpoints is not supported."

What OSMates has already:

- Every running worker is a regular app in the Dock, with or without its window ([ADR-0009](0009-per-vm-dock-identity.md)).
  The app does not always run; osmatesd is a LaunchAgent without a UI.
- A Virtualization.framework run has an xHCI controller for its discs when it is a macOS machine, has a display or starts
  with a disc, since a Linux guest without its xHCI driver cannot load saved memory with one
  ([ADR-0152](0152-optical-disc-changes-while-running.md) point 4,
  [ADR-0079](0079-snapshots-and-machine-settings.md) point 13).
- A machine whose policy is allowlist or blocked, or a sandbox, refuses USB devices a network adapter could be
  ([ADR-0086](0086-worker-enforces-network-egress-policy.md) decision 17).
- Machine Settings has a pane per item; USB was to come with passthrough ([ADR-0079](0079-snapshots-and-machine-settings.md)
  point 8).

## Decision

1. **Who follows.** The worker of a running machine, the process that holds the machine, registers one listener with an
   empty list from the moment the machine runs until its run ends; a creation registers none. The app and osmatesd never
   use AccessoryAccess. Only the worker target has the entitlement, with the profile Xcode's automatic signing makes for
   a development build and the Developer ID profile `OSMates Worker Developer ID` for a release; the adapter,
   `AccessoryAccessDevices` in `OSMatesAccessories`, is the only module that imports the framework, beside the engine
   that takes its objects. Every worker is a process of the same app, so a device given to OSMates once reaches every
   running machine's list; the first that attaches it holds it, and another's attach is refused as in use.
2. **The record.** `HostUSBDevice` comes from the descriptors, which `USBDescriptors` reads with every length checked (a
   fuzz target, `usb-descriptors`), and the strings IOKit read from the device, by USBSpec.h's documented registry keys,
   without a control or format character and at most 126 UTF-16 code units each. Its classes are the device's, its
   interface associations' and every interface's of every alternate setting; it is isochronous when any endpoint of any
   alternate setting is. The speed is only what the descriptors tell: SuperSpeed by an endpoint 0 of 2^9 bytes on USB
   3, high or full by the size of bulk endpoints, else unknown, since the registry's speed key is marked for Apple's
   use. A device whose configuration does not parse is listed as not configured; one whose device descriptor does not
   parse is left out, with a log line.
3. **Remembering.** An attach remembers the device in the machine's `config.json` as `usbDevices`, by vendor, product
   and serial, with its name; a detach forgets it, also while the machine is shut down; a machine keeps at most 32. A
   remembered device given to OSMates while the machine runs and nothing holds it goes in again by itself, also after
   the person resumes it, with an event; one the machine then refuses or the framework fails is an event with the
   reason. A key without a serial matches any device of its model. A clone remembers none of its source's devices. The worker's spec keeps the list, which osmatesd
   records after each attach or detach and a rejoin brings to a restarted osmatesd.
4. **Refusals.** ADR-0086 decision 17 applies to the person's attaches, to agents' and to a remembered device's: on a
   machine whose policy is allowlist or blocked, or an agent sandbox (`isSandbox`, from its preset), a device whose
   device class, an association's class or any interface's class is communications (0x02), CDC data (0x0A), wireless
   controller (0xE0) or vendor-specific (0xFF) is refused, and so is a device that is not configured, whose interfaces
   cannot be read. A policy change to allowlist or blocked takes such devices out at once; a device whose detach then
   fails stays counted as attached, and the machine is turned off as failed, with the device's name and the reason.
   The classes are those of the configuration macOS reports, the one the device has now. A guest may choose another
   with SET_CONFIGURATION: the engine reads every configuration and judges them all
   ([ADR-0192](0192-usb-devices-of-the-mac-on-the-engine.md) point 13), but Virtualization.framework passes the
   request to the device and gives OSMates no other configuration. So on Virtualization.framework a device with a
   network adapter's interface only in a configuration it does not have now gets past the check, and a guest can switch
   to it: that risk remains, and the threat model names it.
5. **Isochronous devices.** A device with isochronous endpoints carries a warning in every listing. `vm usb attach`
   prints it on standard error before it asks, the pane asks with an alert, and vm_usb_attach's result repeats it. The
   attach is not refused ahead: the framework's refusal comes back with its reason.
6. **Errors.** A refusal names the device and the reason (`usbDeviceRefused`), a framework's or AccessoryAccess's failure
   too (`usbDeviceNotAttached`): `accessoryNotAccessible` is in use, `invalidAccessoryState` not ready,
   `VZErrorDeviceAlreadyAttached` attached already, and any other error keeps the framework's own words, never a bare
   code. A device not given to OSMates lists those that are and points to the menu (`noSuchUSBDevice`); an ID that
   several given devices share lists their serials (`ambiguousUSBDevice`).
7. **The controller.** Passthrough devices go on the xHCI controller of ADR-0152 point 4, which a Linux machine without a
   display also gets when it starts with a remembered device. An attach on a run without it remembers the device and
   says so, for the next start.
8. **Saved memory.** While a passthrough device is attached the machine saves no memory: a device goes back to the Mac as
   a run ends, so memory saved with it could not be restored with it, and taking a drive out under a guest that writes it
   loses data. A suspend and a snapshot with memory are refused with the devices' names, an automatic snapshot holds the
   disks only, and a quit offers Shut Down only, as for ADR-0079 point 13's refusals. Detaching them lets it save again.
9. **Names.** A device's label is its product string, else its maker's with the ID, else the ID; a listing with two
   devices of one vendor and product adds each one's serial. A request names a device by `vendor:product` in hex, and by
   its serial when two share it.
10. **Surfaces.** `osmates vm usb list|attach|detach`, each with `--json` (`USBDeviceListing`, `USBDeviceChange`). MCP
    gets `vm_usb_devices` in every profile, and `vm_usb_attach` and `vm_usb_detach`, operation `usb`, only in the full
    profile, with scope `usb` and the machine's lease; a creator's implied scopes leave `usb` out,
    as they leave copies and the network. Machine Settings gains a USB pane with the devices, Attach and Detach, the
    remembered devices with Forget, and the pointer to the menu; the machine window gains I/O > USB Devices, the given
    devices checked while attached, which the run's report carries, and USB Settings…. When nothing is given, every
    surface points to the Virtual Machine Accessories menu. Events `usbAttached`, `usbDetached` and `usbNotAttached`
    reach the audit trail, and `vm info` and vm_info show the remembered devices in the configuration.
11. **Card readers.** A USB card reader is a mass storage device and passes through with its card. A reader that is not
    USB, as a Mac's own SD slot, is no accessory; OSMates has no path for a block device: discs are image files the
    worker opens by path ([ADR-0152](0152-optical-disc-changes-while-running.md) point 3), and a `/dev/disk` node needs
    root or the operator group. Such a card's contents go in as a disk image made of it, or through a share.
12. **The engine.** Until its own passthrough, an engine run's listing says the engine passes no device through; the
    ports and surfaces are the same.

## Consequences

- The person gives a device once in macOS's menu; the machine they attach it to keeps it across starts, plugs and
  unplugs, until they detach it.
- The menu shows only while a machine runs, since only a running worker registers a listener; every surface says so.
- A machine with a device attached can't suspend or take a memory snapshot until the device is detached.
- Building the worker needs a provisioning profile with the capability. `make build` gets one from Xcode's automatic
  signing: on 2026-11-12 it made a Mac Team Provisioning Profile for `com.osmates.OSMates.Worker` with the entitlement,
  and the signed worker launched.
- A release signs the worker with the Developer ID profile `OSMates Worker Developer ID`, made on the developer
  portal for the App ID `com.osmates.OSMates.Worker` with the capability and the team's Developer ID
  Application certificate. It is installed in `~/Library/Developer/Xcode/UserData/Provisioning Profiles`, and the
  release job installs it from the secret `WORKER_PROVISIONING_PROFILE`; the repository does not carry it. The worker
  target's `PROVISIONING_PROFILE_SPECIFIER` is `$(OSMATES_WORKER_PROFILE)`, which `Configs/Shared.xcconfig` leaves
  empty, Xcode's default, so every other build signs automatically. `scripts/release/release.sh` sets it on the
  manually signed archive alone, and `Configs/ExportOptions.plist` maps the worker's identifier to the profile by name.
- `make release` stops before building unless exactly one installed profile has that name, and it is a Developer ID
  profile of team D7HJ5TFYCU for that App ID, not expired, with the entitlement and the certificate of the keychain's
  Developer ID Application identity. After the export it stops unless the worker embeds that profile, each of its
  slices claims the entitlement, and no other bundle carries a profile. A worker built without the entitlement lists
  macOS's reason as AccessoryAccess gives it.
- Two machines see the same devices; the second attach of one is refused as in use.
- The record trusts no byte of a device: descriptors are parsed with checked lengths, strings cleaned and bounded.

## Alternatives

- The app holding the listener and handing devices to workers by their XPC form: the app does not always run, and the
  command line and agents work without it. osmatesd shows no UI, which the manager needs.
- IOUSBHost capture with `com.apple.vm.device-access`: needs Apple's approval, which AccessoryAccess replaces.
- Refusing isochronous devices ahead: Apple documents no rule, and a later framework may take some.
- Detaching devices around each save of memory: the guest loses a drive it writes to, silently.
- One listener a device, through matching criteria: the person gives devices in the menu, which an empty list follows
  whatever they give.

## Amendments

- Point 12 is amended by [ADR-0192](0192-usb-devices-of-the-mac-on-the-engine.md) on 2026-11-12: the engine passes
  devices through, on ports of its own; point 5: the engine refuses a device with isochronous endpoints when it is
  attached, and the refusal names the engine.
- Point 5 and its amendment by ADR-0192 are amended by
  [ADR-0208](0208-isochronous-usb-devices-on-the-engine.md) on 2026-11-14: the engine takes a device with isochronous
  endpoints; the warning says that a machine that does not run on the engine may refuse it and that on the engine its
  video or sound can skip while the Mac is busy.
- On 2026-11-29, [ADR-0212](0212-account-sign-in-and-entitlements.md) changes the release checks. The worker's profile
  must also allow Enhanced Security's entitlements, which Xcode asks of a profile for a target that claims them. The
  official app embeds its own profile, `OSMates Developer ID`, and no bundle other than the worker and the app may
  carry one.
- On 2026-12-01 no GitHub Actions job makes releases, so no release job installs the worker's profile from
  `WORKER_PROVISIONING_PROFILE`: the Mac that releases has it installed.
- Amended by [ADR-0221](0221-current-and-previous-macos.md) (2026-12-03): AccessoryAccess and `VZUSBPassthroughDevice`
  are macOS 27's; on an older Mac no listener registers, every listing and attach says the Mac needs macOS 27 or later,
  remembered devices stay, and the worker links AccessoryAccess weakly.
