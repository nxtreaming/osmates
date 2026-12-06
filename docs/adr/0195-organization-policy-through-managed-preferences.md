---
status: accepted
date: 2026-11-13
---

# ADR-0195: An organization manages OSMates through its MDM's managed preferences, which win over the person's settings

## Context

An organization that gives its people Macs with OSMates wants to set, from its MDM, what machines may share with the
Mac and what reaches it from outside: shared folders, the clipboard, drag and drop, each part of Remote, and how far a
machine's network reaches. Team is the edition sold to organizations
([ADR-0164](0164-free-pro-and-team-editions.md)).

Some facts shape the decision:

- macOS applies an MDM's settings for an app as managed preferences. Apple's Device Management documents the
  `ManagedPreferences` payload, type `com.apple.ManagedClient.preferences`, on macOS 10.7 and later, in the device and
  the user channel and installable by hand: its `PayloadContent` is keyed by preference domain, each with `Forced` and
  Set-Once values, the forced ones in `mcx_preference_settings`
  (<https://developer.apple.com/documentation/devicemanagement/managedpreferences>). Several MDMs also write a
  payload whose type is the domain itself; macOS keeps both the same way.
- An app reads them through the ordinary preference APIs, where a forced value is the domain's highest layer.
  `CFPreferencesAppValueIsForced(_:_:)` "determines whether or not a given key has been imposed on the user", and
  `UserDefaults.objectIsForced(forKey:)` "indicates whether an administrator provided the value for the specified key";
  Apple says to disable the UI of a managed key
  (<https://developer.apple.com/documentation/corefoundation/cfpreferencesappvalueisforced(_:_:)>,
  <https://developer.apple.com/documentation/foundation/userdefaults/objectisforced(forkey:)>). Only the MDM's
  `mdmclient`, as root, writes managed preferences; the person's own `defaults write` sets values that are not forced.
- macOS documents no notification for an app when a profile changes its managed preferences.
- Every OSMates process runs as the person. osmatesd decides machine starts, settings and Remote; the worker handles
  its window's drag and drop by itself ([ADR-0043](0043-shared-folders.md)); the app, the command line and MCP ask
  osmatesd ([ADR-0005](0005-process-model.md)).
- Nothing is released, so the keys can be chosen now without any compatibility.

## Decision

1. **The domain and its keys.** The managed preferences of `com.osmates.OSMates`, the app's bundle identifier, hold
   these keys, `ManagedKey` in `OSMatesDomain`. An Allow key turns its part off with `false`; `true` is the same as no
   key.

   | Key | Type | What it governs |
   |---|---|---|
   | `AllowShares` | boolean | Shared folders, the person's and the creation of the template for Xcode work, whose set-up shares Xcode |
   | `AllowClipboard` | boolean | The clipboard between machines and the Mac ([ADR-0045](0045-clipboard.md)) |
   | `AllowDragAndDrop` | boolean | Dragging files onto and off a machine's window |
   | `AllowRemoteLocal` | boolean | MCP over HTTP on this Mac ([ADR-0150](0150-local-mcp-over-authenticated-http.md)) |
   | `AllowRemoteNetwork` | boolean | Connections from the person's paired Macs ([ADR-0151](0151-mac-pairing-and-remote-machine-control.md)) |
   | `AllowRemoteTailnet` | boolean | The browser at the Mac's tailnet name ([ADR-0174](0174-remote-view-and-control.md)), and so cloud clients |
   | `AllowRemoteCloudClients` | boolean | Cloud clients through Tailscale Funnel ([ADR-0194](0194-cloud-clients-through-tailscale-funnel.md)) |
   | `RequiredEgress` | string | The widest network access a machine may have: `allowlist` or `blocked` ([ADR-0086](0086-worker-enforces-network-egress-policy.md)) |
   | `EgressRules` | array of strings | The only rules an allowlist may hold, in the rule syntax of ADR-0086; alone, it requires an allowlist |
   | `AuditExportFolder` | string | The folder the daily audit export goes to ([ADR-0196](0196-audit-export-for-organizations.md)) |
   | `AuditExportKeep` | integer | How many exports that folder keeps, 1 to 3,650 |
   | `ImageRepositories` | array of strings | The repositories of the organization's images ([ADR-0197](0197-organization-images-and-their-signatures.md)) |
   | `AllowOtherMachineSources` | boolean | New machines from anything but the organization's images |
   | `ImageSigningKeys` | array of strings | The keys the organization's images are signed with |
   | `OrganizationTeam` | string | The team, by its ID, that this Mac reports to once the person signs in and an admin of the team approves it ([ADR-0239](0239-macs-report-to-their-team.md)) |

   `docs/reference/managed-preferences.json` is the JSON Schema of the domain, which MDMs that take a custom schema
   read, and `docs/reference/managed-preferences.mobileconfig` a sample profile with Apple's payload.
2. **Only forced values count.** Platform's `ManagedPreferences` reads each key with
   `CFPreferencesAppValueIsForced` and `CFPreferencesCopyAppValue`, after `CFPreferencesAppSynchronize`, and hands
   the values as `ManagedValue` to `ManagedPolicy(values:)`. A value of the wrong type reads as the narrowest the key
   allows, with a `ManagedProblem`: a boolean key as `false`, `RequiredEgress` as `blocked`, `EgressRules` without the
   rules that do not parse. A mistake in a profile never opens what the organization meant to close. A key that opens
   nothing reads as not set instead: `OrganizationTeam` of the wrong type, or one that isn't a team's ID (`team_` and
   26 lowercase base32 digits), is left out with a `ManagedProblem`, so a broken profile asks no team for anything.
3. **One policy service.** `ManagedPolicySource` (`OSMatesApplication/Ports`) answers `managedPolicy()`, and
   `OrganizationPolicy` wraps one source and reads it at each check. osmatesd and the worker compose it over
   `ManagedPreferences`; the app, the command line and MCP over `XPCVirtualMachineService`, which asks
   `DaemonRequest.managedPolicy`, read-only and allowed to the app, the person and an agent's session. The trail does
   not record that read. `FakeManagedPolicySource` stands in for tests.
4. **A managed key wins.** The person's settings stay as they are in `config.json` and Remote's store; what runs is
   them within the keys:
   - every start, through `VirtualMachineSupervisor`'s launch, applies `ManagedPolicy.apply(to:)` to the run's spec:
     no shares, the clipboard off, the network access narrowed. The start's note names the keys. Narrowed means the
     narrowest of both: Open within an allowlist is every rule `EgressRules` allows, or the rules the machine keeps for
     an allowlist; an allowlist keeps only the allowed rules; `blocked` blocks;
   - Remote serves `ManagedPolicy.apply(to: RemoteSettings)`, and its status says what it serves;
   - the worker refuses a drop and a drag out of its window while `AllowDragAndDrop` is `false`;
   - a new machine records network access within the keys from its first start: a creation without one takes Open
     narrowed, and a clone the source's or its preset's, narrowed.
5. **What is forbidden is refused, by its key.** `ServiceError.managedByOrganization(ManagedRefusal)`, kind `failed`,
   exit status 1, with no action, names the key: "Your organization turned shared folders off on this Mac (managed
   key AllowShares)." It refuses adding a share or making one writable, a clipboard other than off, a network change
   whose result breaks the keys unless it narrows, turning on a Remote part, a drop or a drag out, a clone that names
   a share, a creation or a clone that names a clipboard or network access the keys forbid, and the template for
   Xcode work without shares. Turning anything off is never refused. The refusal is osmatesd's or the worker's; the
   app's controls only follow it.
6. **Changes follow at once.** osmatesd reads the domain again every 30 seconds and, when the policy changed, hands it
   to Remote, which stops what went off and ends its sessions, and to the supervisor, which has each running
   machine's worker take the clipboard off, the shares away and the narrowed network access, in that machine's turn
   for settings, without recording them.
7. **Every edition.** The policy service never reads the edition: a managed key applies on Free, Pro and a lapsed
   Team as the organization set it, and a source of the edition that fails changes nothing. Organization policy is no
   `EditionFeature` ([ADR-0238](0238-free-for-every-use.md)). `OrganizationTeam` doesn't read the edition either: it
   asks on any edition, and the account service refuses a team whose license doesn't carry the Macs page
   ([ADR-0239](0239-macs-report-to-their-team.md)).
8. **Where it shows.** Settings > Remote and Machine Settings > Sharing and Network disable a control a key manages,
   with the footer "Managed by your organization."; `ManagedPolicyModel` reads the port at each view's appearance.
   Settings > Account names the team `OrganizationTeam` asks this Mac to report to, and the report's state, under the
   same footer. `osmates policy` prints the domain, each managed key with its value and what it governs, and the
   problems, and `--json` a `ManagedPolicyReport`. An MCP session's instructions add one sentence that names the keys, read with the
   edition when a client first asks. tools/list does not change.
9. **Tests without a profile.** A Debug osmatesd whose default `TestManagedProfile`, in `com.osmates.OSMates.Daemon`,
   names a profile's file reads that file as if it were installed, at each check, and its workers do too; one that
   cannot be read closes every key. Release builds read only the managed preferences.

## Consequences

- An organization's MDM sets OSMates with a standard profile, and nothing on the Mac can loosen it: the person cannot
  write a forced value, and osmatesd, not the app, refuses.
- A profile installed while machines run reaches them within 30 seconds; a worker that does not take a change runs
  with it from its next start, and osmatesd's log says so.
- A machine whose run the keys narrowed keeps its own settings, so removing the profile gives them back at the next
  start.
- With `RequiredEgress` `allowlist` and no `EgressRules`, the person chooses the rules, a wide address range among
  them. An organization that wants a fixed list sets `EgressRules`.
- The person's other Macs connect out from this one whatever `AllowRemoteNetwork` says: the key closes this Mac's
  listener, and the other Mac's own policy governs it.
- A profile whose value has the wrong type closes that key and shows the problem in `osmates policy` and osmatesd's
  log.

## Alternatives

- A file of OSMates' own, such as one in `/Library/Application Support`: an MDM would need a script to write it, and
  nothing would stop an administrator account on the Mac from changing it outside the MDM's record.
- The managed app configuration of iOS (`com.apple.configuration.managed`): it is not how macOS applies an app's
  settings.
- Declarative Device Management's app configuration: not for an app installed outside the App Store on macOS 27.
- Refusing a start whose machine is wider than the keys: every machine on a newly managed Mac would need the person's
  edit before it starts, and narrowing keeps what the organization asked.
- A gate on the edition at enforcement: a lapse would lift the organization's keys.

## Amendments

- Points 1, 2 and 8 are amended by [ADR-0196](0196-audit-export-for-organizations.md) on 2026-11-13: the domain gains
  `AuditExportFolder`, a string, an absolute path or one that starts with `~/`, and `AuditExportKeep`, an integer from
  1 to 3,650, for the daily audit export. They open nothing, so a value of the wrong type or range is left out with a
  `ManagedProblem`, as if the key were not set. `ManagedValue` reads an integer, and `osmates policy` prints the
  folder and the count. The export needs Team, as every export does; the person can't change or turn off what the keys
  set.
- Points 1, 2 and 5 are amended by [ADR-0197](0197-organization-images-and-their-signatures.md) on 2026-11-13: the
  domain gains `ImageRepositories`, an array of `registry/repository` names, `AllowOtherMachineSources`, an Allow key
  whose `false` keeps new machines to templates pulled from them, and `ImageSigningKeys`, an array of ECDSA P-256 public
  keys in PEM. A name or a key that doesn't parse is left out with a `ManagedProblem`; `ImageSigningKeys` of the wrong
  type is none, and set, even empty, it requires a signature on every pull. A test profile that can't be read closes
  them too. `osmates policy` prints the repositories and the keys' IDs.
- Point 5 is amended on 2026-11-22: a network change narrows only when it changes the machine's mode or rules and lets
  out nothing more. One that leaves them as they were, such as `--mode open` on a machine made open before the
  profile, is checked like any other, so it is refused by its key while the machine is wider than the keys. A guest
  check saw it taken and printed as Open, although each start narrows it.
- Point 8 is amended on 2026-11-28: an MCP session reads the keys within the same 5 seconds as the edition
  ([ADR-0164](0164-free-pro-and-team-editions.md) point 15); keys not read by then add nothing to its instructions.
- Point 7 is rewritten in place by [ADR-0238](0238-free-for-every-use.md) on 2026-12-06: `EditionFeature.managedPolicy`
  is gone, and Settings > Account doesn't list organization policy. Point 8's instructions read the keys alone, within
  the same 5 seconds.
- On 2026-12-06, [ADR-0239](0239-macs-report-to-their-team.md) rewrote in place points 1, 2, 7 and 8: the keys table
  lists every key of the domain, `OrganizationTeam` among them, which reads as not set when its value is broken, asks
  on any edition and shows in Settings > Account.
