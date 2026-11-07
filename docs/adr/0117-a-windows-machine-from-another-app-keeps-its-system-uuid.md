# ADR-0117: A Windows machine from another Mac app comes in by its disk and keeps its system UUID

- Status: proposed. Roadmap WG-11. Accepted once `IntegrationTests.WindowsImport` passes in a group run on main on
  clones of the Windows suite's base from which the virtio drivers and the agent were removed, and the host
  cross-check against `qemu-img convert -O raw` matches. Amends:
  - the consequence of [ADR-0039](0039-hypervisor-smbios.md) that left a machine made elsewhere to this ADR: an
    imported machine's identifier, and so its system UUID, is the one Windows saw before;
  - point 11 of [ADR-0047](0047-library-window-and-machine-creator.md): a client hands a machine's folder as a list of
    entries and descriptors with the file the person chose; the creator gets Windows from Another App… and File gets
    Import Machine…;
  - points 3 and 6 of [ADR-0122](0122-a-file-opened-with-osmates-or-dropped-on-its-library-opens-the-creator-of-its-kind.md):
    `open(_:)` also takes a machine's folder, a package or a disk file an import reads, as an `OpenedFile` of another
    app's machine, which opens the import's form; a creation waiting for such a source takes one dropped on it;
  - points 7 and 8 of [ADR-0090](0090-linux-machines-from-any-arm64-disk-image.md): `osmatesd --import-machine`
    beside `--unpack-image` and [ADR-0115](0115-a-windows-iso-is-read-before-its-copy-and-installs-the-edition-region-keyboards-and-zone-chosen.md)'s
    `--read-windows-media`, all three started through one runner, `ImageChild`, which gives a child only the
    descriptors it reads; the boot check reads long file names and finds the Windows Boot Manager and BitLocker
    volumes; a file inside the library is not a disk image to start from;
  - the store of [ADR-0051](0051-firmware-trust-setup-and-tpm-state.md): an imported machine's variables hold a
    Windows Boot Manager option;
  - point 13 of [ADR-0093](0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md): the first-run
    tools are a macOS machine's share or an imported Windows machine's disc, and the last run is the run that just
    ended, a resumed or reverted one included;
  - point 7 of [ADR-0103](0103-every-parser-of-untrusted-bytes-has-a-fuzz-target.md): targets `vmdk`,
    `expanding-disk` and `machine-bundle` in `ImagesFuzzTests`, and `efi-boot-check` in `DomainFuzzTests`;
  - [ADR-0104](0104-a-failure-says-what-to-do-once-and-every-surface-renders-it.md): `ImportProblem`'s explanations,
    and `InstallationFileKind.machine`, which a resume names;
  - [ADR-0056](0056-ssh.md): a block's `User` line is left out while the account's name is not one plain token, as an
    import's is until its agent names it;
  - [ADR-0110](0110-osmatesd-decides-what-the-person-is-told-and-only-the-app-tells-them.md): a ready notice carries
    how the machine came, and an import's says its disk was converted;
  - point 1 of [ADR-0036](0036-mcp-surface.md): `vm_import`;
  - [ADR-0102](0102-what-a-guest-made-reaches-agents-marked-bounded-and-apart.md): the `tools/list` sizes and digests
    in its evidence are those after this ADR;
  - [ADR-0114](0114-windows-drivers-change-after-a-snapshot-and-the-firmware-framebuffer-is-the-way-back.md): an
    imported machine has no driver record, so its first start takes the snapshot and the pass, and a pass that
    installs the display driver on it sets the display once.
  Point 16 is amended by
  [ADR-0130](0130-the-api-is-versioned-with-osmates-and-its-json-schemas-are-published.md): `vm import --check --json`
  prints `ImportSurvey` as the command's declared alternative, `vm_import`'s check gives it as structured content, and
  `--preparation-disc` takes no `--json`.
  Points 1, 3, 6, 16 and 18 are amended by
  [ADR-0147](0147-linux-and-macos-machines-from-other-apps-come-in-by-their-disks-and-disks-go-out-as-raw-or-qcow2.md)
  on 2026-11-03: an import is a Windows, Linux or macOS machine, told by its boot disk or, for an ASIF disk, by its
  settings; the settings also give a Linux machine's MAC address, a macOS machine's platform files and the other disks,
  which come along as `disk-2.img` and on; a disk another process locks is still open, a `*.vzvmsave` or `Data/vmstate`
  is suspended, and layers beside a disk are refused; `notWindows`, `x64Windows` and `severalWindowsDisks` become
  `nothingStarts`, `x86System` and `severalSystemDisks`. The OSMATES disc also holds Linux's agent, so
  `WindowsAgentDisc` and `WindowsAgentDiscTests` are now `AgentDisc` and `AgentDiscTests`.
  Point 15 is amended by [ADR-0152](0152-a-disc-goes-in-and-out-while-the-machine-runs.md) (2026-11-04): on the engine
  the OSMATES disc is in a second DVD drive of the spec, required, after the person's, exactly when the flag is on, and
  no command of the person's changes it; on Virtualization.framework it stays a read-only disk.
  Point 5 is amended by roadmap QA-10 (2026-11-04): swift-subprocess 1.0.2 was tried and dropped before `ImageChild`
  was ported. With the package and `LogShow`'s port alone, OSMates, osmatesd, osmates and OSMatesWorker, stripped, grew
  from 90,217,944 to 91,658,488 bytes in an unsigned Release build of `9634f390`, each by 350,592 to 370,256 bytes
  (osmatesd by 370,256). That is more than the 31,791 bytes osmatesd's link map gives `ImageChild`, `ExitWaiter`,
  `PipeDrain`, `RunningTool`, `ASIFImage` and `ImageUnpacker`'s `runHere` and `answer`, the most a port of
  `ImageChild` and `ASIFImage` could win back, so build times were not taken. `ImageChild` keeps posix_spawn. A later
  port keeps the manifest's own pipe with `F_SETNOSIGPIPE`: the package's input writing ends its caller with SIGPIPE
  when a child closes standard input early (swift-subprocess #367).
  Points 1 and 13 and the ADR-0047 line above are amended by
  [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)
  (2026-11-07, roadmap UI-17 parts 4 and 7): File > Import Machine… folds into File > Open… (⌘O), whose one panel takes
  an ISO or IPSW, a disk image or another app's machine and opens the creator of its kind, and the creator's choice is
  From Another App…
  ([ADR-0147](0147-linux-and-macos-machines-from-other-apps-come-in-by-their-disks-and-disks-go-out-as-raw-or-qcow2.md)).
  The form's Save Preparation Disc… writes the OSMATES disc into a temporary replacement directory on the chosen file's
  volume (`itemReplacementDirectory`), through `StagedFile` in `OSMatesPlatform`, and moves it into place only once it
  is whole: a write that fails or is cancelled leaves the chosen file as it was, and makes none where there was none.
  `osmates vm import --preparation-disc` still opens its file with `O_TRUNC` and writes into it. Another import source
  clears both password fields. Evidence:
  `StagedFileTests` (`replacesTheChosenFileOnlyOnCommit`, `aDiscardedWriteLeavesTheChosenFile`,
  `aDiscardWithoutAFileLeavesNone`, `createsTheFileWhereNoneWas`),
  `MachineCreatorModelTests.anotherImportSourceClearsThePassword`, `LibraryCommandsUITests.testFileOpenAsksForAFile`.
- Date: 2026-10-31; amended on 2026-11-01 after review: the drop goes through ADR-0122's router, a resume's source
  must read as the same machine, the kept source moved behind a port, and the points below marked so. Amended again on
  2026-11-01: what stayed behind is kept with the machine and said after the import too (point 16), and a machine's
  files are not offered in Open With (point 1).
- Evidence:
  - Read only, on 2026-10-30, from the Windows suite's base's `disk.img` (64 GiB, 13 GiB allocated):
    - a GPT with an EFI system partition (FAT32), Microsoft's reserved partition, a basic data partition whose first
      sector has `-FVE-FS-` (BitLocker on) and a recovery partition;
    - the EFI system partition holds `\EFI\Boot\BOOTAA64.EFI` and `\EFI\Microsoft\Boot\bootmgfw.efi`, both PE images
      for machine `0xAA64`;
    - `Microsoft` is a long name over the short name `MICROS~1`.
  - qemu-img 11.1.2 on macOS 27 writes VMDK monolithicSparse, monolithicFlat, twoGbMaxExtentSparse,
    twoGbMaxExtentFlat and streamOptimized, delta disks and qcow2; `scripts/make-import-fixtures.sh` writes them from a
    patterned 2 MiB disk with the SHA-256 of what `qemu-img convert -O raw` gives back, which the readers match.
  - `UTType.types(tag:tagClass:conformingTo:)` on macOS 27 with no other virtual machine app: `.vmdk`, `.vmx`,
    `.qcow2` and `.hds` have only dynamic types, `.img` is `com.apple.disk-image-udif` and `.raw` is cameras' raw image
    types.
  - The agent's `install` with no service only copies, creates and starts. Over a service it waits for a hello. The
    agent only polls for OSMates' serial port.
  - Unit tests: `VMDKDescriptorTests`, `VMDKReaderTests`, `ExpandingImageTests`, `VMXFileTests`,
    `MachinePlistTests`, `MachineImportSurveyTests`, `ImageChildTests`, `ImportChildTests`, `WindowsBootTests`,
    `UEFIBootOptionTests`, `MachineImportTests`, `AgentDiscTests`, `GuestToolsDiscTests`,
    `VirtualMachineSupervisorBringBackTests` (`anImportGetsItsDiscAtColdStartsUntilARunWithItsAgent`,
    `aResumeAfterTheAgentAnsweredKeepsTheDiscItWasSavedWith`, `aMemorySnapshotFromBeforeTheAgentRevertsWithTheDisc`,
    `anImportsAccountIsTheFirstWindowsUserItsAgentReports`, `anImportWhoseAgentNeverAnsweredIsToldOfTheDisc`,
    `aCloneOfAnImportIsAPlainWindowsMachineWhoseAccountFills`, `anImportAgainIsNotToldOfTheDiscBeforeItRuns`),
    `VirtualMachineRunnerWindowsStopTests` (`anImportThatStopsAt0x7BBeforeItsAgentIsToldOfThePreparation`),
    `RunnerWindowsDriversTests` (`anImportsPassThatInstalledTheDisplayDriverSetsTheDisplayOnce`),
    `NoticeTests`, `ImportFixtureFilesTests`, `MachineLibraryImportTests`, `AgentGateTests`
    (`anImportAsksAboutItsFolder`, `anUnnamedImportAsksInAWholeSentence`, `aResumeSaysItResumesTheCreation`,
    `anISOThroughALinkAsksAboutItsFile`,
    `theSurveyAsksAsTheImportDoesAndTheDiscIsThePersons`), `MessageEnvelopeTests` (`carriesASourceOfDescriptors`),
    `HandedSourceTests`, `FileMachineStoreTests` (`stagesAnImportWithWindowsBootManagerFirstAndItsDisc`,
    `writesThePreparationDiscOverALongerFile`, `tellsAFileOfTheLibraryByItsRealPath`), `SSHConfigurationTests`
    (`leavesOutAUserThatIsNotOnePlainToken`), `WorkspaceSyncTests` (`windowsWithoutAnAccountPushesWithoutAnOwner`),
    `VirtualMachineToolboxImportTests` (`importsWithItsSystemUUID`, `vmInfoSaysWhereItCameFromAndWhatStayedBehind`),
    `MachineCreatorModelTests` (`aDroppedMachineOpensTheImportsForm`,
    `thePreparationNotesFollowTheSurvey`), `LibraryModelTests` (`keepsAnImportsSourceByItsCreationAndResumesFromIt`,
    `aDroppedMachineResumesAnImportAndAnISOIsRefused`, `aGoneCreationForgetsItsSource`). Fuzz targets: `vmdk`,
    `expanding-disk`, `machine-bundle`, `efi-boot-check`.
  - Written, results after the merge: `IntegrationTests.WindowsImport` on clones of the Windows suite's base without
    the virtio drivers and the agent, one of them run first under QEMU with `-uuid` (without a TPM since 2026-11-05:
    QEMU 11.1.2 under HVF refuses `tpm-tis-device`);
    `IntegrationTests.Library` (`importTakesOneIdentityAndSavesThePreparationDisc`); the host cross-check,
    `ImportCrossCheckTests` on a 4,100 MiB disk, whose split sets have three extents, which converts in the test's
    process through `MachineImportSurveyor.open` and the sparse writer; `ImportChildTests` converts the small fixtures
    through `osmatesd --import-machine`;
    `CreatorUITests.testImportsAMachineFolder`.
  - Point 5's QA-10 trial (2026-11-04, on `9634f390`, base then branch in one worktree and DerivedData): `make build
    CONFIGURATION=Release XCODEBUILD_FLAGS="CODE_SIGNING_ALLOWED=NO LD_GENERATE_MAP_FILE=YES"` before and after the
    package and `LogShow`'s port; `strip -o` copies of the four executables, summed; the bound from
    `osmatesd-LinkMap-normal-arm64.txt`, the live symbols whose mangled names contain `10ImageChild`, `10ExitWaiter`,
    `9PipeDrain`, `11RunningTool`, `9ASIFImage`, `13ImageUnpackerV7runHere` or `13ImageUnpackerV6answer`. On the branch
    `nm` found 2,666 `Subprocess` symbols in each executable (2,667 in the worker) and no `SystemPackage` symbol, the
    app's SPDX document had swift-subprocess 1.0.2 as a static link and no swift-system, and `SystemLogTests`,
    `SystemLogAuditHeadsTests`, `ComponentManifestTests` (swift-system pinned and not linked) and `SBOMBuilderTests`
    passed. `PipeDrain`, 2,931 of the bound's bytes, has stayed since roadmap FX-97 gave `TarProcess` its use.
  - Sources:
    - SMBIOS 3.9.0 (DSP0134) 7.2.1, and Microsoft's archived example of a VMX `uuid.bios` against
      `Win32_ComputerSystemProduct.UUID`;
    - Microsoft's FAT specification; UEFI 2.10 sections 3.1.3 and 10.3.5; the VMDK 5.0 technical note;
    - QEMU's `block/vmdk.c`, its reader of the expanding image, `hw/smbios/smbios.c` and its interop documents of the
      expanding image and its XML descriptor;
    - the writers' published descriptions of a machine folder's files and of encryption limited to a TPM's files;
    - Microsoft Learn's BitLocker recovery overview, `Suspend-BitLocker`, the boot failure after a change to NVMe,
      `shutdown` and slmgr; Microsoft Support's reactivation after a hardware change.

## Context

People who run Windows 11 for Arm in another Mac app want to keep that Windows: its programs, files and license.
Those apps keep a machine as a folder of files:

- **VMDK disks with a VMX file** of `key = "value"` lines.
  - A VMDK is a text descriptor and extents: hosted sparse extents of grains (`KDMV`), flat extents, or a
    stream-optimized file of compressed grains. It is one file or 2 GB pieces, and each snapshot adds a delta disk
    that names its parent.
  - The VMX key `uuid.bios` holds the system UUID as SMBIOS's raw bytes.
  - A Windows 11 machine there has a virtual TPM, which needs at least its TPM's files encrypted. The VMX file is then
    partly encrypted, with `encryption.keySafe` and `encryption.data` beside plaintext keys. The disks' data may stay
    plain. The key safe has no public format.
  - Lock folders exist while the machine runs, and a suspended machine keeps its state in files of its own.
- **A `.hdd` folder**: `DiskDescriptor.xml` names images and the snapshots that chain them.
  - The images are expanding (`WithoutFreeSpace`, `WithouFreSpacExt`) or plain. QEMU documents both formats.
  - The machine's own settings file has no public format, and its maker documents no way to read the hardware UUID.
- **A folder with `config.plist` and `Data/`**, which holds qcow2 or RAW disks, the firmware's variables and a TPM's
  state.
  - It starts QEMU with `-uuid`.
  - Saved states are kept as qcow2 snapshots, and the suspend state goes at the next start.

Windows reads `Win32_ComputerSystemProduct.UUID` from SMBIOS type 1. Microsoft does not document what activation
hashes; a changed system UUID is commonly reported to cost it. Microsoft names "a significant hardware change, such
as replacing your motherboard". The engine's system UUID is the machine's identifier
([ADR-0039](0039-hypervisor-smbios.md)).

The other app's TPM cannot move:

- Windows Hello's PIN and keys, passkeys and work or school keys live in it. With a new TPM Windows asks to set the PIN
  up again. For a Microsoft account that needs the network, and a Microsoft account set to Windows Hello sign-in only
  shows no password tile.
- BitLocker seals its key to it. Suspending BitLocker for a planned change "reseals the encryption key without
  requiring the entry of the recovery key".

Windows boots from NVMe on the engine. Microsoft documents stop 0x7B when `stornvme.sys` is not a boot-start driver
after a change of controller. The engine's network and GPU need virtio drivers, which ADR-0114's pass installs once
OSMates' agent answers. The agent needs only Windows' own USB serial driver.

## Decision

1. **What comes in.**
   - A machine folder or one disk file, from:
     - File > Import Machine…;
     - Windows from Another App… in the creator;
     - a drop on the library or the creator's first step, through ADR-0122's `open(_:)`: a folder, a package, or a
       VMX, VMDK, qcow2, IMG, RAW or `config.plist` file opens the import's form; an ISO and an IPSW still open their
       creators. Finder's Open With and the Dock do not offer OSMates for them;
     - `osmates vm import` or `vm_import`.
   - The disk must start `\EFI\Microsoft\Boot\bootmgfw.efi` for machine `0xAA64`. Windows for x64 and other systems
     are refused with what they are.
   - A file inside the library is refused, for an import and for a disk image creation: a clone goes through
     `vm clone`.
   - Linux and macOS machines from other apps, extra disks and exports are ST-05's.
2. **Formats, by content.**
   - VMDK:
     - createType monolithicSparse, monolithicFlat, twoGbMaxExtentSparse, twoGbMaxExtentFlat, streamOptimized and
       vmfs;
     - extents SPARSE (versions 1 to 3), FLAT, VMFS and ZERO;
     - plain, zeroed and deflate-compressed grains, with the grain directory in the header or at the end, where the
       footer marker's value is not checked, as QEMU does not;
     - delta chains.
   - `.hdd` folders: one Storage, expanding and plain images, the chain from TopGUID or the predefined top.
   - qcow2 through ADR-0090's reader, and RAW.
   - Refused with the reason: seSparse, vmfsSparse, raw device maps, NOACCESS extents, split `.hdd` storage,
     padding, VHD, VHDX, VDI, and ADR-0090's qcow2 refusals.
3. **Settings, read for three things only:** the identity, the processors and memory, and which disk state is
   current.
   - A partly encrypted VMX file gives only its plaintext keys, and OSMates never decrypts the rest.
   - `-uuid` among a bundle's extra arguments makes its UUID unknown.
   - Nothing else is read, and no settings file of a `.hdd` folder's machine.
4. **Handing the files.**
   - The client opens what the person chose, without following links, to depth 2. It hands every entry's relative
     path, the chosen file, and descriptors for the files the importer reads, at most 1,024. Both ends raise the open
     file limit to 8,192 first. A Finder alias or a link the person dropped is followed first, as ADR-0122's drop and
     the open panel do; none inside the folder is.
   - A chosen disk is the disk imported; the files beside it only resolve its pieces and parents.
   - The path the person approves for an agent comes from the descriptors, not from the client's words. An ISO or a
     disk image handed alone is the file its descriptor is, whatever name a link gave it.
   - A file whose size or modification time changed by the end is refused.
5. **A process of its own.**
   - `osmatesd --import-machine` is spawned with `POSIX_SPAWN_CLOEXEC_DEFAULT` and the handed descriptors from 3 up,
     moved clear of those numbers first.
   - It reads a manifest and prints one JSON line, which `osmatesd` decodes with the same bounds. A name in it is kept
     only when it is one of the entries sent, and the child's own words never reach a surface: a full volume is named
     by the parent from the folder it chose.
   - The manifest is written with `F_SETNOSIGPIPE`, so a child that ends early fails the write rather than
     `osmatesd`; both ends take a manifest of up to 32 MiB, above what the handed bounds allow. A child that cannot
     start is named in OSMates' words.
   - One runner, `ImageChild`, starts the three image children: `--unpack-image`, `--read-windows-media` and
     `--import-machine`.
6. **State.**
   - The current state is the chosen disk, else the disk the settings name, else the one leaf of the chain, which
     counts the parents a monolithic sparse file names in the descriptor it embeds. Branching snapshots without
     either are refused.
   - A lock folder, an unclean sparse extent or an expanding image in use is "still open".
   - A suspend state file is "suspended".
   - A qcow2 saved state is reported, since kept states look the same.
   - A VMDK whose descriptor carries encryption keys is read only when its data holds a valid GPT with the Windows
     Boot Manager. Otherwise it is "encrypted", as are encrypted `.hdd` images and qcow2.
7. **Bounds.** As ADR-0090's:
   - descriptors and settings files at most 64 KiB and 1 MiB;
   - at most 1,024 extents; chains at most 32 and 256 deep;
   - grain directories and block tables at most 32 MiB;
   - disks at most 2 TiB and a multiple of 512;
   - every table and grain inside its file;
   - a compressed grain checked by its marker, its zlib header, its length and its Adler-32;
   - XML in UTF-8 only, a DOCTYPE or any declaration refused, the root's name not read;
   - arithmetic reports overflow.
8. **Conversion and room.**
   - The current state is written to `disk.img` through the sparse writer: the chain's allocated ranges, zero blocks
     skipped. Nothing is cloned. A disk smaller than 4 GiB takes the machine's smallest size.
   - A source of sparse extents is checked against the space for important use first.
   - The row reads "Reading the machine" until the child writes the disk's first bytes.
   - A full volume stops the import, which resumes once the files are handed again.
   - A resume's files must read as the machine the import began with: the same disk format and size, the same EFI
     system partition by number, place and GUID, and, when the settings gave one, the same system UUID. Another
     machine is refused as such; a renamed or moved folder is not.
   - The app keeps a plain bookmark of where the source was, by its creation's identifier once the creation is
     listed, behind the `ImportSources` port. Resume hands it again without a panel while it opens and the import
     did not refuse it; else, and for a creation that refused its source, the panel asks. A creation that is gone
     forgets its bookmark.
9. **Identity.**
   - The identifier is the system UUID Windows saw: the bytes of `uuid.bios` read with their first three fields
     little-endian, the `Information.UUID` string, or a UUID the person pastes. ADR-0039 then carries it.
   - All zeros or all ones is none.
   - A UUID that is a library machine's or a creation's is refused, and so is one another import holds from its
     survey until its creation is recorded; the store refuses a staging bundle that already holds a creation.
   - New Identity gives a random one.
   - A Keychain item left under that identifier is removed first.
10. **What else.**
    - Processors and memory come from the settings within the Mac's limits; the name from the settings or the folder.
    - The clock starts in the Mac's local time.
    - Maker, product, serial, board, processor
      ([ADR-0096](0096-a-machine-on-the-engine-keeps-the-processor-it-was-made-with.md)), MAC, device serials,
      Secure Boot keys and the TPM are OSMates', new.
11. **Firmware.** Boot0000 "Windows Boot Manager", `HD(...)/File(\EFI\Microsoft\Boot\bootmgfw.efi)`, comes first,
    and `\EFI\BOOT\BOOTAA64.EFI` is the fallback. The TPM starts empty.
12. **Boot check.** It reads VFAT long names, finds the Windows Boot Manager and its partition, checks the GPT
    header's CRC, and reports basic data partitions whose first sector has `-FVE-FS-`. The Linux check is unchanged.
13. **The OSMATES disc.** One ISO holds this build's agent, `Prepare for OSMates.cmd` and `Install OSMates.cmd`.
    - Both scripts elevate themselves, told elevated by `fltmc`, which answers only an administrator whichever
      services run. They install the agent when its service is missing, and apply the first logon's machine settings.
    - Prepare then:
      - has stornvme start at boot;
      - suspends BitLocker for one start when it protects the system drive;
      - prints the system UUID and copies it;
      - waits for a key and shuts Windows down fully.
    - The person saves the disc from the form or with `osmates vm import --preparation-disc` and attaches it in the
      old app. `osmatesd` writes it into a descriptor the client opened.
14. **The first start.**
    - On a prepared machine the agent answers at the sign-in screen. ADR-0114's pass, after its snapshot, installs
      the drivers, so the network is up before anyone signs in. A pass that installed the display driver sets the
      display once at the first desktop.
    - An unprepared machine gets the same disc at each cold start until its agent has answered in the run before.
      The library and `vm info` say to run Install OSMates from it.
15. **The disc and saved states.**
    - The spec's first-run tools flag covers the disc as it covers the macOS share, and the disc is in the spec's
      disks exactly when the flag is on.
    - A suspension and a memory snapshot record it, and a resume or a revert keeps it.
    - Every launch resets the last-run flag, and the agent's answer in that run sets it.
    - The disc file is written once at the import and never changes. A clone does not carry it.
16. **Before and after.**
    - Before the import, the form, `--check` and the check of `vm_import` show, in the words `ImportSurvey` gives:
      - what was found and the identity;
      - what stays behind: the TPM with Windows Hello, passkeys and work or school keys; BitLocker's recovery key
        unless BitLocker was suspended; the firmware's settings; the other app's snapshots, saved states, other
        disks, tools and shares;
      - the preparation.
    - After it:
      - the job's result says the disk was converted, from what, whether Windows sees the same PC, and what stayed
        behind; the ready notification says the disk was converted;
      - `vm info`, `vm_info` and the library's Origin and Stays Behind say where the machine came from, whether
        Windows sees the same PC, and what stayed behind. `ImportRecord` keeps the survey's list and whether BitLocker
        was found.
    - The guide gives Microsoft's recovery key page, the PIN, the Activation troubleshooter, Smart App Control
      ([ADR-0089](0089-the-windows-agent-carries-a-version-resource-and-ships-unsigned.md)) and removing the old
      tools.
17. **Account.**
    - The Windows password is optional and kept in the Keychain for sign-in ([ADR-0034](0034-signing-in.md)).
    - The account's name is the first user the agent reports, kept only when it is a valid Windows user name, also
      for a clone made before that; ssh's configuration is written again then.
    - Until then, ssh needs a user and a workspace needs a path, which it pushes without an owner. A name that holds
      a space or a quote is no `User` line in ssh's configuration, which would refuse the whole file.
    - An agent asked about an import without a name is told it is imported as a new machine; a resume says it
      resumes the creation.
18. **Errors.** `ImportProblem`, one explanation each that the app, the CLI and MCP render:
    - still open, suspended, encrypted, outside the folder, missing file, branching snapshots;
    - several machines, several Windows disks, not Windows, Windows for x64;
    - unsupported, malformed, too large, changed while read, in the library, identity in use, no system UUID, too
      many files, another machine at a resume.

    Names come only from the handed entries. A stop at 0x7B before the agent ever answered adds the preparation to
    its explanation.
19. **Never.** OSMates does not activate Windows, run slmgr outside tests, decrypt, change the source files, stage
    drivers in another app's machine, or read a settings format that has no public description.

## Consequences

- A Windows 11 for Arm machine from another Mac app keeps its programs, files and system UUID. With the preparation it
  starts here with its agent, drivers and network and no one at the keyboard.
- Activation may still be lost: everything else Windows sees is new. The guide has Microsoft's path.
- Without the preparation:
  - BitLocker asks for its recovery key;
  - a Windows that booted from SATA may stop with 0x7B;
  - the person signs in once to install the agent from the disc, which a Microsoft account with Windows Hello sign-in
    only cannot do without the network.
- The PIN, passkeys and other TPM-held keys are gone.
- A library cannot hold two machines with one system UUID; a copy comes in with a new identity. An identifier can
  recur after a delete, and the audit trail then continues under it.
- A `.hdd` folder's UUID, and a partly encrypted VMX file's when it is hidden, must be pasted. The preparation prints
  it and copies it.
- A machine whose app encrypts its disks' data is refused until that app limits the encryption to the TPM's files or
  turns it off.
- An imported machine takes the disk's allocated size again; the source is never changed.
- The first-run tools flag now resets at a resume and a revert too, for macOS machines as well.
- The VMX and `config.plist` keys and the apps' own variants were not checked on files the apps wrote; a real file
  that differs fails with a named reason.

## Not taken

- Staging the drivers in the old machine: the agent there brings ADR-0114's pass, the one way drivers arrive.
- A PowerShell block to paste: it cannot carry the agent.
- Removing stornvme's StartOverride: no Microsoft document covers it.
- Decrypting a VMX file or a disk with the person's password: the key safe has no public format.
- Refusing a qcow2 with saved states: kept states look the same as a suspend.
- Reading disks in place, a separate system UUID beside the identifier, carrying the other app's maker or TPM, or
  reading the Windows volume: as before, for snapshots and clones, one PC per library, no other app's strings in
  OSMates' tables, and BitLocker hiding the volume.
- Typing the agent's install into the person's session, or uninstalling the other app's tools.
- A worker banner for the missing agent: the never-answered hint already covers it.
- VHD, VHDX and VDI: no Mac app asked for writes them for Windows on Arm.
- A drop target of the import's own on the sidebar: it would take ISOs and IPSWs from ADR-0122's router.
- Listing machine folders and disk files in `CFBundleDocumentTypes`, for Open With and the Dock. An imported type
  carries the identifier the app that exports it gives, which names that app. A neutral identifier is not the type such
  a file has on a Mac where that app is installed, the Macs this is for. `.img` and `.raw` are already disk images and
  cameras' raw photos, `config.plist` is any property list, and `public.folder` would offer OSMates for every folder
  and still for no package.
- Comparing the source's name at a resume: a moved or renamed folder holds the same machine.
- A bookmark keyed by the creation's name: a later import of that name, from the command line, would get it.
- A `--wait` flag on `osmates vm import`: it follows the job until it ends, as `vm create` does.
- A Copy button for the system UUID in the form: the UUID is selectable text, and Prepare for OSMates copies it in
  Windows.
