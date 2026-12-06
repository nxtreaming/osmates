---
status: accepted
date: 2026-11-13
---

# ADR-0196: The audit trail exports as JSON Lines that keep each record's hash, and osmatesd exports it each day into a folder an organization names

- Builds on [ADR-0098](0098-persistent-audit-trail-with-hash-chains.md) for the trail and its chain,
  [ADR-0195](0195-organization-policy-through-managed-preferences.md) for managed keys and
  [ADR-0164](0164-free-pro-and-team-editions.md) for the edition.

## Context

- An organization keeps its own record of what its people's agents did, in a store it controls: a log collector, a
  SIEM or a share nobody on the Mac can change. The trail stays on the Mac, and `audit show --json` prints its lines
  without a time range or a word on the chain, run by a person.
- A line of the trail verifies by itself: its hash is the SHA-256 of its bytes without the hash member, and `prev`
  names the record before (ADR-0098 point 4). A run of lines verifies once the `prev` of its first is known.
- A program that runs as the person can rewrite the trail and its chain (ADR-0098 point 14). A copy kept elsewhere is
  the check that reaches furthest back.
- osmatesd starts on demand and runs until the person logs out; nothing is recorded while it doesn't run.
- A collector that reads a folder while a file is written takes half of it.
- Team is the edition sold to organizations, and ADR-0195 gives them managed keys through one policy service.

## Decision

1. **The file.** JSON Lines, UTF-8, `\n` after each line, named `osmates-audit-<UTC time>.jsonl`.
   - Line 1 is the header: `type` `export`; `schema`, the URL of `files/audit-export.json` under the API's major;
     `exported`; `since` when asked; `until`; `after`, the seq the export goes on from; `machine` and `client` when
     filtered; `version`.
   - Then the trail's lines as stored, byte for byte. Without a filter, a line that is no record is kept too.
   - The last line is the end: `type` `exportEnd`, `records`, the lines between, and `chain`: `checked`, `first`,
     `last`, `prev` (the first record's), `hash` (the last record's), `problems`, `problem` (the first line whose check
     failed, by the trail's file and line) and `pruned`, the records retention removed as a `prune` record of the range
     names them.
   - A reader hashes each record as ADR-0098 point 4 says, checks each `prev` against the line before and the first
     against the export before (its `chain.hash`), and the end's count. A file without its end was cut short.
   - `AuditExportLine` gives the schema of a line, `docs/reference/schemas/<major>/files/audit-export.json`, which the
     header names.
2. **The range.** From the first record at or after `since`, or after the seq `after` names, or the trail's first,
   through every line after it, up to the first record past `until`, which is the export's own start by default. The
   range is a run of seqs, so a clock set back leaves no record out.
3. **Filters.** `machine` by name or identifier, with the identifiers and names the trail's machine index gives it,
   as `audit show <machine>` finds a machine; `client` by an agent client's name as `by.client` holds it, in any case.
   A result and a job's end go with the call their `ref` names. A filtered export holds the records it keeps, and its
   chain check still reads the whole range.
4. **The check while exporting.** `AuditChainCheck`, in Domain, reads the range's lines once in order and keeps no
   line: each line's hash, each seq after the one before, each `prev`, and each hole against the `prune` records of the
   range. It keeps 1,000 problems and counts the rest. The export writes everything past a problem; the end names the
   first.
5. **`osmates audit export`.** `[--since <date>] [--until <date>] [--machine <m>] [--client <name>] [--to <file>]
   [--json]`. `AuditExporter`, in Application, reads `auditRecords` as `audit show` does and writes through
   `AuditExportFiles`. Platform's `FileAuditExportFiles` writes `.<name>.partial`, 0600, in a folder it makes 0700,
   ends it with `F_FULLFSYNC` and names it with `renamex_np` and `RENAME_EXCL`, so a collector sees whole files and no
   export replaces a file. `--to -` writes to standard output; `--json` prints `AuditExportResult`. It exits 1 after
   writing when the check found a problem. Control-C removes what it wrote.
6. **The daily export.** `AuditExportScheduler` runs in osmatesd.
   - The folder and the count are the person's (`osmates audit schedule <folder> [--keep <n>]`, `--off`), kept in
     osmatesd's defaults, or the organization's: ADR-0195's domain gains `AuditExportFolder`, an absolute path or one
     that starts with `~/`, and `AuditExportKeep`, 1 to 3,650, 30 without it. Each managed key wins on its own; the
     person can't change a managed folder or count, or turn a managed folder's export off, and the refusal names the
     key.
   - It looks 60 seconds after osmatesd starts and then at most an hour apart, since macOS announces no change of a
     profile. It exports a day after the last export to the folder, an hour after one that failed, and at once to a
     folder it has not exported to.
   - Each export goes on after the last record of the one before into the same folder, which `AuditExportProgress`
     keeps in osmatesd's defaults: its header's `after` and its first record's `prev` tie it to the one before, so a
     rewrite of the trail between them shows as `notInChain`. The first export to a folder holds the whole trail.
   - It removes the oldest exports past the count, by name. It touches no file but an export's.
   - A folder inside OSMates' own `~/Library/Application Support/OSMates` takes no export.
   - Each run is osmatesd's `event` record `auditExported`, with the folder, the file, the records, `first`, `last`,
     `hash`, the problems, the first problem and the exports it removed; a run refused or failed has that outcome and
     why. `audit schedule` shows the last run and the next.
7. **The edition.** `EditionFeature.auditExport`, "Audit export", is a Team feature: its `edition` is `team`, and a
   refusal of a Team feature says it needs OSMates Team. `audit export` and setting a folder or a count are `add`;
   turning it off needs none; each daily run is `keep`, which a lapse refuses, as ADR-0164 point 9 refuses exports. A refused run is recorded and writes nothing. A managed folder needs the edition too.
8. **Reading an export back.** `audit verify --against` takes an export, or a folder of them, beside kept copies of
   the trail. `AuditExportReading` checks its header, its records as a run (holes too when it has no filter), its end
   against them and the problems the end recorded, and the command compares each record with the trail's of the same
   seq. Anyone who can write the folder may have written the file, so `audit-export` is a fuzz target.
9. **Who reaches it.** `auditExportSchedule` and `changeAuditExportSchedule` are the app's and the person's
   requests, and the trail records the change. No MCP tool, resource or agent's session reaches them, and tools/list
   doesn't change. The person's `audit export` reads as `audit show` does, which the trail doesn't record.

## Consequences

- An organization collects every record of every Mac into a store of its own, at most a day behind, and checks it
  without OSMates. A Mac that reports to its team also gives the day and the outcome of its last export, never the
  folder or a record, so a Mac whose export stopped shows on the team's Macs page
  ([ADR-0239](0239-macs-report-to-their-team.md)).
- An export proves only as much as the place it is kept: one in a folder the person's account can write can be
  rewritten with the trail. A collector that ships each export off the Mac keeps the check.
- A folder macOS guards, such as Documents or a network volume, may make macOS ask once whether OSMates may use it;
  a refusal is a failed run, tried again an hour later.
- The first export to a folder holds the whole trail, up to its 1 GiB.
- A Mac where osmatesd doesn't run exports nothing and records nothing.

## Alternatives

- osmatesd writing the command line's export too: it would write where the person's terminal can and osmatesd may
  not, and the command reads the same pages anyway.
- Each record re-encoded with a canonical hash (RFC 8785): ADR-0098 hashes lines as they are, so the stored lines
  verify without one.
- Each line wrapped as a string in an envelope: exact too, but a collector would get strings in place of records.
- A manifest beside each export: two files a collector must keep together.
- Signing each export: OSMates keeps no key that the person's account couldn't use too (ADR-0098 point 14).

## Amendments

- Point 7 is amended by [ADR-0238](0238-free-for-every-use.md) on 2026-12-06: it no longer names
  `EditionFeature.managedPolicy`, which is gone.
- The first consequence is rewritten in place by [ADR-0239](0239-macs-report-to-their-team.md) on 2026-12-06: a Mac
  that reports to its team gives the day and outcome of its last export.
