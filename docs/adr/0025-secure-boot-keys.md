# ADR-0025: A machine's Secure Boot trusts its own platform key and Microsoft's certificates of 2011 and 2023

- Status: accepted. Point 2, the platform key of point 4 and the consequence on dbx are superseded by
  [ADR-0051](0051-firmware-trust-setup-and-tpm-state.md): the platform key is Microsoft's Windows OEM Devices PK, so
  OSMates makes none, db adds the Option ROM CA 2023, and dbx holds the arm64 revocations of Microsoft's firmware
  defaults. Point 3 is amended by ADR-0051 with those two certificates, in its table.
- Date: 2026-10-08
- Evidence: `FirmwareVariableStoreTests`, `PlatformKeyTests` (removed with ADR-0051), `FileMachineStoreTests`,
  `IntegrationTests.Windows` (opt-in); Debian 13 booting through shim with the store OSMates writes

## Context

Secure Boot keeps four variables: the platform key (PK), whose owner may change the key exchange keys (KEK), whose
owners may change the databases of what may run (db) and what may not (dbx). Debian's variable store for EDK2
([ADR-0022](0022-hypervisor-tpm.md)) has Debian's own key as PK and in KEK, and of Microsoft's certificates only
those of 2011: the KEK CA, the Windows Production PCA and the UEFI CA for other vendors' loaders. Microsoft's
certificates of 2011 expire in 2026, and what it signs from then on chains to those of 2023. A store with the old
ones alone does not boot media signed under the new ones only.

EDK2 keeps its variables in a firmware volume in flash, in the format of its `VariableFormat.h` and
`AuthenticatedVariableFormat.h`. It checks a signature when a variable is set at run time; what the store holds
when the machine starts is what the platform's maker put there.

## Decision

1. **Store.** `FirmwareVariableStore` reads the variables of an EDK2 flash image and writes them back into its
   store: the live variables only, each on a 4-byte boundary, erased flash after them, and everything outside the
   store as it was. It starts from the firmware package's own image, which already has the variables that turn
   Secure Boot on.
2. **Keys.** For a new machine the store gets:
   - PK: a self-signed X.509 certificate of an RSA-2048 key made for that machine, valid for 20 years. The
     private key is dropped. Nothing would sign with it: OSMates changes a machine's variables in the file, while
     the machine is off.
   - KEK: Microsoft Corporation KEK CA 2011 and Microsoft Corporation KEK 2K CA 2023, so that Windows keeps
     db and dbx current, as it does on a PC.
   - db: Microsoft Windows Production PCA 2011 and Windows UEFI CA 2023 for Windows; Microsoft Corporation UEFI
     CA 2011 and Microsoft UEFI CA 2023 for what Microsoft signs for others, Linux's shim among it.
   - dbx: as the firmware package has it, empty. The guest's own updates fill it.
   The Option ROM UEFI CA 2023 is left out: the machine has no option ROMs.
3. **Certificates.** The six are in the source, in DER, with their SHA-256 digests. They were taken from the
   links of Microsoft's Secure Boot key guidance and compared with github.com/microsoft/secureboot_objects, and
   those of 2011 with Debian's store:

   | Certificate | SHA-256 |
   | --- | --- |
   | Microsoft Corporation KEK CA 2011 | `a1117f516a32cefcba3f2d1ace10a87972fd6bbe8fe0d0b996e09e65d802a503` |
   | Microsoft Corporation KEK 2K CA 2023 | `3cd3f0309edae228767a976dd40d9f4affc4fbd5218f2e8cc3c9dd97e8ac6f9d` |
   | Microsoft Windows Production PCA 2011 | `e8e95f0733a55e8bad7be0a1413ee23c51fcea64b3c8fa6a786935fddcc71961` |
   | Microsoft Corporation UEFI CA 2011 | `48e99b991f57fc52f76149599bff0a58c47154229b9f8d603ac40d3500248507` |
   | Windows UEFI CA 2023 | `076f1fea90ac29155ebf77c17682f75f1fdd1be196da302dc8461e350a9ae330` |
   | Microsoft UEFI CA 2023 | `f6124e34125bee3fe6d79a574eaa7b91c0e7bd9d929c1a321178efd611dad901` |

4. **Where.** `FileMachineStore` writes the store when it stages a Windows machine
   ([ADR-0024](0024-windows-machines.md)). The platform key is made with Security's `SecKey`, and its certificate
   is encoded by hand, as Security has no call that issues one.

## Consequences

- Windows media signed under the certificates of 2023 boots, and so does what was signed under those of 2011.
- No key of Debian's or of OSMates' can change what a machine trusts at run time. Microsoft's can, which is what
  lets Windows revoke a boot loader.
- OSMates carries Microsoft's certificates, and must add the ones that follow them.
- dbx starts empty: a boot loader Microsoft has revoked runs until the guest applies the revocation.
