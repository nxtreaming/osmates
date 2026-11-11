---
status: proposed
date: 2026-11-11
---

# ADR-0176: A macOS clone keeps its source's machine identifier only when asked, and osmatesd never runs two machines with one at once

## Context

- A clone gets a new machine identifier, which its first boot makes
  ([ADR-0033](0033-clones-and-runs.md) point 3). The macOS suite's clone step (`cloneIsAllowed` in
  `IntegrationTests.MacOS`) clones the suite's machine, itself a clone of the macOS base, and checks that the second
  clone gets a new machine identifier and provisioning UDID
  ([ADR-0132](0132-macos-hardware-compatibility-and-icloud-identity.md)).
- Xcode registers a Mac for development by its provisioning UDID. A provisioning profile names the UDIDs it runs on, so
  an app signed with one runs only on the machine it was made for, and a clone with a new UDID needs a new profile.
- Apple's headers: the model, the machine identifier and the auxiliary storage must come back unchanged at every boot;
  machines made from one configuration each need their own identifier; running two machines with one identifier at
  once is undefined in the guest. Apple's iCloud document: the framework treats a copy of a machine's files as a clone
  of it, and a copy started while another runs gets a new identity, which makes the person sign in again.
- ADR-0132 point 7 words the warning for a clone that keeps the identifier and leaves open whether osmatesd also refuses
  the second start. [ADR-0147](0147-importing-machines-and-exporting-disks.md) point 5 leaves the same question open for
  an imported machine that keeps its identifier.
- osmatesd counts the macOS machines that hold one of Virtualization.framework's two places in one turn of its actor
  ([ADR-0104](0104-shared-errors-and-recovery-actions.md)). The identifier is `machine-identifier.bin` in the bundle,
  which the worker writes at a first start from `VZMacMachineIdentifier`, whose data Apple calls opaque.

## Decision

1. **Default.** A clone gets a new machine identifier, as ADR-0033 says.
2. **Keeping it.** `osmates vm clone --keep-identifier`, `vm_clone`'s `keep_identifier` and Keep Its Identifier in the
   creator's form of a macOS template keep the source's `machine-identifier.bin`. The store copies it into the clone's
   bundle, read as a regular file of at most 4 KiB without following a link. The clone gets a new name, OSMates
   identifier and MAC address. Its origin records `keptIdentifier`, which `vm info`, `vm_info` and the library's Info
   show. A clone of a snapshot keeps the machine's identifier, which a snapshot does not change.
3. **Refusals.** A source that is not macOS is refused with `identifierNotKept` and `notMacOS`; a macOS source without
   an identifier, one that never started, with `notMadeYet`, whose action starts it. Both are wrong input, before
   anything is made. The command line refuses `--keep-identifier` without a source: the template for agents is Linux.
4. **The warning.** ADR-0132 point 7, in two sentences now that osmatesd refuses the second start: "<clone> keeps the
   machine identifier of <source>, so only one machine with it runs at a time. A second copy running at once would get
   a new identity, and iCloud in it would ask you to sign in again." For an agent the end reads "would ask the person".
   A clone of a macOS older than 15 says the first sentence alone. It replaces point 5's note that iCloud may ask, for
   ephemeral clones too. The creator's form shows it under Identity before Create.
5. **One at a time.** osmatesd starts no macOS machine whose bundle's identifier is the same bytes as that of a library
   machine holding a macOS place, its own or a worker's of another build. It compares in the turn that takes the place,
   with both files read there, so two starts cannot both pass, and the comparison never parses the bytes. A start, a
   start at login, a start the line hands on and a revert that boots are refused alike, after the hardware model's
   check and before the macOS limit, a snapshot or a launch. The refusal is `machineIdentifierInUse(machine:running:)`,
   kind temporary: "<machine> can't start while <running> runs: they have the same machine identifier, and a second
   copy running at once would get a new identity." and "Shut down <running>, then start <machine>.", with Shut Down of
   the other as its action. It never waits in line: the person decides which one runs.
6. **What it covers.** Any two library machines with one identifier: a kept clone and its source, two clones that kept
   one template's, and two imports that kept one bundle's. A copy in another app or on another Mac is out of sight, as
   ADR-0147 says. Linux and Windows machines are not compared.
7. **Audit.** The clone's detail records `keepsIdentifier`.

## Consequences

- A developer keeps one machine registered with Xcode and makes kept clones of it, one running at a time.
- A kept clone and its source cannot run together, and osmatesd says which one holds the identifier.
- Xcode's UDID depending on the identifier alone is the design's assumption. A check on clones of the macOS
  base compares the UDID of a kept clone and of a new one with their source's; a kept clone with another UDID makes
  this record wrong.
- osmatesd reads up to three small files at each macOS start.
- An agent can make a kept clone, which then keeps the person's source from starting while it runs; the refusal names
  the clone.

## Alternatives

- Keeping it by default: Apple says every machine made from one configuration needs its own identifier, and iCloud
  makes the person sign in again in the copy that starts second.
- Refusing only in the words, as ADR-0132 point 7 first did: the person learns of it when iCloud asks again, after the
  second copy has a new identity.
- Waiting in line for the other to stop: a line waits for a place that frees by itself; this one frees only when the
  person stops the other machine.
- Recording the shared identity in `config.json`: a copy made by hand or an import from the same bundle has no record;
  the bytes are what macOS sees.
- Comparing `VZMacMachineIdentifier` objects: Apple documents no equality for them, and the bytes are what the worker
  hands back to the framework.
- A Clone… command in the library: the app makes machines from templates in its creator, which is where the choice is.

Tests: `MacICloudTests.aCloneThatKeptTheIdentifierSaysOnlyOneRuns`, `MacICloudTests.aCloneWithANewIdentifierIsNoCopy`,
`AuditDetailTests.recordsACloneThatKeepsTheIdentifier`, `MachineLibraryTests.aMacOSCloneKeepsTheIdentifierOnlyWhenAsked`,
`MachineLibraryTests.aCloneOfASnapshotKeepsTheMachinesIdentifier`,
`MachineLibraryTests.onlyAMacOSMachineThatStartedHasOneToKeep`, `MachineLibraryTests.theRefusalsSayWhatToDo`,
`FileMachineStoreTests.aCloneThatKeepsTheIdentifierCopiesIt`, `FileMachineStoreTests.theIdentifierIsASmallRegularFile`,
`VirtualMachineSupervisorIdentifierTests`, `VirtualMachineToolboxTests.aCloneThatKeepsTheIdentifierSaysOnlyOneRuns`,
`VirtualMachineToolboxTests.aCloneOfAMachineWithoutOneIsRefused`, `VirtualMachineToolboxTests.vmInfoSaysAKeptIdentifier`,
`MachineCreatorModelTests.aMacOSTemplatesMachineKeepsItsIdentifierWhenAsked`,
`MachineCreatorModelTests.aLinuxTemplateOffersNoIdentifier`,
`MachineCreatorModelTests.anOlderMacOSTemplateSaysNothingOfICloud`, `CreatorScreenshots.fromAMacOSTemplate`,
`ExplanationTextTests.everyCaseIsSampled`, `ExplanationTextTests.kindsSayWhetherToTryAgainOrHandOverAnotherFile`.
