---
status: proposed
date: 2026-11-09
---

# ADR-0162: Runs and clones that name no machine take a template for agents, which the first such job makes from Debian's cloud image

## Context

- Agents mostly need a Linux shell: to build, to test, to run code nobody checked. `osmates run`, `vm_run`,
  `vm_clone` and its agent sandbox preset ([ADR-0082](0082-workspaces-and-shares-on-virtualization.md) point 12) all
  clone a source machine, so someone first makes a machine of the catalog's defaults (4 vCPUs, 4 GiB, 32 GiB), boots it
  once and keeps it.
- [ADR-0161](0161-templates-for-new-machines.md) makes a shut-down machine a template that never starts or changes,
  whose clones share its disk through APFS. A clone ([ADR-0033](0033-clones-and-runs.md)) gets a new identifier, name,
  MAC address and Virtualization.framework machine identifier, and a seed with a new instance, so cloud-init sets its
  host name and makes SSH host keys of its own. systemd's `/etc/machine-id` stays the source's, and the worker sets the
  guest's clock at the agent's first answer ([ADR-0065](0065-windows-clock-keeps-local-time.md)).
- systemd makes a machine ID at boot when `/etc/machine-id` is empty, and commits it; an empty file is not a first boot,
  so presets are not applied again (machine-id(5), "First Boot Semantics"). systemd's guidance for images says the
  same of the random seed and `credential.secret`: an image carries none.
- The library's Debian 13 is Debian's `generic` image (ADR-0079 point 13). `genericcloud`'s kernel is smaller but has
  no USB or DRM driver.
- A clone could start in two ways: a cold boot of the template's disk, or a resume of memory saved from the
  template. In the code as it is:
  - Virtualization.framework restores memory only into the platform machine identifier it was saved with
    ([ADR-0064](0064-hypervisor-memory-and-suspend.md), amendment of 2026-10-28), and a clone gets a new one (ADR-0033
    point 3).
  - `FileMachineStore.clone` copies the disks, the variable store, the TPM state and the clock, never saved memory: a
    clone of a memory snapshot boots its disk.
  - The guest's virtio-net driver reads the MAC address when it probes the device. Memory restored into a device with
    another address keeps the old one in the guest's kernel, with its DHCP lease. systemd, journald, D-Bus and networkd
    read the machine ID at boot and keep it.
  - A template never starts (ADR-0161 point 3), so its memory would be saved before it became one.

## Decision

1. **The catalog's `agent-linux`.** "Debian 13 for Agents": the library's `debian-13` image, the same cache entry,
   downloaded and verified as [ADR-0015](0015-linux-machines-from-cloud-images.md) says, with no display, 2 vCPUs, 1
   GiB of memory and an 8 GiB disk (`MachineTemplate.becomesTemplate`). `vm images` lists it and `vm create --image
   agent-linux` makes one; the creator leaves it out, and lists it once it is made, among the library's templates. It
   takes no user-data: its seed's work ends by turning the guest off.
2. **Its creation ends as a template.** The creation stages the disk and the seed as for any cloud image, then a
   worker without a window boots the staged machine once, as a desktop's set-up does
   ([ADR-0136](0136-debian-desktop-creation-with-xfce.md)). cloud-init's first boot makes the account, grows the
   partition, installs and enables the guest agent, and points the kernel's console at `hvc0`
   ([ADR-0073](0073-guest-disk-space-and-kernel-faults.md)). OSMates' part of this seed alone, never of a seed written
   again or of a clone's, adds a `runcmd` that runs the seal and cloud-init's `power_state` that turns the guest off
   once cloud-init has ended. The seal checks that the agent's unit is enabled, the agent installed and the account
   there, then empties `/etc/machine-id`, removes `/var/lib/systemd/random-seed` and `credential.secret`, trims the
   file system, deletes itself and writes `OSMATES-TEMPLATE sealed` on `hvc0`; a step that fails writes
   `OSMATES-TEMPLATE failed <step>: exit <status>`. It leaves the SSH host keys, which each clone's new instance
   replaces and which a template turned back into a machine still needs. osmatesd reads the console as for a desktop
   (`TemplateSealReport`, with the `template-seal-console` fuzz target): a failed line fails the creation with the
   guest's words, and a stop without `sealed` fails it. The creation's step is `settingUpTemplate` ("Setting up the
   template") within 10 minutes. The staged machine then joins the library with `templateSince`. An interrupted
   creation resumes and boots again from the image, and a worker that rejoins a restarted osmatesd is followed to the
   same end.
3. **Which template.** The template for agents is the newest library template whose image is `agent-linux` and that
   is no clone (`AgentTemplate.newest`): the one OSMates made, also once the person turned it back into a machine and
   made it a template again. A template made from a clone of it, such as an `osmates code` machine, is not: what a
   person or a coding agent put in it, keys among them, would reach every sandbox. A request that names no source
   takes it: `osmates run` and `vm_run` without a machine, `osmates vm clone <name>` and `vm_clone` without `source`,
   with or without the agent sandbox preset, and `osmates code`. `--snapshot` and `snapshot` need a source.
4. **Made by the first job that needs it.** A creation is a job's (ADR-0031, ADR-0047). A run job or a clone job that
   names no machine and finds no template makes one: a creation named `agent-linux`, numbered past the names in use,
   whose steps are the job's progress. One creation makes it: a job that finds it under way waits for it, saying so,
   and one that finds it interrupted resumes it. A cancelled job's creation is cancelled and deleted, and the next job
   makes it again. A clone that is not a job, `vm_clone` and the app's, finds it or is refused with `noAgentTemplate`;
   `osmates vm clone <name>` runs as a clone job, so it makes it.
5. **Agents.** Making a template is the person's (ADR-0161 point 7). `AgentGate` names the template for agents in an
   agent's run or clone without a source before it checks the request, which then needs the grants of any source's
   clone, and refuses with `noAgentTemplate` when there is none. An agent's creation of `agent-linux` is refused with
   `notPermitted`.
6. **A clone's identity.** A clone of it is a clone (ADR-0033): a new identifier, machine identifier, MAC address and
   lease (`dhcp-identifier: mac`), a new instance, so cloud-init sets its host name and makes its SSH host keys, a
   machine ID systemd makes from the empty file at its first boot, without first-boot semantics, a random seed of its
   own, and the clock the worker sets at its agent's first answer.
7. **A cold boot, not a resume.** Each clone boots the template's disk. A resume from saved memory is not built: the
   framework restores memory only into the machine identifier it was saved with, which every clone would then share
   with the template; `clone` copies no saved memory; and the restored guest would keep the template's MAC address in
   its kernel, its lease, its machine ID in every service that read it at boot, and its random pool, until programs
   in the guest changed each. None of that is a new identity the host can give. `IntegrationTests.TemplateForAgents`
   measures the cold path against its target, a median under 5 seconds from command to exit, recorded below.

## Consequences

- The first run without a machine also makes the template: the 286 MiB download when `debian-13` is not cached yet, and
  the set-up boot. Later runs clone it in under a second and boot the clone.
- The template takes its disk's blocks once; each clone takes what it writes.
- A template made by an earlier OSMates carries that build's agent; each clone's agent updates itself at its first
  connection ([ADR-0040](0040-guest-agent-updates-itself.md)). Deleting the template has the next run make it again.
- A person who turns it back into a machine, changes it and makes it a template again keeps the machine ID that run
  made unless they empty `/etc/machine-id` before shutting it down. Meanwhile, runs without a machine make another.
- Its kernel drives a display, a disc and Rosetta's share, should a clone of it get them.
- An agent's run or clone without a source is refused until the person has made the template.

## Alternatives

- Debian's `genericcloud`: a smaller download and kernel, but without USB or DRM (ADR-0079 point 13), so a clone given a
  display or a disc would not work, and a second Debian in the cache of a Mac that most often has `debian-13` from the
  welcome's first machine ([ADR-0106](0106-first-launch-setup-and-machine-creation.md)).
- A resume from a template's saved memory: point 7.
- Preparing it as a library machine, started, changed through the agent, shut down and made a template: it shows in the
  library while it is made, and an interruption needs a recovery of its own, which a creation's record, Resume and
  Delete already are.
- A setting that names the template for agents: the newest template made from `agent-linux` covers OSMates' and the
  person's.
- Any template whose image is `agent-linux`, clones' too: a clone keeps its source's image, so a coding machine made a
  template would become every sandbox's source without the person choosing it.
- The seal through the guest agent, or a unit of OSMates': `runcmd` and `power_state` are cloud-init's own hooks for a
  first boot's last steps, and the console is where a set-up boot already reports.
- `cloud-init clean --machine-id`: it writes `uninitialized`, which is a first boot in every clone, presets applied
  again, and makes cloud-init set everything up again, where the new instance already redoes what a clone needs.
- Removing the SSH host keys in the seal: each clone's new instance replaces them, and the template turned back into a
  machine boots with its own instance and would have none.

## Measurements

Measured on 2026-11-21 on `75402121`: 20 runs of `osmates run -- true` on a template the library already had, one
after the other, at a load of 3 to 5. Each exit waits for the clone's stop and delete (Amendments):

| Build | Median to exit | 95th percentile | Fastest | Slowest |
|---|---|---|---|---|
| Release | 8.89 s | 9.29 s | 8.49 s | 9.37 s |
| Debug | 9.22 s | 9.63 s | 8.69 s | 9.71 s |

The Release runs split by the command's lines, as the median and 95th percentile of each part:

| Part | From | To | Median | 95th percentile |
|---|---|---|---|---|
| Clone | the command | `Starting` | 1.16 s | 1.18 s |
| Boot | `Starting` | `Running` | 5.31 s | 5.35 s |
| Discard | `Running` | exit | 2.41 s | 2.84 s |

The median from the command to `Running` was 6.47 s, so the clone and its boot alone miss point 7's target of a
median under 5 seconds before the discard begins. The Debug runs kept no lines. 8 of the 20 Release runs printed "the
guest's network: no name service: none of the guest's name servers answered: 127.0.0.53 failed (response code 2)"
between `Running` and the exit. On the Debug build, a clone's worker peaked at 52 MiB of
[ADR-0149](0149-worker-memory-budget-and-notifications.md)'s 512 MiB budget.

Still to measure in `IntegrationTests.TemplateForAgents`: the set-up boot's length, which this run did not time since
the template was there, and three runs at once without the Mac swapping.

## Amendments

- Point 7 is amended on 2026-11-19: a run's exit now waits for its clone's stop and delete
  ([ADR-0033](0033-clones-and-runs.md) point 7), so the median from command to exit includes the clone's shutdown.

Tests: `AgentTemplateTests`, `CloudInitSeedTests.sealsOnlyATemplatesSetUp`,
`VirtualMachineSupervisorTests.makesTheTemplateForAgentsInOneSetUpBoot`,
`VirtualMachineSupervisorTests.aFailedSealFailsTheCreationWithTheGuestsWords`,
`VirtualMachineSupervisorTests.aStopWithoutTheSealFailsTheCreation`,
`VirtualMachineSupervisorTests.withoutATemplateForAgentsARequestThatNamesNoMachineIsRefused`,
`VirtualMachineSupervisorTests.aCloneThatNamesNoMachineTakesTheNewestAndNeverSeals`,
`VirtualMachineSupervisorTests.aJobMakesItOnceAndAnotherWaitsForIt`,
`VirtualMachineSupervisorTests.aJobResumesAnInterruptedCreationOfIt`,
`VirtualMachineSupervisorTests.aNewOneIsNumberedPastAMachineOfItsName`,
`AgentGateTests.namesTheTemplateForAgentsOrRefuses`, `AgentGateTests.refusesMakingTheTemplateForAgents`,
`VirtualMachineToolboxAgentTemplateTests`, `ExplanationTextTests.kindsSayWhetherToTryAgainOrHandOverAnotherFile`,
`DomainFuzzTests` (`template-seal-console`),
`IntegrationTests.TemplateForAgents`.
