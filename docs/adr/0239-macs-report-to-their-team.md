---
status: proposed
date: 2026-12-06
---

# ADR-0239: A Mac its team approved sends the team a daily report of its machines, which MIT code builds and shows

- Builds on [ADR-0212](0212-account-sign-in-and-entitlements.md) for the account,
  [ADR-0195](0195-organization-policy-through-managed-preferences.md) for managed keys,
  [ADR-0164](0164-free-pro-and-team-editions.md) for the editions and the private package, and
  [ADR-0130](0130-api-versioning-and-published-json-schemas.md) for published schemas.

## Context

- An organization that deploys OSMates through its MDM asks which machines its people run, on which systems and
  versions, from which images, and whether its managed keys hold. Apple's MDM protocol lists installed apps and stops
  there. An MDM that runs scripts can read `osmates vm list --json`, but each MDM needs its own script, and the answers
  are tied to no member, seat or approval.
- Team is sold to organizations by the seat ([ADR-0164](0164-free-pro-and-team-editions.md)), and each seat
  holder's account has three Macs ([ADR-0212](0212-account-sign-in-and-entitlements.md)). The TablePro Account's
  portal already lists a team's members, seats and devices.
- OSMates promised that nothing about machines leaves a Mac: the license agreement, osmates.com's privacy page and the
  guide say so, and ADR-0212 point 18 lists what a signed-in Mac sends.
- `/Library/Managed Preferences` and its property lists can be read by every user of the Mac, so a managed value is no
  secret. A Mac app has no App Attest. A person can install a profile by hand.
- osmatesd is a per-user LaunchAgent started on demand ([ADR-0123](0123-machine-start-at-login.md)). The account's
  daily round runs in it, and only the private package holds the account's network and token code (ADR-0164 point 16).
- The account service is shared with TablePro: one process, one database, one pool. Each API host's metadata follows
  RFC 9728, and `/v2/me` stays as it is.

## Decision

1. **What it is.** A Mac its team approved sends the team one small report a day: the Mac, the app, the managed keys
   in force and each library machine as enums, versions, counts and opaque identifiers. The team's admins see the
   reports on a page labeled Macs in the TablePro Account's portal, approve Macs and remove them from the team. Data
   goes one way: nothing on the service can reach the Mac, and an answer carries a status and a time, never a command.
2. **Who reports.** All five must hold, and the account service checks the last three:
   1. The official app: a build from source has no transport, token or seat, so it sends nothing.
   2. Signed in to the TablePro Account. A Mac that isn't signed in sends nothing.
   3. The account holds a seat in a team whose license has `team_macs` and whose admins turned the Macs page on.
   4. The Mac's forced `OrganizationTeam` (point 9) names that team.
   5. One of the team's admins approved this install, and the service's notice version is set (point 12).

   Each macOS user of a Mac has an install of their own, so one user's library never reports under another's
   approval. A Mac whose account holds a seat only in another team sends nothing, and Settings says why.
3. **Asking and approval.** Only the MDM's key asks: once the person is signed in and `OrganizationTeam` is forced,
   osmatesd asks the team to take this install's reports, with the version of the notice the person was shown. The
   install waits, and sends nothing, until an admin approves it in the portal, one Mac or all waiting Macs at once.
   `TeamMacReporter` makes no report and writes no team's key until the service's last answer for that team is
   `active`, so the MIT side holds the rule as well as the service. A forced key alone doesn't prove the organization
   set it, since a person can install a profile by hand; an admin's approval is the organization's own act on that
   Mac. No enrollment secret goes in a profile.
4. **The person's part.** Every path needs the person's own sign-in. Before it, Settings > Account says "Your
   organization asks this Mac to report to its team after you sign in." and nothing is fetched. After it, Settings >
   Account names the team ("Reports to Acme"), says what goes, and shows the exact report (Show Report): the kept one,
   or before the first, what one holds now. The line says "Waiting for your team's approval." until approval and the
   day of the Last report after it, and a refusal says why. Signing out withdraws the install's request and stops the
   reports. With the key forced the person can't leave the team on this Mac, and the section's footer says "Managed by
   your organization."
5. **The report.** `TeamMacReport` in `OSMatesDomain` is the body of the account service's
   `PUT /v2/devices/{id}/report`, encoded with sorted keys and the `/v2` API's snake_case names, at most 256 KiB. Its
   members, enums, patterns and bounds are the service's, so a report that passes `check()` passes there:
   - `id`, a UUIDv7 that makes a resend idempotent, whose time is the start of the UTC hour it was made, so it says
     no more than the hour the service keeps;
   - `app`: `version` and `channel` (`stable` or `beta`); `edition` (`free`, `pro` or `team`);
   - `macos`, digits with the build in brackets, such as `27.0.1 (26A434)`; `model`, the model code such as
     `Mac16,10`; `memory_gib`; `library_free_gb` in steps of 10 GB rounded down; `secure_enclave`, whether the
     account's key can live in a Secure Enclave;
   - `managed_keys`, at most 64, each managed key in force by its `name` with `value_sha256`, the SHA-256 of its
     value, and `managed_problems`, their count;
   - `audit_export`, only while a daily audit export is set: `last_day`, the UTC day of its last run, and `ok`;
   - `ephemeral_machines`, a count, and `machines`, at most 256, each non-ephemeral library machine with:
     - `id`, HMAC-SHA256 of its identifier under a key of this install and team;
     - `system`, `macos`, `linux`, `windows` or `freebsd`, from its configuration;
     - `version`, only when it matches `^[0-9]{1,4}(\.[0-9]{1,4}){0,3}( \([0-9A-Za-z]{1,12}\))?$`;
     - `source`: `catalog`, `restore_image`, `disc`, `import`, `registry` or `other`; `catalog_image`, the template's
       ID, only for a `catalog` template OSMates ships; `image` (`repository`, `digest` and `signer_key_id`, the key
       ID that verified it) only for a `registry` pull from a repository the forced `ImageRepositories` names, so a
       pull from any other registry is its source alone;
     - `egress`, `shares` on or off, `clipboard` and `sandbox` (`none` or `agent_sandbox`), as the managed keys narrow
       what runs;
     - `cpus`, `memory_mib` and `disk_gib`.

   `docs/reference/schemas/<major>/files/team-mac-report.json` publishes its schema, with each pattern and bound,
   from the type ([ADR-0130](0130-api-versioning-and-published-json-schemas.md)). JSON Schema's `pattern`,
   `maxLength` and `multipleOf` join the keywords OSMates writes. `check()` holds the same bounds and patterns, and a
   report that fails it is never kept or sent.
6. **What never goes.** Machine names and host names; the Mac's name, serial number and hardware UUID; any text a guest
   reported, its operating system line, kernel, host name and addresses among it; `ImageSource.location`; file, folder
   and share paths; guest user names; `EgressRules`, `OrganizationTeam` and other managed values, which go as a hash;
   the audit trail's records, head and `seq`; running state, start times and counts of use; screens, input,
   recordings, agent sessions, MCP clients, credentials and USB devices; CI repositories. Crash and usage reports keep
   their own switches ([ADR-0126](0126-optional-crash-reports-and-usage-statistics.md)). The portal shows the Mac by
   the name the account already holds for it (ADR-0212 point 18), so the report carries none.
7. **Building it.** `TeamMacReport.make` builds the value from host records only: the library's configurations, the
   policy, the audit export's schedule, the entitlement, `HostFacts` and the library volume's free space, which reads
   as 0 when it can't be read. Every field is a number, an enum, a version that passed its pattern, a digest, a key
   ID or an ID from OSMates' own catalog, so a machine's name, a path, the Mac's name or anything a guest wrote can't
   reach it. A macOS machine's version is `MacOSRecord.version`, digits only, else its restore image's; another
   system's is its image's. Tests plant names, paths, host names and addresses in every field a machine and the Mac
   carry, and find none in the encoded report.
8. **Keeping it.** `TeamMacReporter` in `OSMatesApplication`, composed in osmatesd, builds the report, keeps it and
   keeps the HMAC keys through the `TeamMacReportStore` port, which Platform's `FileTeamMacReportStore` implements in
   `~/Library/Application Support/OSMates/TeamReport` (0700):
   - `report.json` at 0600, the last report made, replaced by each newer one: pending until the service takes it,
     then the one Show Report shows as sent;
   - the HMAC key, 32 random bytes per team, `<team>.key` at 0600, kept across sign-ins so a machine keeps its `id`;
   - `state.json` at 0600: the team and its name as the account service gives it, the last status the service gave
     or why it refused the request, the notice the request carried, the report it last took and when, and the time
     of the next, which the login job and Settings read.

   The report file is exactly what `encoded()` writes; a file that isn't, or fails `check()`, is deleted. Signing out
   deletes the report and the state and keeps the keys. A key that names another team or none, once the service heard
   the withdrawal, deletes the earlier team's key, report and state, and so does an answer for another team. Removal
   from the team deletes the key and the report, and the state keeps `removed` until the next sign-in.
9. **The managed key.** `OrganizationTeam`, a string: the team's ID as the portal shows it, `team_` and 26 lowercase
   base32 digits. A value of the wrong type or form reads as not set, with a `ManagedProblem`, so a broken profile asks
   nothing. It names a team, opens nothing, and is no secret. `osmates policy` prints it.
10. **When it goes.**
    - In the account's daily round, after the entitlement, the account and its Macs, with the same access token, so
      it adds no refresh: the withdrawal of a request to a team the key no longer names, the request while the
      install holds none under this build's notice, the standing while it waits, and once approved a new report, the
      first at once and each later one from an hour before the service's `next_report_after`.
    - At osmatesd's start without a refresh due, only when the last report is more than 24 hours old and an access
      token under 15 minutes old is in memory.
    - A failed connection, a 429 or a 5xx tries again with full jitter, from 60 seconds doubling up to 6 hours, or
      after `Retry-After` when that is later. A try again sends the kept report, so the service writes it once.
    - The login job starts osmatesd at login on an install the team approved (ADR-0123 point 5), and an MDM can keep
      OSMates' login items on with `com.apple.servicemanagement`.
11. **The answers.** Each route answers `status` (`waiting`, `active` or `removed`) and `next_report_after`, from 1 to
    24 hours, and the service keeps a report only while the install is `active`.
    - `removed` deletes the team's key and report and asks no more until the next sign-in.
    - 404, a request the service lost, and 403 `forbidden` on the standing or a report, a request made under another
      notice, ask again.
    - The request's refusals say why in Settings: `seat_required`, or 404 for a team the account isn't in, as no
      seat; `feature_required` as a plan without the Macs page; `forbidden` as a team that takes no report.
    - Any other refusal waits for the next round.
    - Nothing else ever comes back: no command, script, policy or address.
12. **The service's gates.** The app sends only to a server whose RFC 9728 metadata on `api.osmates.com` names
    `team_macs_notice_version`, and only when it is this build's notice (`TeamMacReport.noticeVersion`), as
    `device_install_id_supported` gates `install_id`. The service names it, and takes any request, status or report,
    only once its configuration names the notice version, which is set when the privacy policy and terms that
    describe the reports are live, and keeps an install's reports only under the notice version its request carried.
    Everything new on the service is off by default.
13. **Placement.** MIT code decides and shows what is collected; the private package only carries it; the service
    alone decides who may report.
    - `OSMatesDomain`: `TeamMacReport`, its checks and its schema; `TeamMacReportState`; `AccountTeamID`.
    - `OSMatesApplication`: `TeamMacReporter` and its port. `AccountContext.teamReports` hands the reporter to the
      official account.
    - `OSMatesPlatform`: `FileTeamMacReportStore`, and `OrganizationTeam` in `ManagedPreferences`.
    - Presentation and the command line: Settings > Account's line, the notice and Show Report, and `osmates account`'s
      lines and `osmates account report`.
    - The private package: the resource metadata, the request, standing, withdrawal and report calls over the
      account's DPoP client, the backoff and the answers. No edition is read on the Mac: the service refuses a lapsed
      team.
14. **The edition.** `EditionFeature.teamMacs`, code `team_macs`, "Your team's Macs on the web", is Team's. It gates
    nothing on the Mac; the service checks the license. No new plan or product.
15. **Reaching it.** `teamReport`, read-only, gives the app and the person the team `OrganizationTeam` names, the
    install's state and the kept report, or, before one is made, one made now from a key of its own that is neither
    kept nor sent. `osmates account` prints the line and `osmates account report` the report exactly as it goes. An
    agent's session gets nothing of it, and MCP doesn't change.
16. **Never.** A relay, remote control, a browser view of a machine; screen, input, shell, file or clipboard paths
    through the service; scripts or commands on Macs or guests, restarts, update installs, machine creation; wipe,
    lock or recovery keys; keys from the web that add trust (`ImageRepositories`, `ImageSigningKeys`,
    `AuditExportFolder`, `AuditExportKeep`); reports from Free without an account, from a build without the private
    package, or before an admin approved the Mac; report data in product analytics or support chat.
17. **Words.** The page is Macs. A Mac's time is its Last report. A Mac not yet approved is Waiting for approval, and
    its action Approve. The admin's action is Remove from team. A Mac's issues are Problems. Settings says "Reports to
    <team>".

## Consequences

- An organization sees its approved Macs and their machines on the web, at most a day behind, without a script per
  MDM, and its people see the exact report.
- Anyone can read the schema and build a receiver for it; the hosted page is what Team sells.
- A report is the Mac's own word: no App Attest on a Mac, so it is evidence, not proof. A Mac can hide its own state.
- A Mac where nobody logged in, or where osmatesd never started, sends nothing, and its Last report says so.
- A Mac without a Secure Enclave keeps a software key, which the report says and the portal flags.
- The license agreement, osmates.com's privacy page, the TablePro Account's privacy policy and the guide describe the
  reports before the service's notice version is set.
- The account service gains its own tables, routes and portal page, off by default, and a new member in its metadata.

## Alternatives

- An enrollment token in managed preferences: anyone who can read the Mac's preferences could add Macs to the team.
- A report built in the private package: nobody could check what it holds.
- A gate on the edition on the Mac: a lapse would decide on the Mac what the service already decides.
- Reports on every change, and a history of changes: more requests and rows on a shared service, and a log of use.
- The audit trail's head in the report: tamper evidence, but a daily sign of use; it waits for a decision of its own.
- Machine names with an opt-in key: the main personal field, and an identifier the HMAC already gives.
- A free MDM inventory guide alone: kept for every edition, but it ties nothing to members, seats or approval.
