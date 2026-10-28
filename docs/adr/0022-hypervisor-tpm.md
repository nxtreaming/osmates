# ADR-0022: The Hypervisor.framework engine has a TPM 2.0 from libtpms behind the FIFO interface

- Status: accepted. Point 2 and the consequence on the physical presence interface are amended by
  [ADR-0051](0051-firmware-trust-setup-and-tpm-state.md): each state file has a header with its SHA-256, is checked
  before libtpms starts, and waits rather than fails when it cannot be saved; the TPM has QEMU's physical presence
  interface. Part 2 of [ADR-0064](0064-hypervisor-memory-and-suspend.md) saves the FIFO's state and libtpms' volatile
  state with a snapshot's memory, and starts a restored TPM with it. Point 1 is amended by
  [ADR-0105](0105-the-engines-tpm-is-a-crb-except-for-windows.md): a machine whose guest is not Windows gets a CRB,
  start method 7; Windows keeps the FIFO.
- Date: 2026-10-08
- Evidence: `IntegrationTests.HypervisorEngine` (Debian with Secure Boot and the TPM), `TPMTests`,
  `TPMInterfaceTests`, `ACPITablesTests`

## Context

Windows 11 needs a TPM 2.0 (ADR-0018). A TPM is a cryptographic device with state that must persist. QEMU runs the
TCG's reference implementation as libtpms (IBM, BSD 3-Clause), through swtpm. libtpms needs OpenSSL's libcrypto,
which macOS has no public copy of.

The guest reaches a TPM through an interface of the TCG PC Client Platform TPM Profile (PTP): FIFO or CRB. EDK2's
ArmVirtQemu finds the TPM only through a device tree node compatible with `tcg,tpm-tis-mmio`, the FIFO binding,
where QEMU's virt machine puts its TIS device; it then speaks FIFO or CRB as the device's interface identifier
says. A CRB device under that node would misdescribe the hardware to an OS that reads the device tree. Windows
supports the FIFO interface (ACPI start method 6), and runs on QEMU's virt machine with it.

Of Debian's builds of EDK2 for Arm, only the Secure Boot ones include the TPM 2.0 driver.

## Decision

1. **Interface.** A PTP FIFO interface for TPM 2.0 at `0x0C00_0000`, where QEMU's virt machine has its platform bus:
   five localities, the access, status, data and identification registers, 64-byte transfers, a dynamic burst
   count, and no interrupts. Commands run on a queue off the vCPU threads while the guest polls the status
   register. The device tree node is `tcg,tpm-tis-mmio`; ACPI has a TPM2 table with the FIFO start method and a
   `MSFT0101` device.
2. **TPM.** `OSMatesTPM` wraps libtpms with the `default-v1` profile for a new TPM. libtpms holds one TPM in a
   process, and a worker runs one machine. The state lives in the directory that the firmware boot names, in
   swtpm's file names (`tpm2-00.permall`), each written to a new file, flushed and swapped in. The TPM reports IBM,
   the maker of libtpms, as its vendor (`1014:0001`), as QEMU's does.
3. **Build.** `scripts/build-libtpms.sh` builds OpenSSL 3.5.9 (LTS) and libtpms 0.10.2 from release tarballs whose
   SHA-256 it pins, after their OpenPGP signatures were checked, into static libraries in an XCFramework that
   SwiftPM links as a binary target. It needs autoconf, automake and libtool. Make builds it before building or
   testing, and CI caches it by the script's hash.
4. **Firmware.** `FirmwarePackage.edk2SecureBoot` is Debian's Secure Boot EDK2 (`AAVMF_CODE.secboot.fd`) with the
   variable store that has Microsoft's 2011 keys enrolled (`AAVMF_VARS.ms.fd`). Machines with a TPM boot it. It has
   no UEFI shell.

## Consequences

- Debian's cloud image boots with Secure Boot through Microsoft's keys, EDK2 measures the boot into the TPM and
  hands Linux the event log, and Linux uses the TPM through ACPI.
- The TPM has no endorsement key certificate, physical presence interface or interrupts yet.
- Microsoft's 2023 keys are not enrolled, so media signed only with them do not boot yet (ADR-0018).
- A release must ship the licenses of OpenSSL (Apache 2.0) and libtpms (BSD 3-Clause) with the app.
- Snapshots of these machines will have to include the TPM state.
