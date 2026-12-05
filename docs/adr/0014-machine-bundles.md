---
status: accepted
date: 2026-10-07
---

# ADR-0014: Each machine is a bundle in a library that osmatesd owns

## Context

Until now a machine existed only as a `VirtualMachineSpec` that a client sent with `start`, and its disk was
whatever file the spec named. Machines need to persist: created once from an image, started and stopped
by name, snapshotted (ADR-0013) and cloned.

Machines on Virtualization.framework need the same few things from their files:

- **One folder per machine** that keeps its configuration, disk, EFI variable store and logs.
- **The machine identifier and the EFI variable store are created once and kept.** Without a kept identifier the
  guest sees a new machine on every boot; a recreated variable store loses the boot entries.
- **A clone gets a new identity.** A clone that keeps the identifier and the MAC address looks like the same machine
  as its source to the network and the guest.
- **The configuration carries a version.**

## Decision

1. **Library.** Machines live in `~/Library/Application Support/OSMates/Machines/`. `osmatesd` is the only process
   that creates, changes or deletes a bundle. A worker reads the bundle of the machine it runs and writes only the
   files that belong to the running machine: the disk, the EFI variable store, the serial log and saved state.
2. **Bundle.** Each machine is a folder named `<identifier>.osmate`, so that renaming a machine moves nothing:

   ```
   <identifier>.osmate/
     config.json               version, name, resources, devices, MAC address, the image it came from, the guest account
     machine-identifier.bin    VZGenericMachineIdentifier.dataRepresentation
     nvram.bin                 the EFI variable store
     disk.img                  the root disk: a RAW sparse file
     cidata.iso                the cloud-init NoCloud seed (ADR-0015)
     serial.log                the guest's virtio console
   ```

   Later decisions add `state.vzvmsave` and `snapshots/` (ADR-0013). When the app shows machines, it will
   declare a `com.osmates.machine` type that conforms to `com.apple.package`, so that Finder shows a bundle as one
   item.
3. **Identity.** The engine creates `machine-identifier.bin` and `nvram.bin` when it first starts the machine, and
   reuses them afterwards. That keeps Virtualization.framework out of the daemon. The MAC address is chosen when
   the machine is created and kept in `config.json`. A clone gets a new identifier and a new MAC address, and keeps
   the variable store.
4. **Configuration.** `config.json` is a versioned Codable value, `MachineConfiguration`, in the domain. Each new
   version comes with a migration from the one before, and loading runs them in order. A bundle with a newer
   version than this OSMates knows is refused rather than loaded, so that an older OSMates never rewrites it and
   drops what it does not understand. Files are written to a temporary name and renamed into place.
5. **Starting.** A client starts a machine by name or identifier. The daemon loads its configuration and turns it
   into the `VirtualMachineSpec` that the worker receives, with the bundle's file URLs. Starting from a spec file
   stays for tests and probes.

## Consequences

- Machines survive restarts of the daemon and of the Mac, and agents can create and start them by name.
- A bundle can be copied or backed up as one item. Moving it to another Mac keeps its identity, which is what a
  user expects from a copy, but a copy running next to its original needs `clone`.
- The daemon serialises changes to the library, so two clients cannot create the same name at the same time.

## Amendments

- Amended by [ADR-0047](0047-library-window-and-machine-creator.md): a bundle keeps `thumbnail.png`, a
  creation's staging bundle its `creation.json`, and point 2's package type is deferred.
- Point 2 is amended by [ADR-0056](0056-ssh.md): a bundle keeps `ssh/`, the machine's SSH key and its guest's
  pinned host keys.
- A staging bundle keeps `worker.lock` while its installation runs
  ([ADR-0063](0063-creation-workers-end-with-creation.md)).
- Point 1 is amended by [ADR-0065](0065-windows-clock-keeps-local-time.md): a worker also writes the machine's
  `clock`.
- Point 2 is amended by [ADR-0079](0079-snapshots-and-machine-settings.md): `config.json` has `snapshotPolicy`
  and a macOS machine's `requirements`, and a snapshot keeps `screen.png` and its origin, hardware and whether
  it is kept.
- Point 2 is amended by [ADR-0084](0084-port-forwards-through-the-guest-agent.md): `config.json` has
  `forwards` when the machine has any.
- Points 2 and 4 are amended by
  [ADR-0088](0088-growing-machine-disks-and-guest-volumes.md): `config.json`'s `diskSize`
  is the disk image's size, `partitionGrowth` records a growth the guest has yet to make, and a macOS disk's
  growth leaves `.disk.img.growing` while it works.
- Points 1 and 2 are amended by [ADR-0064](0064-hypervisor-memory-and-suspend.md): a bundle keeps
  `suspended/`, a suspended machine's saved state with `suspension.json`, which its worker writes and deletes.
- Amended by [ADR-0093](0093-daemon-updates-restore-running-machines.md): the worker of
  a running library machine keeps `worker.lock`, which names its process, build and machine, and a bundle may
  contain `after-update.json`; clones and snapshots leave both out.
- Points 2 and 4 are amended by [ADR-0094](0094-snapshots-before-machine-version-changes.md):
  `config.json` has `lastBuild`, the build of OSMates that made, last started or last reverted the machine,
  and from the first release on its version moves only for a change the release before cannot read and
  rewrite, with a line under Changed in that release's text.
- Point 2 is amended by [ADR-0096](0096-machines-keep-their-processor-model.md): an
  engine machine's `config.json` has `processor`, its maker, name, speed and MIDR_EL1, written when it is
  made, and a snapshot's hardware keeps it.
- Point 2 is amended by
  [ADR-0114](0114-windows-driver-updates-and-display-recovery.md):
  `config.json` has `windowsDrivers`, the app's Windows driver set the guest got, and `windowsDriversUndone`,
  a set a revert took away.
- Point 1 is amended by
  [ADR-0147](0147-importing-machines-and-exporting-disks.md)
  on 2026-11-03: an imported machine's bundle keeps `disk-2.img` and on for the disks its import brought,
  which `config.json` lists as `dataDisks`, and an export's clone, `.export-<job>.img`, only between its clone
  and its unlink.
- Points 1 and 2 are amended by [ADR-0159](0159-machine-libraries-on-any-volume.md) on 2026-11-09: a library is on the startup volume in Application Support or
  in the `OSMates Machines` folder of any other APFS volume, a bundle counts only under its identifier's name in the
  library that holds it, and the app exports point 2's `com.osmates.machine`.
- Point 4 is amended by [ADR-0133](0133-macos-snapshots-before-os-updates.md) (2026-11-10): `config.json` has
  `macOS`, a macOS machine's version as its agent last reported it and what Software Update last offered it.
- Point 2 is amended by [ADR-0172](0172-firmware-updates-between-bitlocker-suspend-and-resume.md) (2026-11-10): `config.json` has `firmware`, the version and
  SHA-256 of a Windows machine's `firmware.fd`.
- Points 2 and 4 are amended by [ADR-0235](0235-machine-names-and-host-names.md) on 2026-12-05: `config.json` holds `hostName` beside `name` and is version 2;
  its migration from version 1 takes the name as the host name, and the volumes' registry and a template image's
  config run it too.
