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

20 runs of `osmates run -- true` from command to exit, on a Mac shared with other builds, each build on a template it
made, the image cached. Load is the load average over the minute and the five minutes before the runs began. The
set-up boot, `vm create --image agent-linux`, took 10.6 to 21.1 s.

| Build | How it ran | Release median (p95) | Debug median (p95) | Release lines: Starting, Running |
|---|---|---|---|---|
| 2026-11-21, main at 75402121, on a template of 2026-11-14 | Load not noted | 8.89 s (9.29 s) | 9.22 s (9.63 s) | 1.16 s, 6.47 s |
| main at 2bd9d0b7, before the amendments of 2026-11-22 | Alone, load 33 to 50 | 9.25 s (14.38 s) | not run | 1.15 s, 6.41 s |
| main at 2bd9d0b7 | One build after the other: Release at load 36 to 68, Debug 9 to 29 | 9.28 s (14.79 s) | 9.20 s (9.53 s) | 1.31 s, 6.60 s |
| With the amendments of 2026-11-22 | One build after the other: Release at load 5 to 13, Debug 29 to 46 | 4.25 s (10.89 s) | 9.45 s (13.37 s) | 1.16 s, 4.29 s |
| main at 2bd9d0b7 | Side by side, load 10 to 70 | 9.74 s (18.07 s) | 9.51 s (11.19 s) | 1.34 s, 7.61 s |
| With the amendments of 2026-11-22 | Side by side, load 10 to 70 | 5.03 s (14.55 s) | 5.10 s (14.93 s) | 1.30 s, 5.02 s |

Side by side, five runs of each build went in turn, four rounds, so the Mac's load fell on both. Load over about 40
slows any guest's boot: each build had a fast group and a slow one, 8.9 to 10.4 s against 13.6 to 18.5 s before, 3.9
to 4.8 s against 8.2 to 15.0 s after. The amended Release build's 4.25 s at load 5 to 13 is the median under the
target; five more of its runs took 4.16 to 4.57 s at load 17 to 23. Starting and Running are the CLI's lines, which
it polls once a second.

Where a run's time goes, as medians of the same 20 runs per build from the audit trail's records of each clone:

| Part | Before | After |
|---|---|---|
| The command to the clone's record: the CLI, its job, the template, the clone | 0.39 s | 0.35 s |
| The clone to its start | 0.06 s | 0.07 s |
| The start: the worker, the configuration, the framework's start | 0.40 s | 0.41 s |
| The boot to the verdict on the guest's network | 5.24 s | 3.24 s |
| The program, from the verdict to the clone's stop | 0.87 s | 0.24 s |
| The stop | 2.72 s | 0.11 s |
| The delete | 0.06 s | 0.06 s |
| The delete to the exit | 0.16 s | 0.12 s |

On a quieter Mac the boot of the amended build splits into the firmware, shim, GRUB and loading the 37 MB kernel and
37 MB initrd, 1.20 to 1.30 s from the framework's start to the kernel's, then 1.79 to 1.90 s from the kernel to the
agent's first answer, of which userspace is 1.67 s: cloud-init's single process and local stage 0.58 s, the network
to the DHCP answer, cloud-init's network stage 0.26 s with the SSH host keys 0.14 s, then `sysinit.target` and the
agent. Before, networkd's wait for the link-local address held `sysinit.target` 1.8 s more, and the agent answered
3.8 s after the kernel started.

A template made by an earlier build: each clone's agent updated itself at its first connection, within the second
its events name, and a run took 5.85 s (load 4 to 17), most of the difference being that template's DAD wait. Right
after the update the readiness check's lookup through `127.0.0.53` can meet the old agent's resolved drop-in before
the worker carries DNS to the new one, so the run warns "no name service: 127.0.0.53 failed (response code 2)", as
8 of the 20 Release runs of 2026-11-21 did on its template of 2026-11-14; no run on a template of its own build warned.

Not measured here: three runs at once (one guest at a time); a clone's worker peaked at 52 MiB of its 512 MiB on
2026-11-21.

## Amendments

- Point 7 is amended on 2026-11-19: a run's exit now waits for its clone's stop and delete
  ([ADR-0033](0033-clones-and-runs.md) point 7), so the median from command to exit includes the clone's shutdown.
- Point 2 is amended on 2026-11-22: the creation's seed also writes `/etc/sysctl.d/60-osmates-template.conf`,
  `net.ipv6.conf.en*.accept_dad = 0`, so a clone's Ethernet link skips duplicate address detection (RFC 4862 section
  5.4). networkd keeps a link unconfigured until its link-local address has left DAD, and cloud-init's network stage,
  `sysinit.target` and so the agent waited for that: 1.8 seconds of each run after the DHCP answer. Each clone has a
  MAC address of its own, so its link-local address is its own too. A template turned back into a machine keeps the
  file; a template made before this keeps the wait until it is made again.
- Point 7 is amended on 2026-11-22: a run's clone is turned off at once instead of shut down
  ([ADR-0033](0033-clones-and-runs.md) point 7, amended), the worker tries a booting guest's agent every 100 ms where
  it waited 500 ms between tries, and a run looks for the worker's verdict on the guest's network every 100 ms where
  it looked every 500 ms. A clone's per-boot script reloads systemd no more and its console script rebuilds no GRUB
  menu ([ADR-0090](0090-linux-machines-from-arm-disk-images.md) point 11 and
  [ADR-0073](0073-guest-disk-space-and-kernel-faults.md) point 7, amended), which took the guest's two vCPUs while
  its agent answered and the program ran: three reloads of 66 to 75 ms, 0.26 s from the first's start to the last's
  end, 3.6 s into a clone's boot, and about 0.35 s of `update-grub`. The two polls were not measured alone: a look
  comes on average half its interval after what it waits for, so each saves about 0.2 s, of the boot's 2.0 s cut (the
  rest is point 2's DAD wait) and of the program's 0.63 s cut (the rest is the reloads and the menu). The stop went
  from 2.72 s to 0.11 s. The target is met on a Mac that is not busy: 4.25 s on the Release build at load 5 to 13.
  Side by side with main at load 10 to 70 the median was 5.03 s (Measurements).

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
`DomainFuzzTests` (`template-seal-console`), `DisposableRunDiscardTests`,
`VirtualMachineSupervisorTests.readinessTakesTheVerdictSoonAfterItComes`,
`RunnerSilentStartTests.aBootingGuestsAgentIsTriedOften`, `CloudInitSeedTests.aBootThatFindsItsUnitsReloadsNothing`,
`CloudInitSeedTests.aCloneKeepsTheMenuItsSourceMade`, `IntegrationTests.TemplateForAgents`.
