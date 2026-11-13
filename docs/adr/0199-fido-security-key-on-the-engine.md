---
status: proposed
date: 2026-11-13
---

# ADR-0199: A machine on the engine has a FIDO2 security key whose every use the person confirms on the Mac, with passkeys sealed by the Secure Enclave

## Context

Passkeys and security keys in Windows and Linux guests need an authenticator the guest's platform finds: Windows'
WebAuthn service and browsers on Linux talk to USB keys over CTAPHID. A key of the Mac's can already be passed through
([ADR-0191](0191-usb-devices-of-the-mac-in-virtualization-machines.md),
[ADR-0192](0192-usb-devices-of-the-mac-on-the-engine.md)), but a machine without one, or a person without one, has no
key at all. The Mac has what a key needs: a Secure Enclave for keys that never leave it, and Touch ID or the login
password for user verification.

FIDO's CTAP 2.1 (Proposed Standard, 2022-06-21) sets what such a key is:

- 11.2: CTAPHID over HID reports, a usage page of 0xF1D0, channels from CTAPHID_INIT, transactions one at a time,
  KEEPALIVE while a command waits, and CTAPHID_CANCEL.
- 6.1 to 6.4: authenticatorMakeCredential, GetAssertion, GetNextAssertion and GetInfo; 8: canonical CBOR, at most four
  levels of nesting, unknown map keys ignored.
- 9: a FIDO_2_1 key with discoverable credentials must have hmac-secret and credProtect, credential management or a
  built-in UI with the same functions, and with `uv` also `pinUvAuthToken` with PIN/UV auth protocol two.
- 6.5.5.7.3: getPinUvAuthTokenUsingUvWithPermissions, which CTAP 2.1 platforms use for built-in user verification,
  with the mc and ga permissions needing an RP ID.
- 6.6: authenticatorReset needs evidence of user interaction and, for a key without a display, a request within 10
  seconds of power-up.

CryptoKit's `SecureEnclave.P256.Signing.PrivateKey` keeps a key as its `dataRepresentation`, which only this Mac's
Secure Enclave can use and which is in no keychain. LocalAuthentication's `deviceOwnerAuthentication` asks for Touch
ID or the Mac's password. The guest is untrusted ([threat model](../threat-model.md)): it may claim any site, send any
CBOR and probe credentials, and it must never answer for the person.

## Decision

1. **The device.** A full-speed USB HID device on port 12 of the engine's xHCI, a port that comes and goes with a
   setting as the camera's does ([ADR-0198](0198-usb-camera-on-the-engine.md)): one interface of class 3, subclass 0,
   protocol 0, an interrupt OUT and IN endpoint of 64 bytes polled every 5 ms, and the report descriptor of CTAP 2.1,
   11.2.8.2. pid.codes' test vendor, product 0x0008 ([ADR-0057](0057-device-ids.md)). It is plugged at each
   start while the setting is on, and a restore has it where the save had it.
2. **CTAPHID.** `CTAPHIDDevice` implements the mandatory commands: INIT on the broadcast channel at any time, and on a
   channel to resynchronize it; PING; CBOR; CANCEL, which the cancelled command answers with
   CTAP2_ERR_KEEPALIVE_CANCEL; ERROR; KEEPALIVE every 100 ms, STATUS_UPNEEDED while the person is asked. MSG answers
   ERR_INVALID_CMD and the capabilities say CBOR and NMSG: the key speaks no CTAP1/U2F. WINK and LOCK are not
   implemented. Messages reach 7609 bytes; a message whose next packet does not come in 3 seconds is dropped with
   ERR_MSG_TIMEOUT; another channel's request while one runs gets ERR_CHANNEL_BUSY. Reports from the controller's lock
   go to one queue, so nothing waits there. A bus reset and a restore end the transactions and the channels.
3. **CTAP 2.1.** `SecurityKeyAuthenticator` declares FIDO_2_0 and FIDO_2_1, the options `rk`, `up`, `uv`, `plat`
   false, `credMgmt`, `pinUvAuthToken` and `makeCredUvNotRqd`, PIN/UV auth protocols two then one, ES256 alone, the
   `usb` transport, the extensions credProtect and hmac-secret, and no PIN: `clientPin` is absent, and the PIN
   subcommands answer CTAP2_ERR_INVALID_SUBCOMMAND. It implements MakeCredential (6.1.2), GetAssertion (6.2.2),
   GetNextAssertion (6.3), GetInfo (6.4), ClientPIN's getKeyAgreement, getPinUvAuthTokenUsingUvWithPermissions and
   getUVRetries (6.5), Reset (6.6), CredentialManagement (6.8) and Selection (6.9), step by step with the spec's
   status codes. The decoder takes only the canonical form: shortest lengths, sorted keys without a duplicate, no tags
   or indefinite lengths, valid UTF-8 and four levels. Its attestation is `none`; its AAGUID is OSMates' own; it keeps
   no signature counter, so every count is 0.
4. **The person.** Every user presence and built-in user verification is one sheet on the machine's window, which
   comes forward for it. The sheet names the machine and the site, and the account when the request gives one; the
   person clicks the action, then Touch ID or the Mac's password confirms it through `LAContext` and
   `deviceOwnerAuthentication`. The sheet is the key's display: it lists a site's accounts and the person picks one
   (6.2.2 step 11), and it confirms a reset, so the 10 seconds after power-up do not apply. Nothing else answers: no
   tool, agent or guest request reaches the sheet, and the key never confirms on its own. The sheet closes after 30
   seconds, which is CTAP2_ERR_USER_ACTION_TIMEOUT for verification and CTAP2_ERR_OPERATION_DENIED for presence.
   Touch ID or the password failing counts against the key's 8 verification retries (6.5.2.2); the person's Cancel
   does not. A site's name and an account's are guest text: the sheet shows at most 64 characters of each, without
   control and format characters, so a right-to-left override cannot show another site's name.
5. **Tokens.** A pinUvAuthToken from Touch ID or the password counts as presence and verification for 30 seconds, as
   6.5.2.1 allows for USB; the first MakeCredential or GetAssertion that tests presence consumes it. mc and ga need
   their RP ID, which the sheet names. be, lbw and acfg are refused as unauthorized, and so is cm with mc or ga: the
   sheet that grants cm asks to manage the passkeys, and a sign-in's sheet does not say so.
6. **Silent assertions.** GetAssertion with `up` false signs without asking and clears the UP flag, as 6.2.2 requires
   for platforms that check an allow list across keys; the key can't tell such a check from any other request. This
   is the one use the person does not confirm, a departure from point 4. WebAuthn relying parties reject such
   assertions, but not every relying party does: an OpenSSH key made with `no-touch-required`, and pam_u2f with
   `userpresence=0`, accept them. hmac-secret with `up` false is CTAP2_ERR_UNSUPPORTED_OPTION, as 12.5 says.
7. **Keys and records.** Each credential's private key is a Secure Enclave key made through CryptoKit, behind the
   `SecureEnclaveKeys` port; its `dataRepresentation`, the site, the user's ID and names, the credProtect level, the two
   CredRandom values and when it was made are its record. The records and the verification retries are JSON sealed
   with AES-GCM in `security-key.json` in the machine's bundle. The sealing key comes from ECDH of a fresh P-256 key of
   each write with a Secure Enclave key agreement key, whose `dataRepresentation` is in the file, through HKDF-SHA-256:
   only this Mac's Secure Enclave opens the file. Nothing goes into a keychain, and nothing is found by class and
   attributes. The worker that holds the bundle's lock alone reads and writes it, through `SecurityKeyStorage`, and a
   write reaches the disk before the guest hears of the credential. A key holds 500 credentials, discoverable or not;
   the next is CTAP2_ERR_KEY_STORE_FULL.
8. **Per machine.** The setting, `securityKey`, is off until the person turns it on, while the machine is stopped:
   Machine Settings > Devices, or `osmates vm set <machine> --security-key`. Only Windows and Linux machines on the
   engine take it; agents cannot change it, as no setting but network access is theirs
   ([ADR-0086](0086-worker-enforces-network-egress-policy.md)). A clone starts with the setting off and without the
   file, as a copy of a key would sign in as it does; snapshots, templates and exports never carry the file, so a
   revert keeps the key as it is, and a pushed image carries no setting. Turning the key off erases the file, after
   the pane asks; deleting the machine removes the file before the bundle goes to the trash, as the machine's SSH key
   does ([ADR-0056](0056-ssh.md)). A spec file's machine has no key: its start is refused when the spec names one, as
   the file could be another machine's.
9. **A key that does not open.** A file the Secure Enclave does not open, as in a bundle copied from another Mac, stops
   the start with the reason and the way out: turning the key off, which erases it. A key without a file makes its
   key agreement key at the start and seals an empty file, so a worker that cannot use the Secure Enclave stops the
   start the same way, rather than failing every registration.
10. **Modules.** The CBOR codec, CTAPHID and the authenticator are `OSMatesSecurityKey`, which depends on Application
    and Domain and which only the worker links. `SecureEnclaveKeys`, `SecurityKeyConsent`, `SecurityKeyStorage` and
    `SecurityKeyLink` are application ports; Platform's `SystemSecureEnclave`, Storage's `FileSecurityKeyStorage` and
    the worker's sheet implement them. The engine takes the link from `HypervisorEngine(makeSecurityKey:)` and imports
    none of them. No official Swift CBOR library exists, so the codec is OSMates' own; AES-256-CBC, which the PIN/UV
    auth protocols need and CryptoKit lacks, is CommonCrypto's.
11. **Fuzzing.** `ctaphid` sends reports on every channel, `ctap-cbor` checks that what the decoder takes encodes back
    to its bytes, `ctap-commands` sends commands to an authenticator with a fake Secure Enclave and person, and
    `usb-security-key` drives the device's requests ([ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md)).

## Consequences

- Windows and Linux machines on the engine have a security key for passkeys and second factors without a key of the
  Mac's, every use but a silent assertion confirmed by the person at the Mac.
- A machine's passkeys work only on this Mac and only in this machine. Moving the bundle to another Mac, cloning it or
  restoring it from a backup on another Mac loses them; the sites need another key or passkey.
- A platform with several accounts for a site shows none of its own chooser: the Mac's sheet picks the account.
- The key has no PIN, so a platform that insists on a PIN, rather than built-in user verification, cannot use it.
- Silent assertions let a guest learn which of its credential IDs the key holds and get signatures without the UP
  flag. WebAuthn sites refuse them, but a guest that is compromised signs without the person for the relying parties
  that accept them: an SSH server that takes a `no-touch-required` key, a PAM login with pam_u2f's `userpresence=0`.
- The worker's signature needs the data protection keychain's entitlement, which its provisioning profile gives as it
  gives `com.apple.developer.accessory-access.usb`; a build signed without a profile has no Secure Enclave, and a
  machine with the key on does not start there.
- A sealed file of a few hundred credentials is rewritten at each new credential, deletion and failed verification.

## Alternatives

- Wrapping each non-discoverable credential's key into its credential ID, as many hardware keys do: no growing file,
  but the credential would live with the site, and the person wanted every credential in the machine's bundle.
- The Mac's own platform authenticator through AuthenticationServices: it serves the Mac's apps and sites, not a guest's
  USB stack, and its passkeys sync with iCloud, which a per-machine key must not.
- A PIN set from the guest: a secret the guest types and the key keeps, which a compromised guest would see; Touch ID
  and the Mac's password stay outside the guest.
- Confirming in the guest, or a confirmation an agent could give: the guest is untrusted and agents act for no person.
- Keychain items for the keys: a keychain the person uses would hold a machine's secrets, and a clone or a delete
  would have to find them by attributes.
- Declaring only FIDO_2_0: fewer mandatory features, but Windows and current browsers then skip pinUvAuthToken and
  credential management, and the setting would describe a CTAP 2.0 key.
- An attestation of its own: a self attestation proves nothing about OSMates, and `none` is what relying parties ask of
  most keys.
- Asking the person for `up` false too: every platform's check of an allow list would show a sheet before the one for
  the sign-in itself.
- Refusing `up` false: platforms check an allow list that way before they ask for the sign-in itself.

## Amendments

- [ADR-0057](0057-device-ids.md)'s table: `1209:0008` is the security key.
- [ADR-0079](0079-snapshots-and-machine-settings.md): `securityKey` joins the setting changes, the Devices pane and
  `vm set`'s flags.
- [ADR-0187](0187-linux-on-the-engine.md)'s table: the engine gives Windows and Linux a security key, a setting.
- [ADR-0064](0064-hypervisor-memory-and-suspend.md) point 9: the key's state and port 12 in the xHCI's.
- [ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md) point 7: `ctaphid`, `ctap-cbor`, `ctap-commands` and
  `usb-security-key` join the targets.
- [ADR-0186](0186-templates-through-oci-registries.md) point 2: an image carries no security key setting.

Tests: `CTAPHIDTests`, `CBORTests`, `SecurityKeyAuthenticatorTests`, `USBSecurityKeyTests`, `SecurityKeySettingTests`,
`MachineLibraryTests.clonesHaveNoSecurityKey`, `MachineLibraryTests.turningTheKeyOffErasesIt`,
`FileMachineStoreTests`, `VirtualMachineSupervisorTests.refusesASpecFileWithASecurityKey`,
`AgentGateTests.anAgentCannotTurnTheSecurityKeyOnOrOff`,
`MachineImageLayoutTests.theImageCarriesNoCameraOrSecurityKey`, `SecurityKeyFuzzTests`, `HypervisorFuzzTests`
(`usb-security-key`).
