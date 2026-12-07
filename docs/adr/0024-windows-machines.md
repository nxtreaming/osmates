---
status: accepted
date: 2026-10-08
---

# ADR-0024: Windows machines install from the user's ISO image with an answer file

## Context

Windows 11 for Arm runs on the Hypervisor.framework engine: UEFI with Secure Boot, a TPM 2.0, NVMe, USB input and
DVD-ROM drives ([ADR-0018](0018-hypervisor-engine.md) to [ADR-0023](0023-optical-discs.md)). Microsoft gives the
ISO image to whoever accepts its license on its download page; OSMates may not hand it on, and has no address to
fetch it from that lasts.

Windows Setup installs without questions when a disc contains `autounattend.xml`, whose settings Microsoft's
Unattended Windows Setup Reference documents. Windows 11 Pro was installed that way without passing over any
hardware requirement.

Microsoft's media boots only if a key is pressed while its loader shows "Press any key to boot from CD or DVD",
for five seconds. Its image has a loader that does not ask, which a disc mastered again from the image's files
would use; EDK2 boots the one that asks.

## Decision

1. **Image.** `windows` names Windows 11 from installation media the user provides: `osmates vm create --image
   windows --iso <file>`. The daemon clones the file into the machine's staging bundle, so the machine reads its own
   copy while Setup runs, and the copy goes when Setup is done.
2. **Machine.** Firmware boot on the engine of ADR-0018, with what Windows 11 asks of a PC: at least 2 CPUs, 4 GiB
   of memory and a 64 GiB disk, Secure Boot and a TPM 2.0. The bundle keeps the firmware it was installed with
   (`firmware.fd`), its variables (`nvram.bin`, with the keys of [ADR-0025](0025-secure-boot-keys.md)) and the
   TPM's state (`tpm/`): the TPM has measured that firmware, and a newer one would look to Windows like a changed
   PC. The machine's name is also the computer's, so it has
   15 characters at most. Its network is the engine's USB adapter on a NAT network
   ([ADR-0026](0026-hypervisor-network.md)), which Setup runs without.
3. **Answer file.** `WindowsAnswerFile` writes `autounattend.xml` onto a second disc: US English, one disk with
   an EFI system partition, a reserved partition and Windows, the edition Windows 11 Pro with the setup key
   Microsoft publishes for it, a local administrator with the name and password of the request, and no online
   account. In specialize it sets `PreventDeviceEncryption` of `Microsoft-Windows-SecureStartup-FilterDriver`, the
   setting Microsoft documents for turning off automatic device encryption, which on a local account encrypts C: with
   a clear key that protects nothing; the person can still turn BitLocker on. It asks for one automatic logon of that
   account, whose first logon commands set the boot manager's `highestmode` option, so that Windows starts in the
   firmware's largest display mode, and its options for booting after a failure ([ADR-0029](0029-hypervisor-snapshots.md)), install the virtio GPU's display driver
   and make its display the only one ([ADR-0030](0030-virtio-gpu.md)), install the guest agent
   ([ADR-0028](0028-windows-guest-agent.md)), and shut Windows down. It has no setting that makes Setup skip a
   check. The password is only on that disc, which is deleted with the media.
   Windows counts a logon when it completes, and the shutdown ends this one before that: the machine's first
   start logs the account in once more, and later ones ask for the password.
4. **Installation at creation.** As for macOS ([ADR-0017](0017-macos-machines.md)), the machine is staged, a worker
   runs it, and the bundle joins the library when the worker stops. Here the worker simply runs the machine with
   the two discs in DVD-ROM drives. The supervisor reads the firmware's console, and when the firmware starts the
   disc it presses Return on the machine's keyboard, once a second for five seconds. Setup restarts the machine
   twice through PSCI, and the shutdown at the first logon stops the worker. A machine that is not off after two
   hours is discarded.
5. **Clients.** `vm create` takes `--iso` and `--password-stdin`; `vm_create` takes `installation_media` and
   `password`. The machine is used through its screen, keyboard and pointer, over its network, and through the
   guest agent that the answer file installs ([ADR-0028](0028-windows-guest-agent.md)).

## Consequences

- A user with Microsoft's ISO image gets Windows 11 Pro installed in about 20 minutes, not activated, shut down,
  with the account they named, which the first start logs in.
- The key for the loader depends on the firmware's console text and on timing, which a firmware of OSMates' own
  could replace with a boot option for the loader that does not ask.
- EDK2's ramfb driver offers 640x480, 800x600 and 1024x768, so Setup and Windows before its display driver draw
  in 1024x768. Windows then draws on the virtio GPU at 1920x1200 ([ADR-0030](0030-virtio-gpu.md)).
- macOS asks the user before the daemon reads an image in Downloads, Documents or the Desktop.
- Only US English and Windows 11 Pro for now; both are single values in `WindowsAnswerFile`.

## Amendments

- Points 2 and 3 are amended by [ADR-0042](0042-virtio-net.md): the network is a virtio-net device with
  virtio-win's NetKVM, which the first logon installs.
- Point 3 is amended by [ADR-0043](0043-shared-folders.md): the first logon installs `viofs`, WinFsp and the
  shares' service too, and turns hibernation off.
- Points 1, 4 and 5 and the consequence on Downloads are amended by
  [ADR-0047](0047-library-window-and-machine-creator.md): the ISO is handed to `osmatesd` as a descriptor, and
  a creation is recorded and resumes.
- Point 3 is amended by [ADR-0050](0050-hypervisor-battery.md): the first logon sets the critical battery
  action on battery to Do Nothing.
- Points 3 and 4 are amended by [ADR-0051](0051-firmware-trust-setup-and-tpm-state.md): the first logon asks
  Windows for its Secure Boot servicing, and the answer disc, in the first drive with the media's boot files,
  boots Setup without a key.
- Point 3 is amended by [ADR-0060](0060-stops-wait-for-windows-servicing.md): the first logon sets
  `bootstatuspolicy DisplayBootFailures` and no longer turns Windows RE off.
- Point 4 is amended by [ADR-0063](0063-creation-workers-end-with-creation.md): the bundle joins the
  library once the install worker has exited.
- Point 3 is amended by [ADR-0065](0065-windows-clock-keeps-local-time.md): the answer file sets the time zone
  in specialize too.
- Point 4 is amended by [ADR-0072](0072-guest-side-faults.md): only the guest's own shutdown ends Setup, and a
  stop someone asks for fails the creation.
- Point 3 and the consequence "Only US English and Windows 11 Pro for now" are amended by
  [ADR-0115](0115-windows-installation-media-and-regional-settings.md):
  the ISO is read before its copy, and Windows installs the edition, language, region, keyboards and time zone
  chosen, from the ISO and the Mac.
- Point 3 is amended on 2026-11-11: after the boot manager and power settings the first logon runs
  `Set-LocalUser -Name <account> -PasswordNeverExpires $true`, since Setup's `LocalAccount` has no setting for
  the password's age and Windows' default maximum is 42 days; `first-desktop` reads `PasswordExpires` empty. The
  shutdown at the end runs only once every step passed ([ADR-0072](0072-guest-side-faults.md)).
- Point 2 is amended by [ADR-0235](0235-machine-names-and-host-names.md) on 2026-12-05: the computer name is the host name in capitals, at most 15
  characters and not only digits; the name is free text.
