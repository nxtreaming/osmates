---
status: accepted
date: 2026-11-10
---

# ADR-0167: A Linux machine starts with Secure Boot when its boot loader is signed with Apple's default keys

## Context

- macOS 27 gives `VZEFIVariableStore` Secure Boot calls ([ADR-0003](0003-macos-27-minimum.md)):
  `enrollDefaultSecureBootSignatures()` adds "Microsoft Key Exchange Keys, UEFI CA signatures, and the latest UEFI
  revocation list" to KEK, db and dbx, "This allows Microsoft-signed Linux distributions to boot with Secure Boot
  enabled"; `enableSecureBootUsingDefaultPlatformKey()` writes "an Apple-managed Platform Key", sets SetupMode to 0 and
  turns Secure Boot on; `disableSecureBoot()` turns it off "without modifying the applied configuration";
  `resetSecureBoot()` clears the keys into Setup Mode; `isSecureBootEnabled` and `enrolledSecureBootSignatures` read
  the store.
- On macOS 27.0.1, a new store reads off with empty lists. The default enrollment writes, as the store reads back:

  | Variable | Content |
  | --- | --- |
  | KEK | Microsoft Corporation KEK CA 2011, Microsoft Corporation KEK 2K CA 2023 |
  | db | Microsoft Corporation UEFI CA 2011, Microsoft UEFI CA 2023 |
  | dbx | the 26 arm64 hashes of [ADR-0051](0051-firmware-trust-setup-and-tpm-state.md) |

  A second enrollment adds nothing. Turning Secure Boot on without enrolling gives an empty db, which starts nothing.
  The calls need no entitlement and take milliseconds. A store cut short fails every call with
  `VZErrorEFIVariableInaccessible`, and after that every store call of the framework in the same process fails. A
  worker reads only its own machine's store, once per start, and its machine runs in the framework's own process.
- The catalog's loaders, `\EFI\BOOT\BOOTAA64.EFI`, are shims: Debian 13's (shim 16.1) carries two signatures, one under
  each UEFI CA; Ubuntu 26.04's (15.8) one under the 2011 CA; Fedora 44's (16.1) one under the 2023 CA. Microsoft
  Corporation UEFI CA 2011 expired on 2026-06-27, and the firmware checks no validity period. Images from a URL or a
  file ([ADR-0090](0090-linux-machines-from-arm-disk-images.md)) carry loaders of their own: a shim, as openSUSE's and
  Rocky's images are expected to, though no test here checks them, or an unsigned loader, such as Alpine's Limine.
- EDK2's image verification takes a PE image when a WIN_CERTIFICATE of PKCS#7 signed data holds the image's
  Authenticode digest, its signer's signature verifies, the signer chains to a db certificate, and neither the digest
  nor a signer is in dbx. Security framework's `CMSDecoder` does not decode Authenticode's content, an
  `SpcIndirectDataContent` sequence where CMS expects an octet string.
- A kernel started under Secure Boot on these distributions locks down: no unsigned modules, DKMS ones included.
  OSMates' guest side loads only the distribution's own vsock module. A guest that restarts stops the machine
  ([ADR-0073](0073-guest-disk-space-and-kernel-faults.md)).
- A Linux machine's store, `nvram.bin`, is made at its first start by the configuration builder; a snapshot copies it
  and a revert puts it back ([ADR-0079](0079-snapshots-and-machine-settings.md)).

## Decision

1. **Calls.** OSMates uses only `enrollDefaultSecureBootSignatures()`, `enableSecureBootUsingDefaultPlatformKey()`,
   `disableSecureBoot()` and the two reads. It holds no Secure Boot key and no list of its own.
   `SecureBoot.virtualizationSignatureDatabase` names the db above, which the boot check trusts;
   `IntegrationTests.SecureBootStore` holds it and the KEK against what the framework enrolls, so that a macOS update
   that changes them fails that suite and this table follows.
2. **The setting.** `secureBoot` in a Linux machine's `config.json`, and in a spec's `uefi` boot:
   - absent: OSMates never reads or writes the store, as before this decision;
   - `true`: on;
   - `false`: off.

   `MachineSettingChange.secureBoot` writes `true` or `false` while the machine is shut down, through `vm set
   --[no-]secure-boot` and Machine Settings > Hardware. A Windows or macOS machine refuses it. A change is a
   `settingsChanged` event and the audit's `secureBoot`. Clones keep it; agents have no tool that changes it. A revert
   puts the snapshot's store back and keeps the setting, which the next cold start applies.
3. **The default.** A new Linux machine from a disk, from the catalog or any other image, gets `true` when its loader's
   signatures reach a db certificate of point 1, and stays absent otherwise. `vm create --no-secure-boot` gives
   `false`. `--secure-boot` for an image whose loader reaches none is refused once the image is unpacked: "Secure Boot
   would stop this image: its \EFI\BOOT\BOOTAA64.EFI on <partition> is not signed with a key the firmware trusts." The
   creation is then discarded as a cancelled one is, with a `deleted` event, so its name is free, and the image stays
   in the cache. The creator offers Automatic, On and Off, and refuses On for a handed image whose inspection found no
   signer. An installer's system and another app's machine take no setting.
4. **The loader's signatures.** The boot check of ADR-0090 point 8 also reads the file of the loader it finds, up to
   64 MiB, through the same bounded cluster walk; a file it cannot read whole has no signers and boots as before. In
   the unpacker's process, `Authenticode` then checks it as EDK2 does:
   - the PE header, sections and certificate table, with at most 96 sections and a table of at most 256 KiB inside the
     file;
   - at most 8 WIN_CERTIFICATE entries of revision 2.0 and type PKCS_SIGNED_DATA, each strict DER that swift-asn1
     parses, followed by at most 7 bytes of padding, with at most 16 certificates, which swift-certificates parses, and
     4 signers;
   - the Authenticode digest by the algorithm the signature names, SHA-1 to SHA-512, equal to the
     `SpcIndirectDataContent`'s;
   - the authenticated attributes' content type and message digest, and the signer's RSA or ECDSA signature over them;
   - a chain of at most 4 issuers from the signer, each verified with its issuer's key, that reaches a db certificate,
     with no validity period checked;
   - the image's SHA-256 digest not in dbx.

   swift-certificates verifies each certificate's signature with its issuer's key. Security verifies the signer's
   signature over the attributes with the key of its certificate, since swift-certificates does that only inside its
   CMS code, which is not public API. `osmatesd`, the one program that links the unpacker, carries swift-asn1 and
   swift-certificates already ([ADR-0160](0160-proxy-credentials.md)). The unpacker's JSON line, the image's info and
   its cache entry carry `loaderSigners`, the db certificates reached, by name.
5. **Applied at each cold start.** For a machine whose setting is `true` or `false`, the worker makes the store match
   before it binds the network or builds the configuration, on a start without saved memory, a failed restore's start
   from disk included:
   - `true`: the store is made when there is none, the defaults are enrolled while db is empty, and Secure Boot is
     turned on with the default platform key when it is off. A failure fails the start: "The firmware's variable store
     <path> did not take Secure Boot: <reason>. With Secure Boot off in its settings, the machine starts without it."
   - `false`: Secure Boot is turned off when the store reads on, keeping the keys and the dbx updates the guest applied
     through Microsoft's KEK. A failure is logged and the machine starts.
   - A store that matches is not written. A restore never touches it.
6. **What it says.** `vm info` and `vm_info` give a Linux machine one line, "Secure Boot: on, with Apple's default
   keys; ..." or "Secure Boot: off.", absent reading as off; `--json` and the structured content carry the setting as
   stored. Windows and macOS lines are unchanged.

## Consequences

- Debian 13, Ubuntu 26.04 and Fedora 44 machines start with Secure Boot on and locked-down kernels. DKMS modules need
  an enrolled MOK, which takes MokManager in the machine's window at the next start, or Secure Boot off.
- Any image whose shim Microsoft signed gets it too; an unsigned loader's store is left as before.
- The boot check reads up to 64 MiB more of an untrusted image, in the unpacker's process, and `authenticode` is a new
  fuzz target. The worker reads a store the guest writes, through Apple's code, only for machines with the setting.
- A forged signature, or a signed shim before an unsigned kernel, gets Secure Boot on only when it verifies; a shim
  that refuses its kernel shows its message in the machine's window, and the person turns Secure Boot off.
- Ubuntu 26.04's shim boots under the expired 2011 CA. A dbx that revokes it would stop it until Ubuntu ships a shim
  signed under the 2023 CA, as on a PC.

## Alternatives

- OSMates' own lists through `enrollSecureBootSignatures(_:)`, or a platform key of its own: Apple's lists follow
  macOS, and OSMates holds no Secure Boot private key ([ADR-0051](0051-firmware-trust-setup-and-tpm-state.md)).
- A byte match of db subject names in the certificate table: a table copied onto another program would match, and the
  default would then turn on a store that refuses the program.
- `CMSDecoder` for the PKCS#7: it refuses Authenticode's content.
- swift-certificates' CMS types for the PKCS#7: they are not public API, and take only an octet string as content.
- A DER and X.509 reader of OSMates' own: swift-asn1 and swift-certificates read both, and `osmatesd` links them.
- Absent meaning off: OSMates would then read and write the store of every Linux machine at every start.
- On for every Linux machine: unsigned loaders would not start. Off unless asked: the catalog's distributions are made
  for Secure Boot, and a PC ships with it on.
- Leaving a refused creation interrupted: a resume could only be refused again, and the name would stay taken.
- Reading the machine's ESP at `vm set --secure-boot`: it is the guest's and changes with it; the firmware decides, as
  on a PC.

## Amendments

- Amended by [ADR-0187](0187-linux-on-the-engine.md): a Linux machine on OSMates' own engine starts without Secure
  Boot, and a request for it there is refused.
- Point 3 is amended on 2026-11-13: the default is `true` only for a loader whose signatures reach Microsoft Corporation
  UEFI CA 2011 (`LinuxSecureBoot.startedUnder`), as Debian 13's and Ubuntu 26.04's do. The Fedora 44 cloud machines
  checked from 2026-11-11 to 2026-11-13, whose shim reaches Microsoft UEFI CA 2023 alone, started with it on, wrote
  nothing to their disks and had no agent for 2.5 minutes, while Fedora before this decision, and Fedora Server from its
  ISO with no setting, ran. Which step of the firmware, shim, GRUB and kernel stops is not proven. Such a loader now
  stays absent, as an unsigned one does; `--secure-boot` and On still give `true`, and the creator says Automatic leaves
  it off for that key. A worker logs a Linux start with no write to its disks and no agent answer within the agent's
  wait, with the machine's Secure Boot setting; its screenshot and console show where it stopped.
- Amended by [ADR-0221](0221-current-and-previous-macos.md) (2026-12-03): the store's Secure Boot calls are macOS 27's;
  on an older Mac a new Linux machine gets no Secure Boot, a machine with it on is refused at its start with the reason,
  and off leaves the store as the firmware has it.
