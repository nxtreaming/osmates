# Manage OSMates for an organization

Set OSMates on your organization's Macs from your MDM. A key you set wins over each person's settings, in every edition.

## Set the keys with a profile

1. Download the [sample profile](../reference/managed-preferences.mobileconfig).
2. Change its keys to what your organization needs. Leave a key out to let people decide.
3. Add it to your MDM as a custom profile.
4. Assign it to the Macs or the people that use OSMates.

The keys apply within 30 seconds, also to machines that run.

If your MDM builds custom settings from a JSON schema, import the [schema of the keys](../reference/managed-preferences.json) instead. The domain is `com.osmates.OSMates`.

## Keys

| Key | Value | Effect |
|---|---|---|
| `AllowShares` | `false` | No shared folders |
| `AllowClipboard` | `false` | No clipboard between machines and the Mac |
| `AllowDragAndDrop` | `false` | No files dragged onto or off a machine's window |
| `AllowRemoteLocal` | `false` | No MCP over HTTP on the Mac |
| `AllowRemoteNetwork` | `false` | No connections from the person's other Macs |
| `AllowRemoteTailnet` | `false` | No browser at the Mac's tailnet name, and no cloud clients |
| `AllowRemoteCloudClients` | `false` | No cloud clients through Tailscale Funnel |
| `RequiredEgress` | `allowlist` or `blocked` | The widest network access a machine may have |
| `EgressRules` | Rules, such as `preset:packages` | The only destinations an allowlist may hold |
| `AuditExportFolder` | A folder, such as `~/Library/Logs/OSMates Audit` | Where the [audit trail is exported](audit-export.md) each day |
| `AuditExportKeep` | A number from 1 to 3650 | How many exports that folder keeps, 30 by default |
| `ImageRepositories` | Repositories, such as `ghcr.io/acme/templates` | Where your team's templates come from |
| `AllowOtherMachineSources` | `false` | New machines come only from those templates |
| `ImageSigningKeys` | Public keys from `cosign.pub` | Every template pulled must be signed with one of them |

Rules use the syntax in [Limit what a machine reaches](egress.md). `EgressRules` on its own requires an allowlist.

## Share golden templates

Publish your team's templates in your own registry, then list them on every Mac.

1. Push each template with a publisher, as in [Share templates through a registry](registries.md).
2. Sign the digest the push printed with [cosign](https://docs.sigstore.dev/cosign/signing/signing_with_containers/).
3. Add `ImageRepositories` to the profile, with the repository.
4. Add `ImageSigningKeys`, with the text of `cosign.pub`.
5. To allow no other source for new machines, add `AllowOtherMachineSources` set to `false`.

For steps 1 and 2:

```sh
osmates template push base ghcr.io/acme/templates:1.0 --publisher "Platform team"
cosign sign --key cosign.key --tlog-upload=false ghcr.io/acme/templates@sha256:<digest>
```

People see the images in **New Machine** and with `osmates template list --remote`. A pull is checked against the image's digest and signature before anything is written. An unsigned image, or one signed with another key, is refused.

With `AllowOtherMachineSources` set to `false`, people can't install a system, import a machine or clone anything but a template pulled from your repositories.

## See what applies on a Mac

In OSMates, a setting a key manages is dimmed, with **Managed by your organization.** under it. You find these in **Settings > Remote** and in **Machine Settings… > Sharing** and **Network**.

In Terminal:

```sh
osmates policy
```

It lists each managed key with its value. Add `--json` for a script.

## What people see

A request a key forbids fails and names the key, in the app, in Terminal and for agents.

A machine keeps its own settings. Each start runs it within your keys: no shared folders, no clipboard, or narrower network access. Open becomes the destinations `EgressRules` allows. Remove the profile and the machine's own settings come back at its next start.

New machines get network access within your keys from the first start.

## Limits

- Only a profile from an MDM, or one installed in System Settings, sets a key. A person's own preferences set nothing.
- With `RequiredEgress` and no `EgressRules`, people choose the destinations.
- A value of the wrong type turns its key off, or to `blocked`. `osmates policy` shows the problem.
- `AllowRemoteNetwork` set to `false` stops other Macs connecting in. Connections out to the person's other Macs follow those Macs' keys.
- A key in `ImageSigningKeys` is an ECDSA P-256 key, as `cosign generate-key-pair` makes. OSMates reads cosign's default signature format, from cosign 3.
- Signatures aren't checked against Sigstore's transparency log. Remove a key from the profile to stop trusting it.
