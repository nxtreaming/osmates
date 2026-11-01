# ADR-0051: A Windows machine trusts and revokes what a current PC does, and keeps its TPM's state whole

- Status: accepted. Supersedes point 2 of [ADR-0025](0025-secure-boot-keys.md) on the platform key, dbx and the
  Option ROM CA, the platform key of its point 4 and its consequence on dbx, and amends its point 3 with the two
  certificates below. Amends point 3 of [ADR-0024](0024-windows-machines.md) with the first logon's Secure Boot
  servicing, point 2 of [ADR-0022](0022-hypervisor-tpm.md) and its consequence on the physical presence interface,
  points 1 and 3 of [ADR-0029](0029-hypervisor-snapshots.md) on the TPM, the consequence of
  [ADR-0046](0046-hypervisor-disk-io.md) on the TPM's state, which joins its holds, point 13 of
  [ADR-0048](0048-the-machine-window.md), whose host reasons it joins above the person's pause, and its point 16 on
  when a stopped window goes. Supersedes the key of point 4 of ADR-0024 and amends its point 3: the answer disc boots
  Setup without one. Roadmap WE-11, WE-12, WE-13, and the physical presence part of FX-05. Part 2 of
  [ADR-0064](0064-hypervisor-memory-and-suspend.md) saves and restores point 8's physical presence interface with a
  snapshot's memory.
  Point 3 is amended by [ADR-0104](0104-a-failure-says-what-to-do-once-and-every-surface-renders-it.md): a Setup the
  firmware cannot start is a wrong installation file, which the creation discards to wait for another.
  - Its store is amended by [ADR-0117](0117-a-windows-machine-from-another-app-keeps-its-system-uuid.md): an imported
    machine's variables hold Boot0000 Windows Boot Manager first in BootOrder.
- Date: 2026-10-13
- Evidence: `FirmwareVariableStoreTests` (`startsWindowsSetupOnce`), `WindowsAnswerFileTests`
  (`readsWhetherTheFirmwareStartedSetup`), `FileMachineStoreTests` (`revertsTheTPMStateWhole`,
  `stagesAWindowsMachineAndKeepsSetupsDiscsOutOfTheLibrary`, `refusesMediaWithoutTheLoaderThatAsksForNoKey`),
  `MachineLibraryTests`, `VirtualMachineSupervisorTests` (`installsWindowsWithoutAKeyBeforeTheMachineJoinsTheLibrary`,
  `failsAWindowsCreationWhoseFirmwareCannotLoadSetup`, `failsAWindowsCreationWhoseSetupLoaderReturns`,
  `keepsAWindowsCreationWhoseFirmwareNeverStartsSetup`),
  `TPMStateFileTests`, `TPMTests` (`refusesADamagedState`, `refusesADamagedStateAtAReset`,
  `refusesAStateLibtpmsCannotLoad`, `refusesAStateItCannotRead`, `failsToStartWhenItCannotSaveANewState`,
  `removesAnUnfinishedSave`, `holdsWhileTheStateCannotBeSaved`, `stopsWaitingWhenStopped`), `TPMInterfaceTests`,
  `PhysicalPresenceTests`, `ACPITablesTests` (the PPI's AML is the bytes ACPICA's `iasl` 20260930 compiles with `-on`
  from QEMU's ASL with this machine's addresses), `MachineHoldsTests` (`holdsAFailedTPMSaveForRoomOrForItsOwnReason`),
  `VirtualMachineStateTests`, `LibraryModelTests`, `MachineWindowModelTests` (`isReplacedByAStartElsewhereThatFails`,
  `isReplacedWhenTheMachineIsDeleted`, `staysAfterItsOwnStartFails`); the opt-in
  `IntegrationTests.HypervisorEngine.bootsLinuxWithSecureBootAndATPM` (Debian reads PPI version 1.3, a read-only state
  folder holds the machine at Linux's TPM2_Shutdown until the stop turns it off with the cause and the file unchanged,
  and a state file changed by one byte stops the next start) and `IntegrationTests.Windows` (the installation's first
  boot `Boot0080` "Windows Setup" and the ISO's SHA-256 unchanged, the store, Secure Boot, the servicing's `Updated`,
  `AvailableUpdates` down to 0x4000 and event 1808, the TPM ready without event 15, Device security's "Secure boot is
  on" and its screenshot as an attachment; `checksBitLocker`: BitLocker on with the TPM's
  protector on PCR 7 and 11 bound to Secure Boot and TCG logs in `C:\Windows\Logs\MeasuredBoot`, and the drive
  unlocking by itself at a restart, after a snapshot's revert and after the bundle moved out of the library), compiled
  here and run in the integration stage. On 2026-10-13 with this build:
  - A clone of windev (Windows 11 Pro 24H2, 26100.9457): with main's engine tpm.sys logged event 15 six to eight
    times at each of the two boots counted, `Get-Tpm` failed with 0x80284001 and `tpmtool` showed no PPI version.
    This build refused its state, "it does not begin with OSMates' header", until a script wrapped it once; it then
    booted with no event 15, `Get-Tpm` ready with `PpiVersion` 1.3, and the same endorsement key hash as before. A
    snapshot of it running and the revert booted it again.
  - The clone's store set to a PC of 2011 with this PK: KEK CA 2011 alone, and in db PCA 2011, UEFI CA 2011 and
    Windows UEFI CA 2023, which its boot manager, already moved to 2023 by Windows, needs. With `AvailableUpdates`
    0x5944 its task logged 1044, 1045, 1043 ("Secure Boot KEK update applied successfully") and 1808 within 18
    seconds; the store then had KEK 2K CA 2023 and the five db certificates, all owned by Microsoft's GUID.
  - BitLocker on the clone with the TPM: PCR profile 7 and 11, `tpmtool` reporting PCR7 binding `Bound`, a TCG log of
    each boot in `C:\Windows\Logs\MeasuredBoot` that Windows' health check found matching the PCRs. The drive unlocked
    by itself after a restart, after Windows' KEK and db update (BitLocker event 793, resealed), after a snapshot's
    revert, and after the bundle moved out of the library and started from a spec there. A store rewritten on the host
    with the same certificates in OSMates' order asked for the recovery key, "Secure Boot policy has unexpectedly
    changed"; with `Suspend-BitLocker -RebootCount 1` first it booted, and unlocked by itself at the next restart.
  - Debian 13 through shim with the new store: Secure Boot on, `ppi/version` 1.3, the transition action a reboot, a
    TCG log of 42,512 bytes. One byte changed in its state file stopped the next start, "its state does not have the
    SHA-256 its header names". With the state's folder read-only, Linux's TPM2_Shutdown at the power off held the
    machine, "the TPM cannot save its state to …: Permission denied", the stop turned it off, and the file kept the
    last state saved.
  - The 26300 ISO of September 2026 on a machine whose `Boot0080` named each of its loaders by path, without input
    (point 3).

  On 2026-10-14:
  - `IntegrationTests.Windows` from the 26300 ISO passed every check but the servicing's, which read event 1808
    before Windows logged it. A new machine's store already has every certificate, so `UEFICA2023Status` reads
    `Updated` before the task has run. A clone of windev with this store, its System log cleared and
    `AvailableUpdates` 0x5944, read 0x5944, `Updated` and no 1808 once its agent answered after a restart, and 0x4000
    and 1808 four seconds later, nine seconds after the boot. The check now waits for both, and with it the suite
    passed whole in 2800 seconds, Setup still started with Return then: the store, Secure Boot, the servicing, the TPM
    without event 15, `checksBitLocker`, and Device security's "Secure boot is on" with its green check in
    `it-win-4967b4-device-security.png`.
  - `Boot0080` naming `\bootmgfw.efi`, Windows Boot Manager at the UDF volume's root, returned `Invalid Parameter`
    (point 3).
  - Two starts of a windev clone whose TPM state had no header each left a worker with its window, and deleting the
    clone closed neither. With this build the second start closed the first window, and the deletion the second
    (point 10).
  - Setup without a key (point 3). A machine from a spec, with no input sent: its answer disc, 643 MiB of the 26300
    ISO's boot files and `efisys_noprompt.bin` in the first drive and the ISO in the second, and the store this build
    writes. The console had `BdsDxe: starting Boot0080 "Windows Setup" from PciRoot(0x0)/Pci(0x1,0x0)/USB(0x3,0x0)`
    as its first boot, Setup showed "Installing Windows 11" at 5% 20 seconds after the start and 57% after 8
    minutes, with 12 GB written to the machine's disk from the ISO's `install.wim`. Then `vm create` with this build:
    the answer disc of 647 MiB, the same console, Setup at 11% within a minute, the ISO's volume detached; the
    creation was deleted there. The ISO's SHA-256 was the same before and after. A store whose `Boot0080` names an
    empty port gave `BdsDxe: failed to load Boot0080 "Windows Setup" from PciRoot(0x0)/Pci(0x1,0x0)/USB(0x3,0x0): Not
    Found`, the line the supervisor fails the creation on.
  - `IntegrationTests.Windows` from the 26300 ISO with the final build: the installation's first boot was
    `Boot0080` "Windows Setup" 10 seconds after the start with no key sent, the answer disc 678,596,608 bytes, the
    ISO's volume detached and its SHA-256 unchanged; the second and third boots started Windows Boot Manager. The
    suite stopped later in FX-18's `stopsWithTheDisplayOff`, because the guest held Left Windows down while the
    machine's window was on the owner's screen. On the machine it kept: the store of point 1, `Updated`, 0x4000 and
    1808, the TPM ready with PPI 1.3 and no event 15, and BitLocker on PCR 7 and 11 unlocking by itself after a
    restart, a snapshot's revert and the bundle's move.

## Context

Secure Boot. [ADR-0025](0025-secure-boot-keys.md) gives each Windows machine a platform key of its own whose private
key is dropped, Microsoft's KEK and db certificates of 2011 and 2023 without the Option ROM CA, and the dbx of
Debian's store, which is one placeholder hash.

- Windows changes KEK only with an update the PK signed. It looks the update up by the PK's thumbprint among those
  OEMs signed and gave Microsoft, and logs event 1803 when there is none. Nobody can sign one for a dropped key, so
  Windows can never roll such a machine's KEK.
- Microsoft offers OEMs a PK it keeps in its HSMs, the Windows OEM Devices PK, and calls it the preferred PK for the
  Windows ecosystem. The KEK update signed with it is in `microsoft/secureboot_objects` since 2025-12-16.
- For a device that runs Linux or option ROMs, Microsoft's key guidance lists KEK 2K CA 2023 in KEK; Windows UEFI CA
  2023, Microsoft UEFI CA 2023, Microsoft Corporation UEFI CA 2011 and Microsoft Option ROM UEFI CA 2023 in db; and
  the latest dbx.
- Microsoft's templates for firmware, `LegacyFirmwareDefaults` among them, whose PK, KEK and db are the ones of point
  1, give arm64 a dbx of one list of 26 image hashes, built as each template's `Firmware/DefaultDbx.bin` or
  `Firmware/DBX.bin`. The payloads Windows applies, signed with KEK 2011 and with KEK 2023, carry 22 of them, and
  windev's Windows appended exactly those 22 to the placeholder itself. The other four are marked optional: they
  revoke four boot managers of Windows 10 1507 that PCA 2011 signed, which Windows' servicing does not add and a
  revocation of PCA 2011 would cover. No template's dbx has the Windows Production PCA 2011 certificate or the boot
  managers' SVNs, which refuse media that PCA 2011 signed.
- Windows reports its certificate servicing in `UEFICA2023Status`, in events 1036 to 1808 and in the Secure Boot
  section of Windows Security. Its task runs at startup and every 12 hours and does what `AvailableUpdates` asks;
  0x5944, the value Microsoft gives for IT-managed devices, asks for all of it. Without it windev logged event 1801,
  "Updated Secure Boot certificates are available on this device but have not yet been applied", at every run, with
  the confidence "No Data Observed - Action Required".
- Microsoft's KEK CA 2011 and UEFI CA 2011 expired in June 2026, and the Windows Production PCA 2011 expires on
  2026-10-19. Firmware does not check expiry, and media whose loaders PCA 2011 signed are still in use: those of the
  26300 ISO are.

Setup. Microsoft's media boots through `cdboot.efi` in its El Torito image, which waits five seconds for a key, so
the supervisor pressed Return once the firmware's console said it started the disc
([ADR-0024](0024-windows-machines.md)). The UDF volume of the 26300 ISO also has
`efi\microsoft\boot\cdboot_noprompt.efi` and `efisys_noprompt.bin`, the El Torito image whose `bootaa64.efi` is that
loader, which Microsoft's `oscdimg` takes instead of `efisys.bin` to master media that asks for no key, and Windows
Boot Manager as `efi\boot\bootaa64.efi` and `bootmgfw.efi` at its root. `cdboot` loads `bootmgr.efi` from the disc
its El Torito image is on, which reads the BCD and Windows PE's RAM disk, `sources\boot.wim` with `boot\boot.sdi`,
from there. EDK2's ArmVirtQemu reads the UDF volume beside the El Torito image, as a child of the disc with a vendor
media node whose blocks begin at the volume's main descriptor sequence. It boots `BootNext` once, boots an option
whose path ends at a removable drive from `\EFI\BOOT\BOOTAA64.EFI` on each file system the drive holds, and tries an
option whose path is only a file name on every file system in turn, the El Torito image's before the UDF volume's.
`hdiutil makehybrid` writes an El Torito image for any platform, without emulation, into the ISO 9660 discs OSMates
already writes.

TPM. libtpms hands its whole permanent state, about 6 KB on windev, to a callback after each command that changed its
NV.

- `TPM` wrote a copy with `fsync`, which leaves data in the drive's cache, and swapped it in with
  `FileManager.replaceItemAt`.
- libtpms's blob has magic numbers and versions and no digest. A state libtpms cannot load started a TPM in failure
  mode, and a platform reset ignored that.
- A save that fails puts libtpms in failure mode for the rest of the run, and nothing said so.
- A snapshot cloned the state folder once the vCPUs were held, but commands run on the TPM's own queue, so one sent
  just before could still be saving. A revert deleted the folder before copying the snapshot's, and a machine without
  a state starts with a new TPM.
- Windows 11 on Arm logs event 15 of tpm.sys at boot when the TPM's ACPI device has no physical presence interface,
  and `Get-Tpm` fails. QEMU's virt machine added one in April 2026: a 1 KiB region after the FIFO's registers and the
  `_DSM` methods of the TCG PPI 1.3 and of the TCG Platform Reset Attack Mitigation (MOR) that `tpm_build_ppi_acpi`
  builds. On Arm it publishes no `etc/tpm/config`, so EDK2 runs no PPI request, and its reset of the TIS device leaves
  memory alone for MOR, which only QEMU's PC machines clear.
- The TPM has no endorsement key certificate, so Windows' pre-attestation check logs events 1040 and 1041, "Cannot be
  attested", at every boot. Attestation services accept a certificate only from a TPM maker whose root Microsoft
  publishes.

BitLocker on Windows seals its key to PCR 7 and 11 when PCR 7 can be bound, as on these machines: PCR 7 holds what
Secure Boot trusts, PK, KEK, db and dbx byte for byte, and not the firmware's code.

## Decision

1. **Keys.** A new Windows machine's store holds these, each list owned by Microsoft's GUID as in Microsoft's
   templates, with the creation time:
   - PK: the Windows OEM Devices PK. OSMates holds no Secure Boot private key.
   - KEK: Microsoft Corporation KEK CA 2011 and KEK 2K CA 2023. The 2011 one stays for Windows builds that sign db
     and dbx updates with it alone.
   - db: Windows Production PCA 2011, Microsoft Corporation UEFI CA 2011, Windows UEFI CA 2023, Microsoft UEFI CA 2023
     and Microsoft Option ROM UEFI CA 2023. PCA 2011 stays for media it signed.
   - dbx: the 26 arm64 hashes of Microsoft's firmware defaults, the `aarch64` images of
     `PreSignedObjects/DBX/dbx_info_msft_latest.json` in `microsoft/secureboot_objects` at commit `106458910883`, in
     place of the placeholder: the 22 Windows applies and the four optional ones, as on a PC flashed from Microsoft's
     templates. Neither the PCA 2011 certificate nor an SVN, as in the templates.

   | Certificate | SHA-256 |
   | --- | --- |
   | Windows OEM Devices PK | `2f569e8edaf9657dc4951c29598725255c7f821472db71374211fe44d082546f` |
   | Microsoft Option ROM UEFI CA 2023 | `e5be3e64c6e66a281457ecdece0d6d0787577aad2a3a0144262c10c14ba8d8f1` |

   The dbx's signature list has the SHA-256 `329f9ec34a8ae3c9e7eddaeba82a84f598c44853790394314dd88b563c667e1a`, that
   of the templates' firmware dbx in `edk2-aarch64-secureboot-binaries` of release v1.7.0.
   The repository's BSD-2-Clause-Patent license is in `ThirdParty/secureboot_objects`. OSMates writes these only into a
   new machine's store, never into one that has run.
2. **Servicing.** The answer file's first logon sets `AvailableUpdates` to 0x5944, right before the shutdown. Windows
   adds what it lacks and installs its boot manager that Windows UEFI CA 2023 signed, and reports the update done, as on
   a PC that ships with it. A machine made before this keeps its store.
3. **Setup.** The answer disc boots Setup as media mastered from the image's files without the key would, and Setup
   installs from the ISO, which stays as Microsoft made it. Nothing is sent to the machine during an installation.
   - The disc gets the media's `bootmgr.efi`, `efi`, `boot` and `sources/boot.wim`, which the store copies from the
     staged ISO through the volume macOS mounts read-only and out of the Finder (`diskutil image attach --readOnly
     --nobrowse`), detached once copied. Only folders and regular files are copied. `hdiutil makehybrid` makes
     `efi/microsoft/boot/efisys_noprompt.bin` the disc's El Torito image: platform 0xEF, no emulation, as many
     512-byte sectors as the image has. Media without that file fails the creation before the machine starts: "the
     installation media has no efi/microsoft/boot/efisys_noprompt.bin".
   - The answer disc is in the first DVD-ROM drive and the ISO in the second. The store gets `Boot0080` "Windows
     Setup", active, whose path is that drive, `PciRoot(0x0)/Pci(0x1,0x0)/USB(0x3,0x0)`, and `BootNext` 0x0080. EDK2
     boots the disc's El Torito image as it boots removable media, `cdboot_noprompt.efi` starts the disc's boot
     manager, and Windows PE's Setup takes `install.wim` from the ISO. Later boots follow the boot order Setup writes.
   - The supervisor reads the firmware's console: `BdsDxe: starting Boot0080 "Windows Setup"` within 60 seconds, or
     the creation fails. A console that says the firmware failed to load or start that option, before or after it
     started it, fails the creation at once with EDK2's status, kept only when it is at most 40 letters and spaces:
     "The firmware could not start Windows Setup (Not Found). It needs Microsoft's ISO image of Windows 11 for Arm."
   - The ISO's own loaders do not start without a key from the disc. With `Boot0080` naming
     `\efi\microsoft\boot\cdboot_noprompt.efi`, EDK2 loaded it from the UDF volume and started it, and it returned
     `Not Found`. `\efi\microsoft\boot\cdboot.efi` there asked for a key and then returned `Not Found`. Windows Boot
     Manager, `\bootmgfw.efi`, returned `Invalid Parameter` at once. A `Boot0080` of `\efi\boot\bootaa64.efi`
     starts the El Torito image's file of that name, which is `cdboot.efi`: it asked "Press any key to boot from CD or
     DVD" and returned `Time out`.
4. **State file.** Each TPM state file is a 48-byte header, `OSMTPM`, a zero byte, version 1, the length of libtpms's
   blob and the blob's SHA-256, then the blob. It is written to `<name>.new` with mode 0600, flushed with
   `F_FULLFSYNC`, renamed over the old one, and its folder is flushed with `F_FULLFSYNC`. A volume without
   `F_FULLFSYNC` gets `fsync`. A `.new` left by a crash is removed at the next start.
5. **Checks.** At the machine's start, before any VM exists, and at each platform reset, before libtpms starts, the
   engine checks the header, the length and the SHA-256, then has libtpms load the blob with `TPMLIB_ValidateState`.
   If one fails, the machine does not start, or stops at the reset, and its failed state names the file, what is wrong
   with it and the two ways out: revert to a snapshot, or move the `tpm` folder out of the bundle to start with a new
   TPM, which loses the keys the guest keeps in it. A missing state still means a new TPM.
6. **Failed saves.** A state that cannot be saved while the machine runs holds it as a full disk does
   ([ADR-0046](0046-hypervisor-disk-io.md)): `paused`, retried every 2 seconds and resumed once saved, with the guest's
   time standing still. The reason is the full volume's for ENOSPC and EDQUOT, and otherwise `tpmStateUnsaved`, which
   names the file and the error. libtpms never sees a failed save while the machine runs. Stopping ends the wait, and
   the TPM keeps the last state it saved. A save that fails while the machine starts fails the start.
7. **Snapshots and reverts.** A snapshot waits for the TPM's command in flight once the vCPUs are held, and is refused
   while a save waits. A revert clones the snapshot's folder beside the machine's and swaps the two with `renamex_np`
   and `RENAME_SWAP`.
8. **Physical presence.** As on QEMU's virt machine: a 1 KiB region after the FIFO registers, at `0x0C00_5000`, and in
   `TPM0` the `_DSM` methods of `tpm_build_ppi_acpi` for PPI 1.3 and MOR, with no `etc/tpm/config`. The region keeps
   its bytes across platform resets. Every PPI operation reads as not implemented, since the firmware runs none. MOR's
   byte is kept for the OS and clears nothing. `TPM0` keeps `_UID` 0, so that Windows sees the device it knew.
9. **Endorsement key certificate.** None. One that OSMates signed would be trusted by no attestation service.
10. **A refused start's window.** A start that the TPM's check refuses fails in its worker once the window is on
    screen, so the window stays with why and Start, as after a stop ([ADR-0048](0048-the-machine-window.md) point 16).
    A stopped window goes once another worker has the machine and its start there has ended, running, paused, stopped
    or failed, since that worker shows its own window; and once the machine is deleted. A Start from the window that
    fails keeps it, with the alert that says why.

## Consequences

- New Windows machines start as a PC sold in 2026 does: Windows can roll their KEK, db and dbx. Microsoft can now
  change their KEK, as it could already change db and dbx.
- Media signed by PCA 2011 and by Windows UEFI CA 2023 both boot. A boot manager on the 26-hash list does not.
- OSMates carries Microsoft's dbx as of the commit above. Windows applies later revocations itself, and a release
  brings the list up to date for new machines.
- db takes 7636 bytes of EDK2's 10 KiB limit for an authenticated variable; one more certificate fits.
- BitLocker with the TPM keeps unlocking through Windows' own changes of the keys, reverts and moves. A change of PK,
  KEK, db or dbx written from the host asks for the recovery key unless BitLocker is suspended first, which is why
  OSMates does not touch the store of a machine that has run.
- OSMates never changes the firmware of a machine that exists: each bundle keeps the `firmware.fd` it was made with,
  a clone copies it, and a newer EDK2 in the cache reaches only new machines. A way to update an existing machine's
  firmware would have to suspend BitLocker through the agent first, as a change of keys does.
- Installing Windows depends on no key and no timing (WE-13). The answer disc takes about 650 MiB more until the
  machine joins the library, and staging copies them from the ISO, a few seconds. FX-10, Setup stopping at the third
  boot's "Start boot option", has another cause: no key was sent then, and `BootNext` changes the first boot only.
- The answer disc's boot option names the engine's first optical drive, so a device added to the engine's USB ports
  before the discs moves it, and the option with it.
- A TPM state that changed outside OSMates stops the machine with a clear error, where it started a TPM in failure
  mode. Each save costs two `F_FULLFSYNC`. OSMates reads no state written before the header: a machine made before
  this fails to start until its state is wrapped once by hand, as windev's must be.
- Windows logs no event 15 of tpm.sys and `Get-Tpm` answers. It still logs events 1040 and 1041 at every boot, since
  the TPM has no endorsement key certificate. Clearing the TPM through PPI stays unavailable, as on QEMU's virt
  machine.
- The TPM still has no interrupt (FX-05).
