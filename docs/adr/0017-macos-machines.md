# ADR-0017: macOS machines are installed from Apple's restore images and provisioned on first boot

- Status: accepted. Points 1 and 2 are amended by [ADR-0047](0047-library-window-and-machine-creator.md): an IPSW is
  handed to `osmatesd` as a descriptor and installed from its copy in the staging bundle. Point 4 is amended by
  [ADR-0048](0048-the-machine-window.md): a new machine's Mac display is 2880 x 1800 at scale 2, 160 pixels per inch,
  and its window can make it for the screen it is on. Point 2 is amended by
  [ADR-0063](0063-a-creations-worker-ends-with-its-creation.md): the bundle joins the library once the install worker
  has exited. Point 1 is amended by [ADR-0068](0068-the-newest-restore-image-is-looked-up-in-a-process-of-its-own.md):
  `osmatesd` looks the newest restore image up in a process of its own. Point 5 is amended by
  [ADR-0080](0080-a-new-macos-machine-installs-its-guest-agent-in-its-creation.md): for macOS 27 or later the
  creation's set-up boot makes the account, a password is required, and Remote Login is on only when asked.
  Its consequence on two macOS machines is amended by
  [ADR-0104](0104-a-failure-says-what-to-do-once-and-every-surface-renders-it.md): a third is refused with the names
  of the two that run, or waits in osmatesd's line. Point 3 is amended by
  [ADR-0132](0132-a-macos-machine-starts-only-where-its-hardware-model-runs-and-says-when-icloud-may-ask-again.md):
  `config.json` records the restore image's version and the Mac's macOS at the installation.
  Point 5 holds per
  [ADR-0125](0125-a-new-macos-machine-takes-its-language-region-time-zone-and-keyboard-in-its-set-up.md):
  the account is named after the Mac's user, and the set-up also sets the language, region, time zone and keyboard.
- Date: 2026-10-07
- Evidence: `IntegrationTests.MacOS` (opt-in), `MachineLibraryTests`, `VirtualMachineSupervisorTests`; spike S1 and
  S4 for display, input and snapshots of macOS guests

## Context

Phase 2 adds macOS guests. Virtualization documents one way to make them, which Apple's sample "Installing macOS on
a virtual machine" follows:

1. `VZMacOSRestoreImage.latestSupported` names the newest restore image for the host, on Apple's network.
   `VZMacOSRestoreImage.image(from:)` loads a local one. Both need the `com.apple.security.virtualization`
   entitlement.
2. The image's `mostFeaturefulSupportedConfiguration` gives the hardware model, which the auxiliary storage is
   created for. Each machine has its own machine identifier and auxiliary storage. All three are kept: the guest
   uses the auxiliary storage from the installation on every later boot.
3. `VZMacOSInstaller` installs from a file URL into a machine on the machine's queue.
4. On macOS 27 hosts and guests, `VZMacGuestProvisioningOptions` creates an account on the first boot after the
   installation, logs it in, and can turn Remote Login on. macOS reads them on that boot only.

Apple's license does not allow redistributing restore images, and Apple publishes no checksum for them.

## Decision

1. **Image.** `macos` names the newest restore image this Mac runs. `osmates vm create --ipsw` installs a given
   file instead. The daemon downloads a network image over HTTPS from the URL Virtualization gives, into the image
   cache (`macos-<build>/restore.ipsw`), and resumes a broken download. The installer checks the image.
2. **Installation at creation.** Creating a macOS machine stages its bundle (configuration and an empty sparse
   disk, 64 GiB by default), then starts a worker with the install spec: the macOS boot with the restore image set,
   and no network. The worker writes the hardware model, creates the auxiliary storage and the machine identifier
   in the bundle, runs `VZMacOSInstaller`, reports its progress as the starting state's detail, and stops. The
   bundle joins the library only when the installation succeeds; otherwise it is deleted. The name stays reserved
   meanwhile.
3. **Bundle.** `config.json` records the operating system. A macOS bundle has `hardware-model.bin`,
   `machine-identifier.bin`, `auxiliary-storage.bin` and `disk.img`, and no seed or serial log.
4. **Devices.** `VZMacPlatformConfiguration` and `VZMacOSBootLoader`, a Mac graphics device at 80 pixels per inch
   (1920 x 1200 by default), the Mac keyboard and trackpad, a virtio network device on NAT, the disk with host
   caching and full synchronisation, entropy, and the socket device.
5. **Provisioning.** With a password at creation, the first boot creates the account named after the host user,
   which logs in automatically, with Remote Login when asked. The password stays in the user's keychain until the
   machine reports running from that boot, then it is deleted. Without one, Setup Assistant runs in the machine's
   window; OSMates does not automate it.
6. **Snapshots.** A snapshot copies the auxiliary storage with the disk (ADR-0013).
7. **Agent.** Superseded by [ADR-0019](0019-macos-guest-agent.md): the agent comes as an installer package on a
   shared folder.

## Consequences

- `osmates vm create mac --image macos` gives a machine that boots to a logged-in desktop, which agents drive with
  `screen_capture` and `input_actions`.
- `vm create` for macOS takes as long as the download and the installation, about 7 minutes for the installation
  on this Mac; the CLI prints the progress.
- Virtualization runs at most two macOS machines at once.
- The guest agent needs one installation in the guest (ADR-0019).
