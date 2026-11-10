---
status: accepted
date: 2026-10-28
---

# ADR-0105: The engine's TPM is a Command Response Buffer, except for Windows, which keeps the FIFO

## Context

The guest reaches a TPM 2.0 through an interface of the TCG PC Client Platform TPM Profile (PTP):

- FIFO: five localities, each with access, status and data registers; the command goes through the data FIFO.
- CRB, the Command Response Buffer: for each locality, its registers, a control area (request, status, cancel, start,
  interrupt enable and status, the buffers' size and address) and a buffer of up to 3968 bytes at offset 0x80.
  Software tells the two apart by `TPM_INTERFACE_ID` at offset 0x30.

The TPM2 table of the TCG ACPI Specification says how the OS starts a command: 6 through the FIFO, 7 through the
CRB's Start register, 2 and 8 through a `_DSM`, 11 an Arm SMC, 15 Arm FF-A.

ADR-0022 gave every engine machine the FIFO, start method 6, as QEMU's virt machine has. Since 2026-10-27 the
catalog's Debian 13 is Debian's `generic` image (ADR-0079 point 13). Its kernel, 6.12.113+deb13-arm64, builds
`tpm_crb` in and no `tpm_tis`, so the engine's `MSFT0101` had no driver and Linux no `tpm0`. The `genericcloud`
kernel and Ubuntu 26.04's 7.0 have `tpm_tis` and bound it.

- Linux: `tpm_tis` takes `MSFT0101` only with start method 6, and `tpm_crb` with any other. `tpm_tis` builds on x86 or
  with OF, which every arm64 kernel has, and binds `MSFT0101` through ACPI; `tpm_crb` needs ACPI. IMA selects `tpm_tis`
  on x86 and `tpm_crb` on every ACPI platform. Debian's generic arm64 flavour leaves `tpm_tis` out; its `cloud-arm64`
  flavour builds it as a module. With start method 7, `tpm_crb` uses the locality registers when the control area is
  0x40 past the start of the device's memory resource, readies and idles the TPM through the request register, writes
  Start and polls it, and uses no interrupt. On arm64 it copies the buffer with single loads and stores.
- Windows supports the FIFO, start method 6 of Microsoft's TPM 2.0 ACPI profile, and the CRB. Windows 11 on Arm runs
  on this engine's FIFO since it has the physical presence interface (ADR-0051). Its TPM driver reads and writes a
  CRB's buffer with load and store pair instructions, as posts to QEMU's mailing list report: a 2023 series adding a
  CRB to QEMU's Arm virt machine for Windows 11 on Arm, and a 2025 series on data aborts under Hypervisor.framework.
  Hypervisor.framework reports such a data abort without describing the access (ISV is 0). Neither series was
  merged.
- The engine serves a data abort from its syndrome and stops the machine when the syndrome does not describe the
  access. Hypervisor.framework maps guest memory by whole pages, and EDK2 writes commands at offset 0x80 of the
  register page, so the buffer cannot be RAM.
- Arm's Base Boot Security Requirements 1.4 ask a firmware TPM or TPM service for the CRB, and a discrete TPM that
  Non-secure software reaches for the FIFO.
- EDK2's ArmVirtQemu finds the TPM only by a device tree node compatible with `tcg,tpm-tis-mmio`, then reads
  `TPM_INTERFACE_ID` and drives the FIFO or the CRB. Its CRB path writes the command byte by byte at 0x80, writes the
  buffer's address and size registers with that address, starts it, and goes idle after each command. With the
  machine's ACPI tables in fw_cfg it hands the OS ACPI alone. The engine boots only firmware.
- EDK2 measures each ACPI blob it loads, and the table loader, into PCR 1. BitLocker on Windows machines binds PCR 7
  and 11 (ADR-0051).
- QEMU's CRB, x86 only, serves locality 0, a 3968-byte buffer at 0x80, no interrupt, and ignores writes to the
  interrupt enable register.
- libtpms advertises as its largest command and response the size `TPMLIB_SetBufferSize` sets, 4096 by default. The
  size is process-wide and outlives `TPMLIB_Terminate`, and libtpms writes a response into a 4096-byte buffer
  whatever it is.

## Decision

1. **The interface follows the guest.** A machine whose spec names Windows as its guest keeps the FIFO of ADR-0022
   as it was: the same registers, the TPM2 table with start method 6, `TPM0`'s 20 KiB, the device tree's `reg`, and
   libtpms' 4096-byte buffer. Every other machine with a TPM gets the CRB below. There is no setting.
2. **CRB registers.** One 4 KiB page at `0x0C00_0000`, locality 0 only:
   - `TPM_LOC_STATE` (0x00): register valid, the establishment bit at 1 as the FIFO has it, and locality 0 assigned
     once granted. `TPM_LOC_CTRL` (0x08) takes requestAccess and relinquish; seize and resetEstablishment change
     nothing. `TPM_LOC_STS` (0x0C): granted.
   - `TPM_CRB_INTF_ID` (0x30): CRB, version 1, locality 0 only, no idle bypass, CRB only, the selector on CRB; vendor
     and device `1014:0001` at 0x34, as the FIFO has. `TPM_CRB_CTRL_EXT` reads 0.
   - The control area at 0x40: request (cmdReady, goIdle), status (tpmIdle; tpmSts stays 0, since libtpms in failure
     mode answers `TPM_RC_FAILURE`), cancel, start. Interrupt enable and status read 0 and ignore writes. The command
     and response sizes read 3968 and their addresses `0x0C00_0080`; writes to them change nothing, so the TPM never
     reads or writes guest RAM.
   - The buffer, 0x80 to 0xFFF, holds the command and then the response.
   - Accesses of 1 to 8 bytes. No interrupt: `_CRS` has none.
3. **Flow.** cmdReady clears tpmIdle and goIdle sets it, at once. A write of 1 to Start, from the granted locality
   and with no command running, runs the command on the TPM's queue; Start reads 1 until the response is in the
   buffer. The command's length is the size in its header, from 10 to 3968 bytes, so libtpms answers a malformed
   one. A response longer than the buffer becomes `TPM_RC_FAILURE`, so its header never claims more than the buffer
   holds. A write of 1 to Cancel cancels the running command, and Cancel reads what was written until the guest
   writes 0. The buffer ignores writes while a command runs. A platform reset ends the grant, idles the TPM, clears
   the buffer and drops a response still to come.
4. **Buffer size.** `OSMatesTPM` sets libtpms' buffer before each `TPMLIB_MainInit`: 3968 bytes for a CRB, so
   `TPM_PT_MAX_COMMAND_SIZE` and `TPM_PT_MAX_RESPONSE_SIZE` read what the buffer carries, and 4096 for the FIFO.
5. **ACPI.** For a CRB: TPM2 revision 4, client, control area `0x0C00_0040`, start method 7, no parameters; `TPM0`
   keeps `MSFT0101`, `_UID` 0 and the physical presence `_DSM`, with the 4 KiB page as `_CRS`. The physical presence
   region stays at `0x0C00_5000` for both interfaces (ADR-0051 point 8).
6. **Device tree.** The node `tpm@c000000` keeps `tcg,tpm-tis-mmio` for both, with the interface's size: EDK2 finds
   the TPM by nothing else, and reads the interface from the TPM, as PTP has software do. No OS gets this tree: the
   engine boots only firmware, which hands the OS ACPI alone.
7. **Saved state.** A CRB saves the grant, tpmIdle, Cancel and the buffer, with libtpms' volatile state. A snapshot
   or a suspend waits for the command in flight, as before. A restore takes only a 3968-byte buffer and Cancel 0 or
   1, and a FIFO's state does not restore into a CRB or the reverse.
8. **Fuzzing.** The `tpm-crb` target runs a guest's register and buffer accesses, starts, cancels, resets and
   save-and-restore round trips against a stand-in TPM, with oversized answers among them.
9. **Not taken.**
   - The CRB for Windows too: every Windows machine would stop at its first TPM command, and neither a buffer read
     as memory (stores trap too) nor a buffer in RAM (EDK2's fixed offset) avoids it.
   - Emulating loads and stores whose syndrome does not describe the access: a walk of the guest's page tables and
     a decoder of A64 load and store instructions, an engine change of its own that no guest needs while Windows has
     the FIFO.
   - The FIFO for all, with the engine's tests on an image that has `tpm_tis`: the catalog's Debian keeps no TPM.
   - Both interfaces behind PTP's selector: the TPM2 table's start method fixes one per machine anyway.
   - Start methods 2, 8, 11 or 15, which need a `_DSM`, an SMC conduit or an FF-A partition; five localities, which
     only DRTM uses; PTP 1.07's chunks, which no driver here sends; a setting.

## Consequences

- Debian 13's `generic` kernel, and every arm64 kernel with `tpm_crb`, binds the TPM of an engine machine that is
  not Windows. A kernel with `tpm_tis` alone no longer does there.
- Windows machines see no change: the same tables and devices, so the same PCR 1, endorsement key and BitLocker, and
  the Windows base stays a base.
- On an engine machine that is not Windows, the TPM2 table and the DSDT change, so PCR 1 changes once; a LUKS policy
  with PCR 1 asks for its key once.
- A spec file whose guest is Windows names it, as it already must for a display scale and for Windows' servicing
  stops; one that does not gets a CRB and stops at Windows' first TPM command.
- A suspension or a snapshot with memory from before does not restore, as after any change to the engine (ADR-0093
  point 12); `vm stop --discard` boots the machine from its disk. Snapshots without memory revert.
- No command or response passes 3968 bytes on a CRB.
- The engine keeps two TPM interfaces. Windows moves to the CRB only with an engine that serves such loads and
  stores.
- A person who sets `ForceNoAcpi` at the shell of the firmware without Secure Boot gets a device tree whose TPM node
  names the FIFO binding over a CRB, and no TPM in Linux.

## Amendments

- Amends point 1 of [ADR-0022](0022-hypervisor-tpm.md): a machine whose guest is not Windows gets a CRB, start
  method 7; Windows keeps the FIFO, and the TPM has no interrupts with either. Adds the CRB's state to the
  saved state of [ADR-0064](0064-hypervisor-memory-and-suspend.md) and answers its open question about CRB
  state.

- Amends the TPM row of [ADR-0057](0057-device-ids.md)'s table: a CRB carries the same vendor and device in
  `TPM_CRB_INTF_ID`. Adds `tpm-crb` to point 7 of
  [ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md); `tpm-fifo` stays.
- 2026-11-10: points 1, 2, 5, 7 and 8 and the consequence on Windows machines, with the FIFO's interrupt of
  [ADR-0022](0022-hypervisor-tpm.md)'s amendment of that date. The CRB raises the same SPI 10, which `_CRS` lists too.
  - Point 1: Windows keeps the FIFO's registers, start method 6, `TPM0`'s 20 KiB, the device tree's `reg` and
    libtpms' 4096-byte buffer. Its `_CRS` and the device tree node gain the interrupt.
  - The consequence on Windows machines: their DSDT changes, so PCR 1 changes once. BitLocker's PCR 7 and 11, the
    endorsement key and the device list stay the same.
  - TPM_CRB_INT_ENABLE (0x50) takes globalInterruptEnable and the four causes. TPM_CRB_INT_STS (0x54) clears a bit
    written with 1. Only the granted locality writes them (PTP 7.2).
  - startInt follows each response in the buffer, a cancelled command's too. cmdReadyInt follows each cmdReady,
    which is done at once.
  - localityChangeInt and establishmentClearInt never happen: with locality 0 alone, TPM_LOC_STATE's activeLocality
    stays 0, and locality 0 cannot reset the establishment bit.
  - The CRB saves both registers, and a restore drives the line to its level.
  - Point 8: `tpm-crb` also writes TPM_CRB_INT_ENABLE and TPM_CRB_INT_STS, and checks the line against them after
    each command.
  - Linux's `tpm_crb` polls and uses none of it. PCR 1 changes once more on the machines that are not Windows.

Tests: `TPMCommandResponseBufferTests`, `TPMInterruptTests`, `DeviceStateTests`, `DeviceStateTests.restoresTheCRBWithItsResponse`, `DeviceStateTests.refusesACRBCaptureWhileACommandRuns`, `DeviceStateTests.refusesACRBStateItCannotHave`, `DeviceStateTests.refusesAnotherInterfacesState`, `ACPITablesTests.describesTheTPMsInterface`, `MemoryMapTests.describesTheTPMWithItsInterfacesSize`, `MachineStateTests.takesTheTPMsVolatileStateFromEitherInterface`, `TPMTests.advertisesItsBufferAsTheLargestCommand`, `IntegrationTests.HypervisorEngine.bootsLinuxWithSecureBootAndATPM`, `findsTheTPMInUbuntu`, `suspendsAndResumesLinuxWritingToItsDisk`.
