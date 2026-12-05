---
status: accepted
date: 2026-12-05
---

# ADR-0235: A machine has a name people choose and a host name for ssh and its guest, and both can change

## Context

- A machine had one name, `MachineConfiguration.name`, held to a DNS label (RFC 1123): 1 to 63 lowercase letters,
  digits and hyphens. It was at once:
  - what the app shows: the library, window titles ("windows-11"), Machine Settings, menus, notifications, VoiceOver,
    Activity and Recordings;
  - the guest's host name: `local-hostname` in cloud-init's and nuageinit's seeds, the installers' answers, Windows'
    `ComputerName` in capitals, and the `hostnamectl` call a clone without cloud-init takes through its agent
    ([ADR-0015](0015-linux-machines-from-cloud-images.md), [ADR-0024](0024-windows-machines.md),
    [ADR-0156](0156-omarchy-installs-from-its-signed-iso.md) point 10,
    [ADR-0173](0173-linux-installers-from-an-answer-disc.md),
    [ADR-0207](0207-windows-server-and-freebsd-on-the-engine.md));
  - the alias in OSMates' ssh_config, `<name>` and `<name>.osmates`, and the comment of the machine's SSH key
    ([ADR-0056](0056-ssh.md));
  - what a command, a tool and a request name a machine by, beside its identifier.
- Nothing renamed a machine: not the app, not `vm set`, not MCP. A creation, a clone or an import chose the name once.
- People name machines as they speak of them: "Windows 11", "Build Server", "Máy ảo của tôi". macOS keeps two names
  for a Mac for the same reason: the Computer Name in Sharing settings, free text, and the Local Hostname, a DNS label
  made from it, which Sharing edits apart.
- The app's Shortcuts and links sent identifiers, but several of its calls, the toolbox's lookups and a run's clone
  name used the name, and about twenty places compared `name == text`.
- Releases 0.1.0 and 0.2.0 wrote `config.json` version 1. A change an earlier release can't read and write back takes a
  new version with its migration ([ADR-0014](0014-machine-bundles.md) point 4,
  [ADR-0094](0094-snapshots-before-machine-version-changes.md) point 9). A version 1 reader decodes a name with a space
  without checking it, then fails on it in ssh_config, seeds and its own checks.
- Agents' sessions name machines too (`vm_create`, `vm_clone`), and other sessions and the person read those names.
- Linux guests take a host name from their seed at each boot through cloud-init's `update_hostname`, and from
  `hostnamectl` through the agent. Windows applies `Rename-Computer` at the restart after it runs. OSMates never sets
  a macOS guest's names. FreeBSD has no agent, and nuageinit reads its seed at the first boot only.

## Decision

1. **Two names.** The name is what people see: free text the person or an agent's session chooses. The host name is
   the machine's name in ssh, on the network and in a Linux guest: a DNS label, as the one name was.
   `MachineConfiguration`, `MachineDetails` and `ConfiguredMachine` hold `name` and `hostName`;
   `VirtualMachineStatus` holds `hostName` for a library machine and none for a run from a spec file; `SSHNames` holds
   `hostName`. `guestHostName`, the host name the guest has yet to take, stays osmatesd's own
   ([ADR-0169](0169-api-shapes-before-version-one.md) point 5). `VirtualMachineSpec.name` is the name: the worker's
   words and Virtualization.framework's `label`.
2. **A name's shape.** `MachineName` (Domain) normalizes a name the same way in osmatesd and every client: NFC, each run
   of white space one space, none at either end. Then it has 1 to 64 Unicode scalars, not only joiners and variation
   selectors, no control character and none that `GuestText.isHidden` names, no `/` or `:`, and is not a machine
   identifier. Case, accents and scripts stay as typed. So a name never needs escaping, `<machine>:<path>` still splits
   at its first colon, and an identifier never reads as a name.
3. **A host name's shape.** `HostName` keeps the rules the one name had. A Windows machine installed from an ISO has a
   host name of at most 15 characters and not only digits, since it becomes the computer name.
4. **One name, one machine.** Among the library's machines, online and offline, its creations and the names a check, a
   clone, a pull or a rename holds, no two machines share a name in either form. A name compares, after normalization,
   without regard to case and without the joiners and variation selectors that show nothing, with every other
   machine's name and host name; a machine may share its own two.
   `MachineNameIndex` holds the rule, and `MachineLibrary` reads it whole and holds the names it grants with no wait in
   between, as it reserves a creation's, a clone's or a pull's names and as it records a rename. Runs from a spec file
   are outside the library and hold no name.
5. **A host name from a name.** A request without a host name gets one from its name (`HostName.derived`):
   - a name that is a host name once lowercased is that: "Ubuntu" gives `ubuntu`;
   - otherwise ICU's `Any-Latin; Latin-ASCII` through `StringTransform`, lowercased, each run of other characters one
     hyphen, none at either end: "Windows 11" gives `windows-11`, "Máy ảo của tôi" gives `may-ao-cua-toi`;
   - cut to 63 characters, or 15 for Windows from an ISO; nothing left gives `linux`, `macos`, `windows` or `freebsd`,
     and only digits on Windows takes `windows-` before them;
   - then `-2`, `-3` and on, the base cut to fit, past every name and host name in use.

   osmatesd stores the host name it made, in the creation's record too, so a later ICU changes no machine's.
6. **New machines' names.**
   - New Machine starts with the template's family name, `MachineTemplate.machineName`: "Windows 11", "macOS",
     "macOS for Xcode", "Debian", "Ubuntu", "Fedora", "CentOS Stream", "openSUSE Leap", "Omarchy", "FreeBSD", and
     "Linux" for an ISO installed by hand. A taken one is numbered with its host name: "Ubuntu 2" and `ubuntu-2`,
     "Windows 11 2" and `windows-11-2`, the first number at which neither is in use. Its Host Name field follows the
     name until the person types in it; an emptied field follows the name again.
   - An import takes the other app's name for the machine, normalized, or its system's family name when that is no
     name, and a host name from it.
   - The names osmatesd and commands make, for runs, CI jobs, `osmates code`, the test matrix, trajectories, pulled
     templates and the template for agents, stay as they were: they are host names, and the name is the same. A run's
     clone starts with its source's host name.
   - `vm create`, `vm clone`, `vm_create` and `vm_clone` still require a name. `--host-name` on the command line sets
     the host name; MCP's tools make it from the name.
7. **Addressing.** A command's `<machine>`, a tool's `vm` or `source`, and a request's machine are one reference.
   `MachineReference` (Domain) resolves it in this order:
   1. an identifier, in any case: that machine, or none;
   2. a host name, in any case;
   3. a name, compared as point 4 compares;
   4. a run from a spec file, by its spec's name; a stopped one only when no running one has it.

   Point 4 leaves one library machine for steps 2 and 3. A reference two running spec-file runs share is refused with
   `ambiguousMachine`, which lists each with its identifier. The app, the worker, Shortcuts, links and paired Macs send
   identifiers. Commands OSMates prints after a creation, a clone or an import, screenshots' and workspace diffs'
   default files and SSH key comments take the host name. A command that grants an agent access ahead takes the
   identifier, since an agent may choose a machine's name. Recovery actions and the other commands OSMates prints name
   the machine as the words around them do, quoted as a shell reads it when it has a space. Words for people take the
   name.
8. **Renaming.** `MachineSettingChange.rename(name:hostName:)` changes either or both, in the machine's turn for
   settings.
   - A name changes at any time, also while the machine runs: a library machine's, a template's and a temporary
     machine's, not a creation's, an offline machine's or a spec file's run's. osmatesd records it, gives it to the
     run's record, and tells a worker that has checked in, which retitles its windows at once through its report; a
     worker that checks in later reads it in its assignment. The `label` keeps the name the run started with.
   - Events `renamed(from:to:)` and `hostNameChanged(from:to:)` follow, which the trail records with the machine's
     identifier, so `audit show` finds a machine by any name it had.
   - The app: Rename… in the library's context menu and in the Machine menu edits the name in place in the sidebar,
     as Notes and Reminders rename in theirs, and shows a hidden sidebar first. Machine Settings gets a General pane,
     first, with Name and Host Name.
   - The command line: `osmates vm rename <machine> [<name>] [--host-name <host-name>]`, at least one of the two.
   - MCP: `vm_rename`, with `vm` and `name`. It is its own operation kind, `rename`, with the `lifecycle` scope, in the
     operator and full profiles, without the lease. An agent never changes a host name: ssh and the person's scripts
     reach machines by it.
9. **A host name changes while the machine is shut down.**
   - osmatesd writes its ssh_config again at once: `ssh <new>` reaches the machine and the old name no longer does.
     `HostKeyAlias` stays the identifier, so ssh asks nothing about keys.
   - A Linux guest takes it at its next start. Its seed carries it as `local-hostname`, so cloud-init agrees, and
     `guestHostName` has osmatesd run `hostnamectl set-hostname <new>` through the agent at its next answer, and at
     each answer after until it exits 0: ADR-0156 point 10's step, now for every Linux machine.
   - Windows, macOS and FreeBSD keep the names their own set-up gave them; for them the host name is the machine's name
     in ssh. A Windows guest takes a rename only at the restart after `Rename-Computer` runs, so a change made at the
     next start would show a start later, and OSMates restarts no guest by itself; a Windows clone already keeps its
     source's computer name. OSMates never set a macOS guest's names. FreeBSD reads its seed once. Machine Settings
     says where the person changes the guest's own name.
10. **Existing machines.** `config.json` goes to version 2. Its migration from version 1, over the file's JSON object,
    sets `hostName` to `name` and keeps `name`, so every machine shows the name it had and keeps its host name. Version
    1 names are host names and unique, so points 2 and 4 hold. The three readers of a configuration run it:
    `MachineConfiguration.decode`, the volumes' registry and a template image's config. A configuration is written as
    version 2 at its next write, which every start makes; an earlier release leaves a version 2 machine out of its
    library, untouched. A creation's record keeps its shape: a request without a host name takes one from its name,
    which for a record written before is the name itself. The trail, recordings, events and notices keep the names
    they recorded.
11. **Output.** `--json`, MCP's structured content and the schemas carry `hostName`. `vm list` writes the host name in
    parentheses after a name that differs from it; `vm info` and `vm_info` add "Its host name is <host name>.";
    `vm_list` writes "<name> (host name <host name>, <identifier>)", the host name only when it differs. Every
    command's `<machine>` help says "The machine's name, host name or identifier."
12. **The app's words.**
    - Library: "Rename…". Return renames, Escape cancels, a click elsewhere renames, an emptied field or the same name
      sends nothing. A refused name keeps the field editing under "The name “X” is already taken." or "“X” can’t be a
      machine’s name.", with the problem. The sidebar's search matches the name and the host name.
    - Machine Settings > General (`gearshape`): Name, which changes on Return or when it loses focus; Host Name with
      Edit…, a sheet with the field, Cancel and Change, disabled while the machine runs with "Shut down “X” to change
      its host name.". The footer says, for Linux, "A new host name reaches the guest at its next start.", for Windows
      and macOS where the guest's own computer name changes, for FreeBSD "FreeBSD keeps its own host name.". General is
      the pane a machine's first Settings window opens, and the one a link to a pane it doesn't show lands on.
    - Problems: "Enter a name.", "A name has at most 64 characters.", "A name can’t have control or invisible
      characters.", "A name can’t have a slash or a colon.", "A name can’t be a machine identifier.", "Another machine
      is named “X”.", "A machine being created is named “X”.", and for host names the label rule, the two Windows rules
      and the same "Another machine is named “x”.".
    - The Overview's Connect section shows the host name as Host Name. A row's accessibility identifier is
      `machine.<host name>`. Find Machines and Siri match the name and the host name.

## Consequences

- People name machines as they speak of them, in any script, and window titles read "Windows 11".
- A rename changes a label: the identifier stays the address, and nothing that holds an identifier breaks.
- ssh, the guest and scripts keep the host name until the person changes it with the machine shut down. A key's
  `authorized_keys` line keeps the host name it was authorized under in its comment: osmatesd finds the key by its
  type and its bytes and adds no line for a new host name.
- A Windows or macOS guest's own name can differ from the host name, as a Windows clone's already did; Machine
  Settings says so.
- An earlier release doesn't list machines this one started; the release notes say so under Changed.
- `vm list` text holds names with spaces; scripts read `--json` ([ADR-0130](0130-api-versioning-and-published-json-schemas.md)).
- A name an agent chose reaches the person and other agents: one line of at most 64 visible characters, recorded in
  the trail with who set it, on a machine the agent holds `lifecycle` on.
- Where a Linux image keeps `127.0.1.1 <old name>` in `/etc/hosts` and cloud-init doesn't manage it, the line stays;
  systemd-resolved or nss-myhostname answer for the new name.
- `tools/list` grows by `vm_rename`. With the shared `vm` description cut to "Machine name, host name or identifier.",
  full's is 63,809 bytes of ADR-0120's 64,000, and the next tool needs room made first.
- Machine Settings has 12 panes and 43 entries.

## Alternatives

- **One name with looser rules:** a host name can't hold a space, an accent or a script, and ssh, cloud-init and
  Windows each refuse something else.
- **The name in the app alone,** in its defaults: the command line, MCP, the menu bar extra on another Mac and
  Shortcuts would show other names.
- **`hostName` optional, absent meaning the name, without a new version:** an earlier release would load "Windows 11"
  as a host name and fail on it later, where version 2 makes it leave the machine out.
- **The name before the host name in addressing:** point 4 makes the order matter only for runs; host names are the
  ones scripts hold.
- **Names apart from host names, not one namespace:** `osmates vm start ubuntu` could mean two machines.
- **A sheet for Rename…, as Rename Snapshot:** the name is in the sidebar, and Apple's sidebars rename in place.
- **`vm set --name`:** one verb for names, and `vm set`'s settings keep their own help.
- **A default name on `vm create` and `vm_create`:** a script or an agent would read the name back from the result.
- **`Rename-Computer` at the next start:** the name would show a start later, or OSMates would restart the guest.
- **systemd's pretty host name set to the name:** every rename would reach into the guest, and nothing asked for it.
- **Agents changing host names, or a `host_name` argument on MCP's tools:** the host name is the person's, and the
  bytes count against ADR-0120's budget.
- **Folding width and confusable characters:** more rules than a library of a few machines needs; case covers the
  common clash.
