---
status: proposed
date: 2026-11-10
---

# ADR-0172: A Windows machine's firmware is updated between a BitLocker suspend and resume, and its Secure Boot store stays Windows'

## Context

- Each Windows bundle keeps the `firmware.fd` copied at its creation from Debian trixie's newest `qemu-efi-aarch64`
  ([ADR-0051](0051-firmware-trust-setup-and-tpm-state.md)). Debian's EDK2 fixes reach only new machines, and nothing
  records which build a machine has.
- The code and the variables are separate 64 MiB banks: `firmware.fd` at 0 and `nvram.bin` at `0x0400_0000`. A
  snapshot holds the disks, the variables, the TPM state and the clock, not the firmware.
- BitLocker seals to PCR 7 and 11 when it can bind Secure Boot, as on these machines. EDK2 measures into PCR 7 the data
  of SecureBoot, PK, KEK, db and dbx (dbt when present) as `UEFI_VARIABLE_DATA`, a separator, then each db entry that
  verified an image. Attributes, timestamps and where a variable sits in the store are not measured. Microsoft: binding
  PCR 7 "reduces the likelihood of BitLocker starting in recovery mode as a result of firmware and image updates", a
  policy may still bind other PCRs, a UEFI firmware upgrade is a recovery cause, and for planned upgrades recovery "can
  be avoided by temporarily suspending BitLocker protection".
- On 2026-10-13 the same certificates written from the host in OSMates' order asked for the recovery key, since
  Windows had appended its 2023 certificates in its own order. With `Suspend-BitLocker -RebootCount 1` first the
  machine unlocked by itself. Windows' own KEK and db update resealed (event 793).
- WMI's `Win32_EncryptableVolume` has `DisableKeyProtectors(DisableCount)` for the OS volume, which leaves the key
  in the clear on the disk for that many restarts, and `EnableKeyProtectors`, which "also refreshes these protectors
  so that the TPM validates against the current startup services". `GetProtectionStatus` reads 0 for a volume still
  encrypting, and ADR-0088 measured C: at 88% with its TPM protector after a growth. `GetSuspendCount` answers
  `ERROR_NOT_SUPPORTED` when the volume is not suspended. `manage-bde` and `Suspend-BitLocker` call the same methods;
  their text is translated, WMI's codes are not.
- Windows machines run with hibernation off, and the agent's power off is a full shutdown, so a stop and a start are a
  cold boot ([ADR-0043](0043-shared-folders.md)).
- Only an agent of the app's build serves requests ([ADR-0040](0040-guest-agent-updates-itself.md)), so a method the
  agent adds reaches every guest once its agent updated.

## Decision

1. **The store stays Windows'.** OSMates writes `nvram.bin` only when it makes a machine, and never writes PK, KEK, db
   or dbx of a machine that exists. With Microsoft's PK, Windows applies Microsoft's KEK, db and dbx updates and reseals
   BitLocker itself. Snapshot, revert, clone and a moved bundle copy the file whole, and a firmware update leaves it
   alone. A host write would move PCR 7 exactly when it changes one of those variables' data, the order of entries
   included, so no path of OSMates does.
2. **The record.** `config.json` has `firmware` {version, sha256}, written at a creation, at an import of a Windows
   machine and at an update. Absent is unknown. A snapshot records the build its `firmware.fd` is: the update's own
   snapshot records `from`, absent when config.json names a build that is not the file's digest.
3. **By request, the person's.** `osmates vm update-firmware <machine> [--without-agent] [--json]` and **Update
   Firmware…** in Machine Settings > Hardware, for a stopped library Windows machine that is not temporary, suspended,
   a template or busy. The job takes what a creation gets: Debian trixie's newest EDK2, or the newest cached build
   offline. When its SHA-256 is `firmware.fd`'s, the job records the build and changes nothing else. Agents are refused
   as for a compaction (`Updating a machine's firmware`), and no MCP tool runs it. No update runs by itself or with an
   OSMates update.
4. **Refusals first.** In the machine's settings turn, before anything changes: not Windows, temporary, a template,
   running or paused (with the action to shut it down), suspended, held by another osmatesd, or busy. After the fetch:
   code that is not exactly 64 MiB, and a template whose layout differs from `nvram.bin`'s (file size, the firmware
   volume's length, header and block map, the store's offset and size, the fault-tolerant working block's offset and
   write queue), read from headers only. No store is migrated.
5. **What Windows is asked.** The Windows agent's `bitlocker/status`, `bitlocker/suspend` {reboots} and
   `bitlocker/resume` read the `Win32_EncryptableVolume` of VolumeType 0 through WMI as LocalSystem, on a thread of
   their own in the multithreaded apartment, with packet privacy set on each proxy. A volume that is not fully
   decrypted, has a protector of type 1, 4, 5 or 6 and has no suspend count gets `DisableKeyProtectors(1)`, whatever its
   protection status, and must then read a suspend count of 1. A volume already suspended is left as the person set it.
   One without BitLocker, encryption or a TPM protector needs nothing. A refused call is an error with the method and
   its code. The other agents answer these methods with `-32007`.
6. **Order.** Snapshot "Before firmware <version>" of the stopped machine, with its `firmware.fd`, before any boot;
   start without a window; wait for the agent of the app's build; suspend; stop as `vm stop` does; swap `firmware.fd`
   alone (an APFS clone of the cache's code, `RENAME_SWAP`, the cache's 0444 mode kept) and record it; start; wait;
   resume, which must leave a TPM protector and no suspend count; stop. The job's starts run no driver pass and take no
   snapshot of [ADR-0094](0094-snapshots-before-machine-version-changes.md): the job's own snapshot holds that state.
   With `--without-agent`, the snapshot and the swap only.
7. **The worker's wait.** While the agent is silent the worker reads the screen every 5 seconds. "BitLocker" anywhere
   is BitLocker's screen before Windows runs, since Windows does not translate the name; a stop code ends the wait;
   update work extends it from 10 to at most 30 minutes. These calls are worker requests that only osmatesd sends.
8. **Failures say what is left.** The job leaves the machine stopped. No agent (with the minutes it waited), a stop
   code, BitLocker's screen before the suspension, or a refusal: the firmware stays and the actions are to update
   without asking Windows and to start. A status that cannot be read after the suspension, or a restart in Windows
   after it that Windows does not suspend again, is a refusal, and the job resumes what it suspended. Once the stop
   after the suspension began, the job always boots once more and resumes, a cancel included, on the old firmware when
   the swap failed. A boot that does not reach the agent after the swap fails with the snapshot to revert to, and where
   a recovery key saved to a Microsoft account is. A resume Windows refuses says the key is unprotected until
   protection resumes in Windows. A step of OSMates' own that fails from the swap on (the swap, the record, a start or
   a stop) says whether `firmware.fd` changed, whether BitLocker waits for Windows' next start, and the snapshot.
9. **Snapshots hold the firmware.** `commitSnapshot` clones `firmware.fd` into every snapshot of a bundle that has one,
   a running machine's too. A revert and a clone of a snapshot take the snapshot's file and record when it holds one,
   and keep the machine's otherwise.
10. **Events and audit.** `firmwareUpdateStarted`, `firmwareUpdated(from, to, bitLocker)` once `firmware.fd` changed,
    whatever fails after, and `firmwareUpdateEnded`; `MachineInfo.firmwareUpdate` names the job and `firmwareOffered`
    the build a new machine gets, from a listing of the image cache alone
    ([ADR-0124](0124-machine-listing-storage-accounting-and-backups.md)).
    The trail records the request with `withoutAgent`, the event, and the job's end with the builds, the snapshot and
    the BitLocker step.
11. **Untrusted guest.** Answers are codes and counts in Microsoft's ranges (conversion 0 to 5, protection 0 to 2,
    suspend count 0 to 15), else the connection closes. An error's reason is guest text. A guest that lies gets its own
    recovery prompt and nothing else from the host, which sends only the integer 1.

## Consequences

- Debian's EDK2 fixes reach existing Windows machines when the person asks, with BitLocker unlocking through it.
- An update costs a snapshot and two boots, about 5 minutes. The drive's key is in the clear on its disk from the
  suspension to the resume, longer only if osmatesd or the Mac stops in between, until Windows' next start uses the
  count.
- Each snapshot of a Windows machine holds a 64 MiB `firmware.fd`, a clone on APFS that takes no blocks.
- A machine whose drive needs a PIN or a startup key waits at BitLocker's screen at the job's first boot. It is turned
  off there and the person suspends BitLocker in Windows before an update without asking Windows.
- Windows remains the only one that changes a machine's Secure Boot keys after its creation.
- A snapshot taken before this change has no `firmware.fd`: a revert to it keeps the machine's current firmware, and
  restoring its memory after an update is refused as saved with other firmware.
- Debian could publish a trixie EDK2 whose store is laid out otherwise; the update refuses it until a migration is
  designed.

## Alternatives

- Rewriting the store from OSMates' lists, or re-enrolling keys with an update: PCR 7 changes whenever Windows' order
  differs, and a dbx written from the host can refuse a boot manager the guest still uses.
- Predicting PCR changes and suspending only when the profile covers them: the profile is Windows' and policy's.
- Updating a running machine: the snapshot would follow the suspension and keep the key in the clear for as long as it
  is kept, and Machine Settings changes hardware only while a machine is stopped.
- Updates at the next start or with an OSMates update: the person's start would take two more boots, or the key would
  wait in the clear while the machine sits stopped.
- `RebootCount 0`: a job cut before its resume would leave the key in the clear until someone resumes.
- Deciding on `GetProtectionStatus`: a volume still encrypting reads 0 with its TPM protector in use.
- `manage-bde` or `Suspend-BitLocker` in a process: their output is translated.
- A guest request for the suspension: any client could send it.
- A `revert` action by name: two updates to one build leave two snapshots of that name, so the action carries the id.

## Amendments

- Point 1 is amended by [ADR-0193](0193-accelerated-gpu-on-the-engine.md) point 11 on 2026-11-12: a Debug build writes
  one variable of a machine that exists, `SecureBootEnable`, into the store of a shut-down Windows clone that the
  person turns Secure Boot off or on for, so that a test-signed driver loads. PK, KEK, db and dbx stay as Windows left
  them. A Release build never writes it.

Tests: `FirmwareUpdateTests`, `GuestBitLockerTests`, `FirmwareVariableStoreTests.readsTheLayoutFromHeadersOnly`,
`FirmwareVariableStoreTests.tellsLayoutsApartAndSaysHow`, `FileMachineStoreTests.replacesTheFirmwareAlone`,
`FileMachineStoreTests.aSnapshotHoldsTheFirmwareAndARevertBringsItBack`,
`FileMachineStoreTests.aCloneOfASnapshotTakesItsFirmware`, `VirtualMachineSupervisorFirmwareUpdateTests`,
`GuestAgentClientTests.readsSuspendsAndResumesBitLocker`,
`GuestAgentClientTests.closesTheConnectionOnBitLockerOutOfShape`, `AgentOperationTests`,
`MachineSettingsModelTests.updatesWithoutTheAgentAndFollowsTheJob`, `VirtualMachineRunnerTests.readsBitLockersScreen`,
`VirtualMachineRunnerTests.updateWorkKeepsTheWaitGoingToTheLongest`, `UpdateFirmwareCommandReferenceTests`, the fuzz
target `variable-store-layout`, the agent's `bitlocker::tests`, `IntegrationTests.Windows` step `firmware-update`.
