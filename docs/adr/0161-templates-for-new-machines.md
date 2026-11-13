---
status: proposed
date: 2026-11-09
---

# ADR-0161: A shut-down machine becomes a template that never starts or changes, and new machines are its APFS clones

## Context

People set a machine up once, with its system updated, its packages and an agent's tools, and then want many machines
that start from that state: one per task, per agent or per test run. `vm clone` of a stopped machine already makes
one cheaply. Its disks, variable store, auxiliary storage, TPM state and clock are copied with `clonefile`
(ADR-0033 point 1), and before the clone's first run the engine rewrites the first 4 KiB of every writable disk that
still shares its data, so the clone gets a data stream of its own and its writes never reach its source's
(ADR-0053 point 2). Nothing keeps the source as it was, though: it starts, updates and drifts, a machine cloned next
week starts from another state, and nothing tells which machines came from which state.

macOS 27's DiskImageKit stacks ASIF overlay layers, which would give a base and per-machine layers on top. ADR-0053
left them out: a running machine's attachment cannot take a new top layer, and an ASIF file fragments as RAW does.
Machine disks stay RAW, which both engines read and write directly (ADR-0015, ADR-0090).

In the code, `MachineTemplate` is a creator's image (ADR-0047). Here a template is a library machine: the code calls it
`TemplateMachine` and its mark `templateSince`.

## Decision

1. **The mark.** `config.json`'s `templateSince` is when the machine became a template, in whole seconds; absent is a
   machine. `LibraryListing.templates` gives each template with the library machines made from it.
2. **Making a template.** `osmates template make <machine>` and the library's Make Template. Only a shut-down library
   machine that stays becomes one; `templateRefused` names why another does not:
   - `running`: starting, running, paused, stopping or waiting in macOS's line;
   - `suspended`: its saved memory belongs to a disk that would never run again;
   - `temporary`: it is deleted once it stops;
   - `owned`: it stops once the program that owns it exits.

   A compaction, a growth, a revert or a delete under way refuses it as it refuses a start. The mark is made in the
   machine's settings turn, which a start, a setting and a growth take too, so none goes between the checks and the
   mark; a revert or a compaction marks the machine busy, then reads its configuration again and stops when it became
   a template meanwhile. Making a template turns off start at login. Making a template of a template changes nothing.
3. **Read-only.** A template never starts and nothing writes its files. `osmatesd` refuses with `machineIsTemplate` a
   start (the login job's too), every setting change (`vm set`, `vm egress`, `vm disc`, forwards), a stopped machine's
   resize, a snapshot, a revert, Undo Agent Session, a disk growth and a compaction. Every one of these already passes
   through `osmatesd`, which owns the bundles (ADR-0014); no file mode or flag marks the template's files.
   Its password, `vm info`, `vm export`, its snapshots' listing, rename, keep mark and deletion, and its own deletion
   work as for any machine.
4. **Machines from a template.** `osmates vm clone <template> <name>`, `vm_clone`, `osmates run` and the creator make
   them, as a clone of a stopped machine is made (ADR-0033): of the template as it is, or of one of its snapshots. The
   new machine is a machine, without `templateSince`, and takes the template's settings as a clone takes its
   source's. Its origin records the template, the snapshot and the template's `templateSince` then, so the listing
   tells a machine made from the template as it is from one made before it last changed. Its first start pays the split
   of ADR-0053 point 2 before its guest runs.
5. **Back to a machine.** `osmates template remove <template>` and Turn Back into Machine clear the mark;
   `notATemplate` refuses a machine. The machines made from it keep their disks.
6. **Deleting.** A template is deleted as any machine is, with its snapshots. Nothing depends on its files: each
   machine made from it holds its own APFS references to the blocks they share, which stay until the last holder goes.
   So no delete is refused for the machines made from it, and none of them changes.
7. **Agents.** Making a template and turning one back are the person's, from the app and the command line: the XPC
   caller check admits only those two, and `AgentGate` refuses an agent's session with `notPermitted`. Agents list
   templates and clone them. `vm_list` gives every template with the machines made from it, as `templates` in its
   structured content and a line each in its text, and its description, `vm_clone`'s and the `osmates://guide`
   resource say a template never starts and is cloned. No tool is added: the listing keeps 41 tools within ADR-0120's budget.
8. **What people see.** `osmates template list` (`--json` prints `[TemplateMachine]`), `vm list`'s "(template)",
   and `vm info` and `vm_info`, which say "A template since …" and "Made from template …". The library lists templates
   in a Templates section between Machines and Temporary. A template's context menu has New Machine from Template…,
   Turn Back into Machine and Delete Machine…; a shut-down machine's has Make Template; the Machine menu has the one
   that applies and New Machine from Template…. The creator lists the templates before the images: choosing one asks
   for a name and makes the clone at once, without a job. The Info inspector says Template Since and Made from
   Template.
9. **Editions.** Making a template is meant for the paid edition, and making machines from one for every edition. The
   editions are not decided (ADR-0141), so every build makes templates until they are.

## Consequences

- A template takes its disk's blocks once. A machine made from it takes seconds and no space at first, then only what
  it writes. Deleting the template frees little while machines made from it remain.
- The guard is `osmatesd`'s, as every bundle's is: a program that writes a template's files outside OSMates is not
  stopped.
- To change what new machines get, turn the template back into a machine, start and change it, shut it down and make
  it a template again. Machines made before keep their disks, and `template list` lists them as made before it last
  changed.
- A template's disk stays in the pieces it had: compaction is refused while it is a template.
- Each machine's first start pays the split, from under a second to about 20 seconds for a Windows disk in many pieces
  (ADR-0053).
- A Windows machine from a template is another PC and needs a license of its own, and a macOS one may ask for the
  Apple Account again, as `vm clone` already says (ADR-0114, ADR-0132).
- `IntegrationTests.Templates` boots and writes a Debian machine made from a template on Virtualization.framework and
  a Windows machine made from a template of a clone of the Windows base on the engine, and checks that the template's
  disk keeps its SHA-256.

## Alternatives

- DiskImageKit's ASIF overlays: ADR-0053 says why not.
- The template's files made read-only with a mode or `chflags`: `clonefile` copies a file's mode and flags to the
  clone, so every copy path would have to undo them on its copy, and the trash's rename of a deleted template fails
  on an immutable file.
- Templates in a store of their own: a library machine already has everything a clone's source needs, and a store
  beside it would repeat the bundle code.
- Flags on `vm create`, `vm clone` or `vm set`: `vm clone` already makes a machine from another, and becoming a
  template is a change of role with refusals of its own, not a setting applied at once, so it is a command group as
  `snapshot` is.
- Refusing to delete a template while machines made from it remain: nothing of theirs depends on its files.
- An MCP tool that makes templates: a template takes a machine from the person, and an agent gets the same shared disk
  by cloning a stopped machine.

## Amendments

- Point 9 is amended by [ADR-0179](0179-macos-template-for-xcode-work.md) on 2026-11-11: the editions are decided
  ([ADR-0164](0164-free-pro-and-team-editions.md)), and `template make` needs `EditionFeature.templates`, which Pro
  adds; machines from a template stay in every edition.
- Points 2 and 7 are amended by [ADR-0162](0162-template-for-agents.md) on 2026-11-09: the catalog's `agent-linux`
  is a creation that ends as a template once its set-up boot has sealed it, which an agent may not make; a run or a
  clone that names no machine takes the newest such template.
- Points 7 and 9 are extended by [ADR-0186](0186-templates-through-oci-registries.md) on 2026-11-12: `template push`
  sends a template to an OCI registry, which needs `EditionFeature.templatePush`, and `template pull` makes one from
  an image there in every edition; neither is an agent's, and no tool is added.
- Point 8 is extended by [ADR-0197](0197-organization-images-and-their-signatures.md) on 2026-11-13: the creator lists
  the organization's images after the library's templates; choosing one pulls it by its digest when the library has
  no template from it, and makes the machine once the pull's checks passed.

Tests: `TemplateMachineTests`, `TemplateDiskTests.aTemplatesFilesStayAsTheyAreWhileItsMachineRuns`,
`VirtualMachineSupervisorTests.aTemplateNeverStarts`,
`VirtualMachineSupervisorTests.aTemplateTakesNoSettingSnapshotRevertGrowthOrCompaction`,
`VirtualMachineSupervisorTests.aTemplateAndItsSnapshotsCanBeDeletedWithoutItsMachines`,
`VirtualMachineSupervisorTests.onlyAShutDownMachineThatStaysBecomesATemplate`,
`VirtualMachineSupervisorTests.aTemplateStartsAtNoLoginAndStaysAsItWasMade`,
`VirtualMachineSupervisorTests.itsClonesAreMachinesThatRecordTheTemplate`,
`AgentGateTests.refusesMakingTemplatesAndClonesThem`, `PeerRoleTests.anAgentCannotMakeOrRemoveATemplate`,
`DaemonRequestAuditTests`, `ExplanationTextTests.kindsSayWhetherToTryAgainOrHandOverAnotherFile`,
`VirtualMachineToolboxTemplateTests`, `TemplateActionsTests`, `ActionPlacementTests`,
`MachineCreatorModelTests.makesAMachineFromATemplate`, `CreatorScreenshots.fromATemplate`,
`IntegrationTests.Templates`.
