# Spike S6: Windows 11 on QEMU with HVF, without bypasses

- Date: 2026-10-07
- Host: macOS 27.0 (26A428), Apple M4 Pro with 24 GB; QEMU 11.1.2 and swtpm 0.10.2 (libtpms 0.10.2) from
  Homebrew, for the spike only
- Guest: Windows 11 Pro on Arm, build 26300.9457, from `Windows11_Client_arm64_en-us_26300_9457.iso`
  (8,528,523,264 bytes, SHA-256 `8992f2d2cfd2fa647e579e9eb31fc21f34da8333c29b6170fde17d2ed6623e9c`), downloaded
  from Microsoft's Windows 11 on Arm page. The hash was not compared with Microsoft's published list.
- Repeatable check: probes in [`probes/s6`](probes/s6). There is no automated test: QEMU is not part of the
  product, and the Windows engine (phase 4) will need its own.
- Decision: none yet. The results are inputs to the Windows engine (phase W1).

## Question

The research chose a Windows engine of OSMates's own on Hypervisor.framework, and asked for the guest side to be
proven first on QEMU with HVF, which already exists (phase W0, §13 Q6):

- Does Windows 11 Setup accept an HVF vCPU without any bypass (no `LabConfig`, no `BypassNRO`), given UEFI,
  Secure Boot, TPM 2.0, 4 GB of memory, 2 vCPUs and 64 GB of disk?
- Does Windows accept a TIS TPM, which is the only TPM QEMU offers on its `virt` machine, instead of CRB?
- Does an unattended install work with documented answer-file settings only?
- Does emulated USB keyboard and pointer input reach the screens that input from inside the guest cannot: sign-in,
  the Ctrl+Alt+Del screen and the UAC secure desktop?

## Method

- **Machine.** QEMU `virt` with HVF and the host CPU:
  - 4 vCPUs and 8 GiB of memory;
  - a 64 GiB NVMe disk (qcow2);
  - ramfb for the display;
  - xHCI with a USB keyboard and a USB tablet;
  - the ISO and a second ISO holding `autounattend.xml`, both as USB mass storage;
  - virtio-rng;
  - no network card.

  Every device has an inbox Windows driver, so Setup needs no extra driver.
- **TPM.** swtpm (libtpms) provides TPM 2.0 through `tpm-tis-device`.
- **Firmware.** `AAVMF_CODE.ms.fd` and `AAVMF_VARS.ms.fd` come from Debian's `qemu-efi-aarch64` 2024.08-4, fetched
  from snapshot.debian.org and checked against the archive's SHA-1. They are edk2 with Secure Boot and Microsoft's
  2011 keys enrolled.
- **Answer file.** Only settings documented in the Windows unattend reference:
  - disk layout (EFI, MSR, Windows);
  - the Pro image, with its published KMS client setup key;
  - EULA accepted, OOBE pages hidden;
  - one local administrator.
- **Control and observation.** Input and screenshots go through QMP:
  - `send-key` for keys;
  - `input-send-event` for absolute pointer events;
  - `screendump` for screenshots.

  A small Vision program reads the text on each screenshot. The checks inside Windows are commands typed through
  the same keyboard.

## Results

### Firmware under HVF

| Firmware | Under HVF | Under TCG |
|---|---|---|
| QEMU's bundled `edk2-aarch64-code.fd` (edk2-stable202408, no Secure Boot) | Boots | — |
| Debian 2026.08+ds-2 (sid), Secure Boot and plain builds | Stops after "Start boot option": the vCPU waits in `wfi` forever | — |
| Debian 2025.02-8+deb13u1 (trixie), Secure Boot build | Stops the same way | Boots |
| **Debian 2024.08-4, Secure Boot build** | **Boots; used for the install** | — |

Removing the TPM, the install media or the network card, adding virtio-rng, or giving the machine 4 GiB did not
change the stall. Under TCG the firmware first tried to boot from QEMU's default network card, which is why the
launcher passes `-nic none`. The cause of the stall in newer edk2 builds was not found.

### Setup's requirement check

- **Without Secure Boot** (QEMU's bundled firmware), Setup stopped with "This PC doesn't currently meet Windows 11
  system requirements" and gave one reason: "The PC must support Secure Boot."
- **With the Secure Boot firmware**, Setup went on without a prompt.

So the check runs on the HVF vCPU and passes everything else: the processor, the TIS TPM, memory and disk. No
bypass was needed or used.

### Install

The unattended install went from boot to the lock screen in 28 minutes, from screenshots taken every minute:

- "Installing Windows 11", from the start to 76% at 25 minutes;
- after a restart, "Installing … Please keep your computer on" for 2 minutes;
- then the lock screen. No OOBE page appeared in the screenshots, as the answer file asked.

The first sign-in reached the desktop in 35 seconds. The installed system took 15.5 GB of the disk image.
`shutdown /s` stopped the machine in 20 seconds.

### Input at the protected screens

| Screen | Input through USB HID | Result |
|---|---|---|
| Lock screen | Space | Password field for `osmates` |
| Sign-in | typed the password, Return | Signed in |
| Desktop | Ctrl+Alt+Del | Secure attention screen: Lock, Switch user, Sign out, Change a password, Task Manager |
| Desktop | Win+R, `cmd`, Ctrl+Shift+Enter | UAC prompt on the secure desktop: "Windows Command Processor, Verified publisher: Microsoft Windows" |
| UAC prompt | Alt+Y | "Administrator: C:\WINDOWS\system32\cmd.exe"; `whoami /groups` lists `Mandatory Label\High Mandatory Level` |
| Desktop | Absolute click at (260, 577) | The pointer landed on the Task View button and opened it |
| Desktop | Right-click on a notification-area icon | Its context menu opened |

`screendump` captured the UAC secure desktop like any other screen, because it reads the framebuffer, not a
desktop inside Windows. The OCR read every screen well enough to tell them apart and to read command output.

Two mishaps came from the guest, not the input path:

- the Run box holds at most 259 characters and cut off a longer command;
- a OneDrive window took the focus and received typed text.

Once, a Return sent right after a long typed line in PowerShell did not run it, and pressing Return again did; the
cause was not found. Agents should check the screen after acting, as the computer-use loop already does.

### Secure Boot and TPM inside Windows

- **Secure Boot.** `Confirm-SecureBootUEFI` returned `True`.
- **TPM.** `tpmtool getdeviceinformation` reported:
  - TPM present, version 2.0, manufacturer IBM (libtpms), firmware 8228.293.18.0, spec 1.83;
  - ready for storage, not ready for attestation (no EK certificate);
  - no PPI version;
  - BitLocker PCR7 binding possible.

  Plug and Play lists "Trusted Platform Module 2.0" (`ACPI\MSFT0101`) as working.
- **`Get-Tpm`** failed: "An internal error has occurred within the Trusted Platform Module support program
  (0x80284001)". The cause was not investigated; the missing PPI is a candidate.
- **PPI.** QEMU refuses to start with the TIS device's default `ppi=on`: `HV_BAD_ARGUMENT` from HVF. The PPI region
  is not aligned to the host's 16 KiB pages. QEMU's `virt` machine has no CRB device
  (`tpm-tis-device` and `tpm-tis-i2c` only), so CRB could not be tried here.

### Secure Boot keys

| Variable store | Certificates | Result |
|---|---|---|
| Debian 2024.08 `AAVMF_VARS.ms.fd`, used for the install | KEK CA 2011, Windows Production PCA 2011, UEFI CA 2011, dbx; no 2023 certificates | Installs and boots. Windows had not added the 2023 certificates by the end of the spike |
| A variable store with the 2011 and 2023 certificates, with the same 2024.08 firmware, booting the installed disk through an overlay | The 2011 certificates and Windows UEFI CA 2023, KEK 2K CA 2023 | Boots once the Windows boot manager is started from the firmware shell (the new store had no boot entry). `Confirm-SecureBootUEFI` is `True`; `db` and `KEK` hold both 2011 and 2023 certificates |

## Conclusions

1. **Go for the guest side, without bypasses.** Windows 11 on Arm installs unattended on an HVF vCPU with Secure
   Boot and TPM 2.0, using documented answer-file settings only. Setup's check does run: it refused the machine
   without Secure Boot and accepted it with Secure Boot.
2. **Emulated HID input reaches every protected screen.** Input from the host reached sign-in, Ctrl+Alt+Del and
   the UAC secure desktop, and framebuffer capture saw them. Software input inside the guest cannot do this (UIPI). The Windows engine should give agents the same USB keyboard and tablet, and capture from its
   scanout.
3. **TIS is enough for Windows, with caveats.** A TIS TPM without PPI satisfies Setup, BitLocker's PCR7 binding
   and storage use. For its own engine, OSMates should still prefer CRB, as the research proposed. If it uses TIS,
   the PPI region must be placed on a 16 KiB boundary. Either way the engine needs:
   - checks with `Get-Tpm`;
   - an EK certificate, for attestation.
4. **Firmware is a real risk.** edk2 builds after 2024.08 stall under HVF on this host, while the same builds run
   under TCG. The Windows engine must pin a firmware build and test each update. Before W1 the cause should be
   found, because the engine will run its own firmware build.
5. **Secure Boot 2023 works.** A store with the 2011 and 2023 certificates boots Windows under Secure Boot. The
   research's plan holds: enroll both sets offline in the store that OSMates creates.

## Follow-up work

- **Firmware stall.** Find the edk2 change after 2024.08 that stalls under HVF. Then report it upstream, or pin a
  build.
- **TPM.**
  - Find the cause of `Get-Tpm`'s 0x80284001 (PPI or something else).
  - Provision an EK certificate with `swtpm_setup`, and check attestation readiness.
- **Rest of W0, not covered here:**
  - virtio-win drivers (network, virtio-serial for the agent, viogpudo for resizing the 800×600 display);
  - enrolling Microsoft's `secureboot_objects` in a fresh store;
  - the 26H2 release ISO checked against Microsoft's hashes;
  - nested virtualization (§13 Q6).
- **Tools.** Remove QEMU and swtpm from the host when the spike's machine is no longer needed (see the probes'
  README).
