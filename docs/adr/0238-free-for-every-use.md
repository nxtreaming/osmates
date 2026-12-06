---
status: accepted
date: 2026-12-06
---

# ADR-0238: OSMates Free is for every use, and what a company needs first is in every edition

## Context

- [ADR-0164](0164-free-pro-and-team-editions.md) made work use need Pro or Team, and gave Free two machines at once.
  The rule on who uses Free lived in the terms alone, since the app never asks.
- Free virtual machine apps for the Mac now include work, with no machine limit, Start at Login, sandboxes for agents
  and CI jobs in throwaway clones.
- Every feature's code is MIT, and the private package holds only the account (ADR-0164 point 16).

## Decision

1. **Who uses Free.** Free is for anyone, for any purpose, work included, at an organization of any size. The license
   agreement and the terms say so for every version of the official app. The app still never asks.
2. **What every edition has.** These move into every edition:
   - any number of machines at once, within Virtualization.framework's two macOS machines;
   - Start at Login and the start after a power failure;
   - keeping the Mac awake while a machine runs;
   - the agent sandbox preset;
   - making templates, and the macos-xcode template;
   - CI runners: GitHub runner pools and the GitLab executor;
   - organization policy, whose keys already applied everywhere.

   `EditionFeature` loses `moreMachines`, `startAtLogin`, `keepMacAwake`, `agentSandbox`, `templates`, `ciRunners`
   and `managedPolicy`, with their gates, words and codes. An account that still lists those codes is read as before,
   since `EditionFeature(code:)` leaves an unknown code out.
3. **What Pro and Team add.** Pro adds, in this order: `proxyCredentials`, `recordingExport`, `trajectories`,
   `testMatrix`, `templatePush`, `watchdog` and `unattendedUpdate`. Settings > Account and `osmates account --help`
   list them in that order. Team adds `auditExport`, `sharedImages`, `teamMacs` (your team's Macs on the web,
   [ADR-0239](0239-macs-report-to-their-team.md)) and seats.
4. **No edition limit on machines.**
   - `Entitlement.machineLimit`, `Entitlement.freeMachineLimit`, the code `editionMachineLimit`, `StartLimit`,
     `StartWait.limit`, the creation step `waitingForMachine` and `VirtualMachineSupervisor.editionChanged()` go,
     and so do MCP's sentence on the limit and the daemon's loop over the account's changes.
   - osmatesd's line holds macOS starts only, for the framework's two places, and never reads the edition.
   - A session's instructions wait only for the organization's keys and the newer release osmatesd found
     ([ADR-0240](0240-osmatesd-finds-newer-releases.md)), never for the edition.
5. **The setup assistant.** Its `edition` tool goes; the model calls `images` and `limits`.
6. **Prices.** Prices stay on osmates.com and in the account service (ADR-0164 point 1). Pro's price does not change
   at 1.0, and never goes below early access's ([ADR-0222](0222-pro-early-access-before-one-point-zero.md)).

## Consequences

- A company runs Free on any number of Macs, with any number of machines on each.
- 0.2.0 keeps its gates until a Mac updates. The account keeps granting the retired codes, so 0.2.0's Pro Macs keep
  them.
- osmates.com's guard accepts codes the pinned app doesn't know on early access, and refuses Team codes there.
- The 0.3.0 release notes list the removed code, field, step and feature codes, as
  [ADR-0130](0130-api-versioning-and-published-json-schemas.md) keeps no earlier form before 1.0.
- A `TestEdition` file that names a removed feature no longer decodes; a developer writes it again.
- The release soak still imports an activation file, to check the account.

## Alternatives

- Free at work under a size line, such as fewer than 250 people and under 10 million USD a year: the app can't check
  it, and free apps that include work have no such line.
- Keeping the machine limit and unattended runs in Pro: they are what a company hits first, and free apps include them.
- A lower price with the work rule kept: it doesn't answer a free app that includes work.
- Selling only Team: there is nothing to sell before 1.0.
- Moving new Pro code into the private package: ADR-0164 point 16 keeps only the account there.

## Amendments

- Point 3 is rewritten in place by [ADR-0239](0239-macs-report-to-their-team.md) on 2026-12-06: Team adds `teamMacs`,
  its admins' page of the team's Macs, which gates nothing on the Mac.
- Point 4 is amended in place by [ADR-0240](0240-osmatesd-finds-newer-releases.md) on 2026-12-06: a session's
  instructions also wait for the newer release osmatesd found, read with the keys.
