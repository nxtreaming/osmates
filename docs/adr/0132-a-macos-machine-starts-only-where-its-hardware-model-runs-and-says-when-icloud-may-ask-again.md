# ADR-0132: A macOS machine starts only where its hardware model runs, and says when iCloud may ask again

- Status: proposed. Roadmap MG-06. Accepted once the group run's macOS steps pass and the owner's sign-in check
  (probe P2) is recorded under Evidence. Amends:
  - point 3 of [ADR-0017](0017-macos-machines.md): a macOS machine's image source records the restore image's version
    and the Mac's macOS at its installation;
  - point 3 of [ADR-0033](0033-clones-and-runs.md): a clone of a macOS machine says that iCloud in it may ask for the
    Apple Account again;
  - points 1 and 16 of [ADR-0104](0104-a-failure-says-what-to-do-once-and-every-surface-renders-it.md): a new service
    error, `hardwareModelUnsupported`, and a worker's start failure of the same name.
  - Point 7 is amended by
    [ADR-0147](0147-linux-and-macos-machines-from-other-apps-come-in-by-their-disks-and-disks-go-out-as-raw-or-qcow2.md)
    on 2026-11-03: an imported macOS machine that keeps its machine identifier is a copy, and its survey, form and `vm
    info` give this point's warning; whether the start of a second copy is refused stays roadmap MG-10's decision.
- Date: 2026-10-31
- Evidence: `MacICloudTests`, `ServiceErrorTextTests` (`aModelThisMacDoesNotRunIsWordedByTheVersions`,
  `aModelThisMacDoesNotRunComparesVersionsAsNumbersWithoutBuilds`), `ExplanationTextTests`
  (`aModelThisMacDoesNotRunHasNoActionAndNamesTheVersionsThatDiffer`, `everyExplanationIsWordsAndItsStepsAreActions`
  and `everyCaseIsSampled` over three new samples), `ServiceWordsScanTests`,
  `CommandLineRecoveryTests.aModelThisMacDoesNotRunExitsOneWithNothingToRun`,
  `MCPRecoveryTests.aModelThisMacDoesNotRunIsAnErrorWithNoActions`, `SurfaceParityTests`, `VirtualMachineToolboxTests`
  (`aMacOSCloneSaysICloudMayAskThePerson`, `anEphemeralCloneSaysNothingOfICloud`,
  `aCloneOfAnOlderMacOSSaysNothingOfICloud`, `aLinuxCloneSaysNothingOfICloud`), `MachineLibraryTests`
  (`aMacOSCreationRecordsItsImageAndTheMacsMacOS`, `checksTheHardwareModelOfAMacOSMachineOnly`,
  `aRefusedModelIsLoggedWithBothMacOSVersions`), `VirtualMachineSupervisorHardwareModelTests`
  (`aModelThisMacCannotRunIsRefusedBeforeAnythingIsSaved`, `theModelsRefusalComesBeforeTheLimitAndTheLine`,
  `theModelsRefusalComesBeforeTheHoldTheUpdateTheRoomAndThePlan`, `aRevertsRefusalComesBeforeTheUpdateAndThePlace`,
  `aRevertThatBootsAModelThisMacCannotRunIsRefusedBeforeItSaves`, `aRefusalNamesBothMacOSVersionsWhenTheyDiffer`,
  `aSuspendedMachineIsRefusedToo`, `aModelThatCannotBeReadIsLeftToTheWorker`, `theWorkersRefusalReadsTheSame`,
  `aRunOfAModelThisMacCannotRunNamesItsSource`, `aLinuxMachineIsNotAsked`),
  `LoginStartsTests.aMachineThisMacCannotRunIsToldAndTheNextStarts`, `RestoreImagesTests`
  (`onlyASmallRegularFileIsRead`, `aFileThatIsNotAModelIsNotAnswered`),
  `VirtualMachineConfigurationBuilderTests.aMacOSMachineWithoutAModelCannotHaveItsPlatform`. To come, one guest at a
  time in the group run after the merge: probe P1 on two clones of the macOS base (the serial number, platform UUID,
  provisioning UDID and model of a clone against its source); `IntegrationTests.MacOS.checksMacOS` in base mode
  (`RestoreImages`' answer for the source's and the clone's models, a start that passes the worker's check,
  `vm clone`'s note, a clone's model, identifier and identity reads against its source's) and a creation from
  `latest` (the creation's record); and the owner's sign-in check, probe P2, with what macOS showed at each step.

## Context

Apple ("Using iCloud with macOS virtual machines"):

- From macOS 15, a machine made on a macOS 15 or later host from a macOS 15 or later restore image, with a
  `VZMacHardwareModel` taken from that `VZMacOSRestoreImage`, gets an identity that Virtualization.framework derives
  from the host's Secure Enclave. A machine upgraded to 15 from an older macOS gets no iCloud.
- A machine moved to another Mac and started there gets a new identity from that Mac; the person signs in again.
- The framework treats a copy of a machine's files as a clone of it. A copy started while another runs gets a new
  identity; the person signs in again in it.

Apple does not say whether a machine with a new machine identifier and a copy of the auxiliary storage, which is what
an OSMates clone is, counts as such a copy. A public report against another app says such a clone kept its serial number
and hardware UUID and got a new provisioning UDID.

The headers: `VZMacHardwareModel.isSupported` says whether the host supports the model; a configuration with an
unsupported one does not validate. A host provides models "based on the version of macOS and the underlying hardware".
A model's `dataRepresentation` is opaque. The model, the machine identifier and the auxiliary storage must come back
unchanged at every boot, and machines made from one configuration each need their own identifier and auxiliary
storage. Running two machines with one identifier at once is undefined in the guest. No document says that a host
update withdraws a model; an Apple engineer wrote that a macOS 27 guest should run on a macOS 26.6 host.

What main does:

- The installation takes `mostFeaturefulSupportedConfiguration`, refuses an image with none this Mac runs, writes the
  model's data to `hardware-model.bin` and makes the auxiliary storage for it. The first boot writes a new
  `machine-identifier.bin`.
- A clone copies the model and the auxiliary storage, never the identifier, which its first boot makes anew.
- The worker checks `isSupported` when it builds the configuration. A model this Mac does not run fails there, as
  "The Mac platform cannot be configured: this Mac cannot run the guest's hardware model", after `osmatesd` took a
  macOS place and, on a first start on another version or a revert, a snapshot.
- A machine's image source keeps the restore image's build only.
- OSMates has no command that moves a machine.

## Decision

1. **The model.** As main does: the installation takes the model of the restore image's
   `mostFeaturefulSupportedConfiguration` and makes the auxiliary storage for it. OSMates reads `hardware-model.bin`
   only through `VZMacHardwareModel(dataRepresentation:)` and never writes it outside the installation.
2. **What the machine records.** A macOS machine's `ImageSource` adds `version`, the restore image's macOS version, and
   `installedOn`, the Mac's macOS at the installation as "27.0.1 (26A434)". An upgrade inside the guest changes
   neither: Apple ties iCloud to what the machine was installed from. Linux and Windows machines leave both out, and
   neither joins diagnostics' `machine.json`
   ([ADR-0100](0100-diagnostics-are-one-archive-of-text-that-the-app-and-the-cli-gather-alike.md) point 6).
3. **The check.** `osmatesd` asks Virtualization.framework whether this Mac runs the bundle's model at every start of a
   library macOS machine (a resume, a start at login, a start the line hands on and a workspace diff's start included)
   and at every revert that boots one. At a start it asks after the "already running" refusal, before the hold of
   another build, the update gate, the room check, the suspension's plan, the snapshot of ADR-0094, a macOS place and
   the line of ADR-0104. At a revert that boots, it asks after the busy, workspace and hold refusals, before the update
   gate, a macOS place and the save before the revert. `RestoreImageCatalog.runs(hardwareModelAt:)` hands the
   framework at most 64 KiB of a regular file read without following a link; a file it cannot read as a model is left
   to the worker. `osmatesd` logs each refusal once with the machine's identifier, the Mac's macOS and the macOS it
   was installed on. The worker keeps its own check and fails with `StartFailure.hardwareModelUnsupported`, which
   `osmatesd` words as the same error. A machine whose saved memory does not load boots from its disk after a start
   that passed the check. `osmates run` and `vm_run` name the source in the refusal, as its clone is gone when the run
   ends.
4. **The explanation.** `ServiceError.hardwareModelUnsupported(machine:installedOn:runningOn:)`, kind `failed`, no
   action:
   - problem: "<machine> can't start: this Mac doesn't run the Mac hardware model it was installed with.", and, when
     both are known and differ, "It was installed on macOS <installedOn>, and this Mac runs macOS <runningOn>.";
   - suggestion, by the two versions compared as numbers: this Mac older, "Update this Mac in System Settings >
     General > Software Update."; the same or newer, "Start <machine> on the Mac it was installed on, or make a new
     macOS machine here."; either unknown, both, the second after "If it's up to date,".
5. **A clone.** `vm clone` of a macOS machine installed from macOS 15 or later, or from an unknown version, adds:
   "iCloud in <clone> may ask for your Apple Account again." `vm_clone` adds "iCloud in <clone> may ask the person
   for their Apple Account again.": an agent never handles an Apple Account. An ephemeral clone, a clone of an older
   macOS and `osmates run` add nothing. Probe P2 settles the words: a clone that alone asks gets "asks" for "may ask";
   a clone that keeps the account until both run gets point 7's warning, ephemeral clones included; a clone that never
   asks gets no note.
6. **A move.** The identity is the Mac's, so a move between this Mac's volumes says nothing. Roadmap ST-02's move to a
   volume that can leave the Mac (removable, ejectable or not internal) says: "If <machine> starts on another Mac, it
   gets a new identity there, and iCloud in it asks you to sign in again." A bundle copied to another Mac by hand or
   by Migration Assistant is the guide's: macOS in the guest asks for the account itself.
7. **Two copies at once.** Roadmap MG-10's clone that keeps the identifier is a copy in Apple's words. Its warning
   reads: "Don't run <clone> and <source> at the same time: the one that starts second gets a new identity, and iCloud
   in it asks you to sign in again." Whether `osmatesd` also refuses that start is MG-10's decision.
8. **The Apple Account.** OSMates never signs in to, reads or changes a guest's Apple Account. Sign-in is checked by a
   person.
9. **Help.** The macOS guide gets "Use iCloud": what Apple requires, a clone, another Mac, two copies at once, the
   start refusal and Apple's iCloud help.

Not chosen:

- Reading the model's data to say why it does not run: Apple calls it opaque.
- Checking at a clone, a snapshot or in listings: they start nothing, and listings open no file
  ([ADR-0124](0124-a-listing-opens-no-disk-space-is-counted-as-du-counts-it-and-machine-bundles-stay-out-of-backups.md)).
- A stamp of the Mac in the bundle to tell a first start on another Mac: it is one more identifier of the Mac that
  leaves with the machine, and macOS in the guest already asks for the account.
- The volume's UUID that ADR-0064's generation uses: a move between volumes of one Mac keeps Apple's identity.
- "A new Mac to Apple" for a clone: nothing measured says what Apple sees, and a report says the serial number stays.
- A note before an app clone: the app has no clone command.
- A creator note for an IPSW older than 15: the creator does not know a handed IPSW's version before its copy.

## Consequences

- A machine this Mac cannot run is refused at once, with what to do, and costs no snapshot, place or worker.
- People learn at a clone that iCloud may ask for their Apple Account; agents learn that only the person can answer.
- `config.json` gains two fields of the image source, which `vm info --json` and `vm_info` show and diagnostics leave
  out.
- A macOS machine made before this record has no version, and counts as installed from 15 or later: a note that
  iCloud may ask where it is absent costs less than none where it is present. Its refusal names no versions.
- The refusal cannot be produced on a real Mac without a model it does not run: unit tests prove it, and the group run
  proves that `RestoreImages` answers true for the models this Mac made and that the worker's check passes.
- The clone's final words wait for probe P2; MG-10 waits for probes P1 and P2.
