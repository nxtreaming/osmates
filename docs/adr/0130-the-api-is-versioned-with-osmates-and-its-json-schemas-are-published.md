# ADR-0130: The API is versioned with OSMates, and its JSON Schemas are published

- Status: proposed. Roadmap DV-09, in two parts. Part 1, the contracts: the failure contract and the exit statuses on
  both surfaces, no `null`, JSON Lines and U+2028, the codes, `Milliseconds`, the reference of inputs, names, codes and
  statuses, and the baseline check. Part 2, the output schemas: the generator, each command's and tool's declared
  output, and strict validation in the tests and the group run. Accepted once part 2's first CI run on main passes the
  reference step, the Schemas job and the API baseline step, and the group run has validated every `--json` output it
  reads against the reference. Amends:
  - points 2 and 7 of [ADR-0092](0092-user-docs-live-in-this-repository-and-osmates-com-publishes-each-releases.md):
    `make docs-reference` also writes `docs/reference/api.json` and `docs/reference/schemas/<major>/` from a hidden
    `osmates api-reference`, and osmates.com serves `docs/reference/schemas` at `/schemas/`; with part 2, `mcp.json`
    carries each tool's `outputSchema`;
  - point 2 of [ADR-0036](0036-mcp-surface.md): structured content never holds `null`; with part 2, points 7 and 9:
    each tool's structured content has a published schema that tools/list does not carry, and the `info` and `events`
    resources have schemas;
  - points 5 and 6 of [ADR-0104](0104-a-failure-says-what-to-do-once-and-every-surface-renders-it.md): with `--json` a
    failure's last line on standard error is its error object; a refusal found while a command runs is `wrongInput`;
    every `isError` result carries `error`;
  - point 8 of [ADR-0031](0031-jobs.md): a followed job that is cancelled ends the command with `jobCancelled`, 130
    when the command's own Control-C cancelled it, else 1, or 125 from `osmates run`;
  - point 4 of [ADR-0098](0098-osmatesd-keeps-a-chained-audit-trail-that-outlives-machines.md): a record's bytes go
    through the JSON escaping of ADR-0102 before they are hashed;
  - point 3 of [ADR-0102](0102-what-a-guest-made-reaches-agents-marked-bounded-and-apart.md): JSON escapes U+2028 and
    U+2029 too;
  - point 9 of [ADR-0095](0095-companies-pay-per-user-for-official-builds-and-a-license-file-locks-nothing.md):
    `license --json` leaves out a missing license and problem;
  - [ADR-0006](0006-project-structure-and-tooling.md): the module `OSMatesAPI`, `make api-baseline`,
    `scripts/check-schemas.py` with `scripts/jsonschema-requirements.txt`, and CI's baseline step and Schemas job;
  - with part 2, points 1 and 8 of [ADR-0120](0120-the-tool-list-has-a-size-budget-that-ci-holds.md): the budget and
    the lint hold what tools/list carries, and output schemas are not in it;
  - with part 2, point 16 of [ADR-0117](0117-a-windows-machine-from-another-app-keeps-its-system-uuid.md):
    `vm import --check --json` prints `ImportSurvey` as a declared alternative, `vm_import`'s check gives it as
    structured content, and `--preparation-disc` takes no `--json`;
  - point 1 of [ADR-0104](0104-a-failure-says-what-to-do-once-and-every-surface-renders-it.md): `wrongInput` is
    what was given that is wrong, a machine request's value among it (roadmap FX-79).
  Point 5 and the amendment of ADR-0095's point 9 are amended by
  [ADR-0141](0141-the-license-file-is-withdrawn-and-osmates-says-nothing-about-payment-until-paid-editions-are-decided.md):
  `osmates license` is withdrawn, and with it `license --json`: 32 commands take `--json` and the repository holds
  115 schema files.
  Roadmap FX-72 and FX-79 amend points 6 and 7 in place (2026-11-01): help exits 0 as ArgumentParser's, and a
  machine request's problem is `machineRequestRefused`, 65, on both surfaces.
  Points 5, 6, 7 and 10 are amended by
  [ADR-0143](0143-agents-drive-machines-with-osmates-agent-in-the-session-mcp-opens.md): every tool declares an output,
  `screen_capture`, `input_actions`, `vm_stop` and `control_release` included; an `osmates agent` command prints its
  tool's structured content as one line, ends a failure with MCP's error object on standard error's last line and exits
  by its kind; `api.json` names each one's tool.
  Amended by
  [ADR-0147](0147-linux-and-macos-machines-from-other-apps-come-in-by-their-disks-and-disks-go-out-as-raw-or-qcow2.md)
  on 2026-11-03: `ServiceError.exportRefused` with `DiskExportProblem`, `SpacePurpose.export`, `JobResult.exported` and
  `vm export --json` printing `DiskExportResult` join `api.json` and its schemas.
  Amended by
  [ADR-0086](0086-egress-is-filtered-in-the-worker-and-on-virtualization-only-while-a-policy-limits-it.md)
  on 2026-11-03: `api.json` gains `files`, each a file OSMates writes for people to read with its path, its form and
  its schema under `schemas/<major>/files/`, which `APIReference` compares as outputs; the egress log is the first.
  `vm_run`'s output schema gains a required `machine`, the clone's identifier.
  Amended by [ADR-0150](0150-mcp-clients-on-this-mac-reach-osmates-over-http-through-osmates-remoted.md) on 2026-11-04:
  `osmates remote status`, `set`, `tokens`, `token create` and `connections` print `RemoteStatus`, `[RemoteToken]`,
  `RemoteTokenCreated` and `[RemoteConnection]` with `--json`; the code `remoteTokenRefused` joins; an agent session is
  a string, `<pid>@<start>` or `remote:<id>`, wherever an output names one.
  Amended by [ADR-0151](0151-the-persons-macs-pair-on-this-network-and-an-agent-drives-another-macs-machines.md) on 2026-11-04: `osmates remote devices` with `--json` and its schema, `remote set network`,
  `remote pair`, `remote unpair`, `remote key allow` and `remote key new` (both with `--json`), `deviceKey` in
  `remote status`, and the codes `deviceNotAllowed` and `deviceProtocolMismatch`.
- Date: 2026-10-31; part 2 2026-11-01
- Evidence, part 1: `CommandLineFailureTests` (every failure in text and JSON, its status, the error object as one line,
  a guest's U+2028, `namesEveryExitStatus`, `aProgramsEndFitsAnExitStatus` with 256, 381, a negative status, signal 40
  and signals no guest has, `aLineOfJSONLinesIsOneLine`), `CommandLineRecoveryTests`, `CommandLineCopyTests` through
  `CommandLineRecovery.render`, `ServiceErrorCodesTests`, `ServiceErrorTextTests.aConvertibleErrorIsExplainedAsItsCase`,
  `ExplanationTextTests.everyCaseIsSampled`, `XPCTransportErrorTests` (no session, a cut reply),
  `GuestAgentClientTests.refusesASignalNoGuestHas` and `takesALinuxRealTimeSignal`,
  `GuestTextTests.escapesLineSeparators`, `AuditLineTests.aLineSeparatorInANameStaysInItsLine`, `APIDocumentTests`,
  `APICompatibilityTests` (each rule, both ways where it has two), `APIBaselineTests` (no baseline, 0.x, a removed
  argument at 1.1.0 and 2.0.0, an added tool at 1.0.1, 1.1.0 and 1.0.0, a version below the baseline, a positional key
  at 1.0.0). Every tool result an MCP test reads, of `tools/call` or `tasks/result`, goes through `ToolResultCheck` (no
  `null`, `error` on every `isError` result), which `ToolResultCheckTests` shows failing a result without `error` and
  one with a `null`; `MCPApprovalTests.aRefusedOrExpiredQuestionFailsWithItsCode`,
  `VirtualMachineToolboxTests.aCancelledJobsStatusSaysSo`, `aWriteThatReadsBackOtherBytesFailsWithItsFields` and
  `resizeOfAVirtualizationMachineSaysShownOrKept` read the codes, kinds and kept fields;
  `ElementToolsTests.listsElementsIndentedByDepth` without `truncated`, `MCPServerHandoffTests.handsOverOnce` with
  `otherBuild`, `GuideTests.siteLinkProblemsAreTheSitesPages` with a schema link. `make docs-reference` writes the same
  files twice without `osmatesd`. In the group run on the host, `IntegrationTests.APIErrors` reads the error objects of
  a missing machine from `vm info` and `vm exec`, of a stopped machine, of a refusal while running (65, `wrongInput`),
  the usage text of a wrong command line (64), and the events of a machine it makes as JSON Lines. Roadmap FX-72 and
  FX-79: `scripts/docs-reference.sh` runs every command's `--help`, `-h`, `help`, `--version` and a wrong command line
  against the built `osmates`; `CommandLineFailureTests` (`eachFailureExitsWithItsStatus`,
  `aMachineRequestsProblemIsWrongInputWithItsCode`),
  `ExplanationTextTests.kindsSayWhetherToTryAgainOrHandOverAnotherFile`,
  `MachineLibraryTests.refusesARequestsLocaleAsWrongInput`,
  `SupervisorCreationRefusalTests.aRequestRefusedAfterTheCopyKeepsTheFile` and `VirtualMachineToolboxCreationTests`
  (`vmCreateRefusesTheRequestBeforeTheJob`, `vmCreateTakesTheLocale`).
- Evidence, part 2, unit tests: `TypeSchemaTests` (required and optional properties, nested types as `$defs` by name, a
  tree as a `$ref`, sets, maps with a `CaseIterable` key, formats, a described `JobID` inside a synthesized struct, an
  `EncodedCases` enum as `oneOf` with labels, `_0` and `{}`, `HostText` in both forms, and each refusal with its type
  and path, a map keyed by a plain struct, an optional in an array, an `init(from:)` that decodes nothing and a type
  that needs a value of itself among them), `DomainSchemasTests` (each described type's placeholder round-trips and its
  samples validate strictly in both forms; `trailLines`: lines `AuditLine` writes, a guest's strings and a cut detail
  among them, meet `AuditTrailLine`'s schema and decode as it), `VirtualMachineIDTests`, `SchemaValidatorTests`,
  `APIDocumentTests.aCommandCarriesItsOutputsAndTheToolsSortByName`, `APICompatibilityTests.outputsReadFromTheirFiles`
  (a command's output and alternative, both error objects, a tool's output and a resource's schema, each both ways) and
  `anyOfBranchesByTitle`, `ReferenceVocabularyTests` (an argv's command with the default subcommands, each command's
  form, checks and alternative, and every schema path `api.json` names opens), `GuestFieldsSchemaTests`,
  `ToolOutputsTests`, `JobStatusOutputTests` (a succeeded job of every `JobResult` case meets its titled branch of
  `job_status`), `ToolSchemaTests.outputSchemasStayOutOfToolsList` (no profile's tools/list, 2026-07-28 or 2025-11-25,
  has `outputSchema`; `MCPStaticSurfaceTests` prints the digests of ADR-0102 unchanged),
  `GuestDataMarkingTests.resourcesAreMarked` (the `info` and `events` resources meet their schemas), and
  `ToolResultCheckTests`: every tool result an MCP test reads validates strictly against its tool's schema, or
  `mcp/error.json` and the tool's schema for a failed check's fields. A scratch change that added a field to `vm_list`'s
  result failed 5 MCP tests at the check, and was not committed.
- Evidence, part 2, the reference: `make docs-reference` writes the same files twice without `osmatesd`.
- Evidence, part 2, the group run: `IntegrationEnvironment.finished` validates every `--json` output the suites read
  strictly against the committed schemas, and `IntegrationTests.APIOutputs` (`theHostsOutputs`, `aMachinesOutputs`) runs
  the `--json` commands no other suite reads, on a library Debian 13 machine, a clone of the Windows base and a clone of
  the macOS base, one at a time; `IntegrationTests.WindowsImport` reads each source's `vm import --check --json`.

## Context

- Scripts and agents use two surfaces. The command line: 35 commands take `--json` and print the Codable value they
  hold, pretty, with sorted keys and ISO 8601 dates. Four of them print one of several types by flag: `vm set`,
  `vm exec` with `--detach`, `vm import` with `--check`, `diagnostics` with `--list`. MCP: 40 tools take JSON Schema
  arguments and answer with text and, unless the result has an image, structured content.
- Failures: an `Explanation` with `code`, the `ServiceError` case's name the audit trail records, a `kind` and up to
  two actions ([ADR-0104](0104-a-failure-says-what-to-do-once-and-every-surface-renders-it.md)). Many paths miss it.
  On the command line, any other error is ArgumentParser's text and 1, a refusal found while a command runs is reported
  as a usage error with 64, a cancelled job prints on standard output and exits 0, and with `--json` a script still
  gets text. On MCP, bad arguments, approvals, a cancelled job and a failed check are `isError` results without `error`.
- `null` appears in MCP results (`exit_code`, `signal`, `frame_id`, `truncated`, `element`, `network`, `clock`) and in
  `license --json`, while the rest of the outputs leave out what is unknown.
- `vm events --json` prints pretty objects one after another, neither one JSON value nor JSON Lines. OSMates escapes
  C1 and hidden characters in JSON, but U+2028 and U+2029 pass raw, and Python's `str.splitlines` splits on them: a
  guest's string could forge a line of a JSON Lines stream, or of the audit trail, which stores lines as encoded.
- `make docs-reference` writes `cli.json` and `mcp.json` from the built `osmates`. No output has a schema, nothing says
  what a script may rely on, and nothing notices a change that breaks one.
- Nothing is released. The first beta is 0.1.0, each beta a new 0.N.0, fixes 0.N.P, and 1.0.0 comes at M8 (owner
  decision). Tags are `v<x.y.z>`, with `-beta.<n>` for a beta; every release, beta or not, moves the branch `site`.
- SemVer 2.0.0: "Major version zero (0.y.z) is for initial development. Anything MAY change at any time." From 1.0.0 an
  incompatible change takes a new major, a compatible addition or a deprecation a minor, a fix a patch.
- MCP 2025-11-25 and 2026-07-28: a schema without `$schema` is JSON Schema 2020-12; a `$ref` to a network URI must not
  be followed by default; `outputSchema` is optional, and once listed, results must conform.
  [ADR-0120](0120-the-tool-list-has-a-size-budget-that-ci-holds.md) holds tools/list within 64,000 bytes, and full's
  list takes 53,332: output schemas would not fit.
- Swift's synthesized Codable decodes as it encodes: properties by name, an optional left out when nil, a raw enum as
  its value, an enum with associated values as one key naming the case with its values under labels or `_0`, `_1`.
  About 190 types sit under the outputs; 18 write Codable by hand, among them `HostText`, which encodes as pieces for
  the command line and as one marked string for agents
  ([ADR-0102](0102-what-a-guest-made-reaches-agents-marked-bounded-and-apart.md)). `Duration` encodes as Swift's
  `[high, low]` attoseconds, whose low half passes 2^53. Swift lists an enum's cases at run time only when it is
  `CaseIterable`, which an enum with associated values cannot synthesize.

## Decision

Part 1 lands points 1, 2, 6, 8, 9, 11 and 12, the input schemas of point 3, point 5's `JSONCommand` forms, JSON Lines
and license, point 7's failures and nulls, and point 10 without output schemas. Part 2 lands point 4, the output
schemas and declarations of points 3, 5, 7 and 10, and ADR-0120's amendment. Point 13 is RL-04's site work.

1. **What the API is.**
   - The command line: commands, arguments and options with kinds, value sets and defaults, as `cli.json` has them;
     each `--json` output and its alternative; the error object of a failure with `--json`; the exit statuses.
   - MCP: tool names, the profiles that list each, task support, annotations, input schemas, each tool's structured
     content, the `error` object, resource templates with their MIME types, and the JSON of the `info` and `events`
     resources.
   - Failures: the codes and the kinds `failed`, `temporary` and `wrongInput`.
   - Not the API: words for people (help, descriptions, instructions, `osmates://guide`, problems, suggestions, a
     result's text, what a command prints without `--json`, notes on standard error), key order, files in the library
     and in bundles, the XPC protocols between OSMates' processes, the diagnostics archive and the app.
     `recordings show --json` writes ATIF v1.6 with OSMates' part under `extra`; `audit show --json` writes the
     trail's lines.
2. **Its version.** OSMates' version, read as SemVer 2.0.0, which `osmates --version`, `status --json` and MCP's
   `serverInfo.version` carry. Each schema's `$id` and `api.json` carry the major. No output gains an envelope or a
   version.
   - Before 1.0.0 any release may change any part, and nothing keeps an earlier form. The release notes list what
     changed, from the reference's diff and the check's notices.
   - From 1.0.0, a breaking change (point 12) waits for the next major, an addition needs at least a minor release, and
     a patch release changes nothing in the API.
   - Within a major, outputs only grow: they gain optional properties, enum values and cases, and lose nothing. So the
     newest schema of a major validates every output of every release of that major.
   - Consumers read tolerantly: they ignore properties they do not know, read an unknown value or case as unknown, and
     rely on no key order.
   - A removal is marked first, `deprecated: true` in its schema node and a word in its help or description, in a minor
     release, and goes in the next major. The marking is built with the first deprecation.
   - A beta's additions may change before its release; the check measures against stable releases.
3. **Schemas.** JSON Schema 2020-12 with `$schema` written out, one self-contained file a schema whose types are in its
   own `$defs`, so nothing is fetched. `$defs` names are Swift's type names without their module, and not API.
   - `$id` is `https://osmates.com/schemas/<major>/` and then `cli/<command path>.json` (`cli/vm/info.json`),
     `cli/<command path>.<flag>.json` for an alternative (`cli/vm/exec.detach.json`), `cli/error.json`,
     `mcp/tools/<tool>/input.json` and `output.json`, `mcp/error.json`, or `mcp/resources/info.json` and
     `events.json`. The repository holds them at the same paths under `docs/reference/schemas/`. Part 1 writes the
     tools' input schemas.
   - Outputs are open, inputs closed. No schema allows `null`: an output leaves out what is unknown. A JSON Lines
     command's schema describes one line.
   - `date-time` (ISO 8601 in seconds, UTC), `uuid`, `uri`, `ipv4`, `ipv6`; `contentEncoding: base64` for bytes;
     `minimum: 0` for unsigned integers; durations are integer milliseconds. `code` is a string whose known values
     `api.json` lists; `kind` is an enum.
   - `/schemas/<major>/` holds the newest release of that major. An earlier major's folder stays, untouched by the
     script, while that major is served; 0's goes in the 1.0.0 release.
4. **Schemas from the types** (part 2). `OSMatesAPI`, a published-language module over Domain and Application, derives
   a type's schema by decoding it once with a probe decoder, `TypeSchema`. Each `decode` is a required property, each
   `decodeIfPresent` an optional one, a single value its type; placeholder values let the type's `init(from:)` run to
   its end. Scalars, `Date`, `Data`, `URL`, `UUID`, optionals, arrays, sets and dictionaries keyed by `String` or by a
   `CodingKeyRepresentable` type are known before anything decodes. A type met again is a `$ref`.
   - A raw enum is `CaseIterable` and gives its values as `enum`; those under the outputs that are not become so where
     they are declared.
   - An enum with associated values conforms to `EncodedCases` (Domain): a `String` `CaseIterable` list of its case
     names and `encodedCase`, an exhaustive switch, so a new case does not compile until it is listed. The probe
     decodes each listed case, checks that it decoded that case, and writes a `oneOf` of one-key objects.
   - A type with hand-written Codable conforms to `SchemaDescribed` (`OSMatesAPI`) and gives its schema, from the
     registry it is asked in, whose context it reads, and a placeholder value: `HostText` is pieces for the command
     line and one string for agents; a range is its two bounds. A type whose `init(from:)` decodes another from the
     same decoder, as `AuditTrailLine` decodes a record and then its `hash`, needs no description.
   - A dictionary is an object keyed by `String`, `Int` or a `CodingKeyRepresentable` key, the enum of its names when
     the key is `CaseIterable`; any other key encodes as an array of pairs and is refused. `VirtualMachineID` is
     `CodingKeyRepresentable`, so `agents list --json` keys `machineNames` by identifier.
   - `Duration` is refused; outputs hold `Milliseconds` (Domain), an integer count, which part 1 puts in
     `AccessibilityTree.elapsed` and `SoundLatency`, the outputs that held a `Duration`. Part 2 puts it in the
     `elapsed` of `DiskCompaction`, `DiskGrowthResult` and `MachineActivity`, which held seconds as a `Double`.
   - The probe stops, naming the type and the coding path, on anything else: an unkeyed container that is no
     collection, a raw enum without `CaseIterable`, an `init(from:)` that throws on its placeholders, a listed name
     that is no case, a type without a stable name. The reference then fails and says what to do.
   - Only `osmates api-reference` and the tests run it; no command and no server start builds a schema.
5. **The command line's outputs.** `JSONCommand` names each command that takes `--json` and its form, `value` or
   `lines`; part 1 conforms the 34 and `make docs-reference` fails when a command with `--json` does not. Part 2 gives
   it the output: `JSONOutput<Output, Alternative>` holds `--json`, a command with one output uses
   `OutputOptions<Output>`, whose alternative is `Never`, and it prints only the declared types.
   - `vm set --json` always prints the machine's info after the change (part 2). `vm exec --detach --json` prints the
     job, `vm import --check --json` the survey, and `diagnostics --list --json` the rows, as declared alternatives.
     `vm import --preparation-disc` takes no `--json`.
   - `vm events --json` prints JSON Lines, with or without `--follow`. `audit show --json` prints the trail's lines as
     stored, a line that is no record included.
   - `license --json` leaves out a missing license and problem.
6. **The command line's failures.** One renderer, `CommandLineFailure` in `OSMatesClients`, takes every failure path.
   - With `--json`, the last line on standard error is `{"error": {...}}`: `code` when the explanation has one,
     `kind`, `message`, the problem and the suggestion as the text line shows them with the guest's words escaped, and
     `actions`, each with `purpose`, `destructive`, and `command` with its `<placeholders>`, `url`, or neither when the
     purpose says where. Notes for people may come before it. Standard output holds nothing, except the result of a
     check that failed and the lines a JSON Lines command printed before it failed.
   - A usage error ArgumentParser finds before the command runs prints its text and exits 64, with or without
     `--json`; a check that reads only the command line is in the command's `validate()`, so it is one of them. A
     refusal found while the command runs is `wrongInput`, 65. Help (`help`, and `-h`, `--help` or `--help-hidden`
     on any command) and `--version` are ArgumentParser's too: they print on standard output and exit 0, with or
     without `--json`.
   - A problem of a machine request that `osmatesd` finds, in `MachineRequest.problems` with what an IPSW asks, in
     the Windows or macOS locale, the image's URL or an import's source and identity, is `machineRequestRefused`,
     the problem its words: `wrongInput`, 65.
   - A machine that does not exist is `noSuchMachine`; one that is stopped, `machineNotRunning`, with the action to
     start it. An `osmatesd` that cannot be reached is `serviceUnreachable`. A followed job that is cancelled is
     `jobCancelled`: 130 when the command's Control-C cancelled it, 1 otherwise, or 125 from `osmates run`. After
     Control-C the command prints its lines and ends by SIGINT, so a shell script that waits on it stops as well
     (bash(1), Signals); `$?` is 130.
   - A check that failed (`vm resize`, `vm sign-in`, `vm copy`, `vm wait`, `audit verify`, `recordings export`)
     prints its result, then the error object with `--json`, and exits 1.
   - `osmatesd` of another build or copy is `otherBuild`, with the commands that reach the one that runs as actions,
     and the statuses of [ADR-0127](0127-osmates-goes-on-the-path-through-a-link-and-a-homebrew-cask.md): 75 at this
     path, 1 from another copy, 125 from `vm exec` and `osmates run`.
   - `vm exec --json` exits 0 once the program ended and its result is printed; the program's status is in it.
   - `ExitStatus` names every status: 0, 1, 64, 65, 75 and 130 for every command; for `vm exec` and `osmates run`, the
     program's status, 124 when it ran out of time, 128 plus the signal that ended it, 125 for the command's own
     failure; `osmates ssh` exits with ssh's status. Commands declare the statuses they add (`CommandExitStatuses`).
   - exit(3) keeps 8 bits, so a program's status outside 0 to 255, as a Windows program's can be, exits 1, never what
     is left of it; `vm exec --json` gives it whole. The host takes signals 1 to 64 from the agent, Linux's real-time
     ones included, so `signal` is 129 to 192, and a reply with another signal is a protocol violation.
7. **MCP.** Every `isError` result carries `error`; `MCPToolResult.failure` takes an explanation. Bad arguments are
   `wrongInput` without a code, and a machine request's problem is `machineRequestRefused` before the job as in it;
   approvals use `approvalPending`, `approvalRefused` and `approvalExpired`; a cancelled job is `jobCancelled`; a
   failed check keeps its fields and adds `error`; `null` is left out.
   - Each tool's output schema comes from the same types, in `ToolOutputs` (part 2): `vm_info` is `MachineInfo` in the
     agents' form, with the paths of `GuestFields.machineInfo` as `{"guest_data": ...}`, plus `failure`; a job tool is
     an object, `anyOf` its running handle and its result with `job`; `vm_stop`, `screen_capture`, `input_actions` and
     `control_release`, which answer with text or images only, declare none. `anyOf`, because an open handle matches
     every result too. `job_status` is the handle or any kind of job's result, each from its own types: a name two of
     them define apart, as a status in the agents' form after a revert and as `JSONValue(encoding:)` writes it after a
     suspend, is numbered in `$defs`. A deletion's result names its job too.
   - A job's result is built once, by an exhaustive switch over `JobResult.EncodedCase`, for its own tool and for
     `job_status`, so a new kind of job does not compile without its branch. Each branch has a `title`: `running` for
     the handle, the case's name for a result. `vm_import` is the handle, the machine, or with `check` the survey,
     titled `check`.
   - tools/list does not carry `outputSchema`: ADR-0120's budget holds what clients load, and the reference carries
     the output schemas.
   - `mcp/error.json` describes a failed call's structured content: `error`, with `job` and `state` for a job. The
     `info` resource is `MachineInfo` in the agents' form, and `events` an array of events.
   - The MCP tests check every result: part 1 that no structured content holds `null` and that an `isError` result has
     `error` with its message, kind and actions; part 2 a result against its tool's schema, strictly. A result without
     structured content has an image. The harness knows each call's tool; `tasks/result` reads as `job_status`.
8. **Codes.** `code` stays the `ServiceError` case's name, as the audit trail records it. `ServiceError` conforms to
   `EncodedCases`, and its `caseName` reads that list, so the trail, the explanations and `api.json`'s `errorCodes`
   share one list that a new case cannot skip. `ServiceErrorSamples` is keyed by it. An adapter's error that stands for
   a service error says which (`ServiceErrorConvertible`): an XPC session that cannot be made is
   `serviceUnreachable`, as `xpc_session_create_mach_service` fails for a service that is not there. A session that
   fails after it was made may have delivered the request, so it has no code and says to check before asking again.
9. **Lines a guest cannot forge.** Every JSON OSMates writes escapes U+2028 and U+2029, as it escapes C1 and hidden
   characters. The audit trail's records are escaped the same way before they are hashed; earlier lines verify as they
   are.
10. **The reference.** `osmates api-reference`, hidden from help and from `cli.json`, prints the API document without
    reaching `osmatesd`: the major, each command with `--json` and its form, each command's own statuses, every status,
    the codes and the kinds. `scripts/docs-reference.sh` writes from it `docs/reference/api.json`, the index with each
    schema file's path, and `docs/reference/schemas/<major>/`; with part 2 it adds each tool's `outputSchema` to
    `mcp.json`. It fails when a command with `--json` is no `JSONCommand` or the reverse, or names a command
    `cli.json` lacks. `scripts/check-schemas.py`, with Python's `jsonschema` at the versions and digests of
    `scripts/jsonschema-requirements.txt`, checks every file against the 2020-12 meta-schema, its `$id` against its
    path, its `$ref`s, that it allows no `null`, and that every path `api.json` names exists.
11. **The check.** `scripts/api-baseline.sh` takes the highest stable release tag, or before any the highest beta,
    and unpacks its `docs/reference` and `Configs/Shared.xcconfig` into `.build/api-baseline`. CI runs it before the
    unit tests. `APIBaselineTests` compares the committed reference with it, schemas flattened to their paths, and
    prints `::notice title=API::` with the counts and a line per change.
12. **What breaks.**
    - Breaking: a command, option, tool, profile listing, resource template, exit status, code, kind, `--json` or
      alternative removed; a form changed; an input property or argument removed or made required, a new required
      one, an input enum value removed, a bound narrowed; an output property removed or made optional, a new required
      one, an output value or case removed; a type or format changed; task support taken away.
    - Additions: any of those added, an optional input or output property, an enum value or case, a bound widened.
    - Other: a default or an annotation changed. Text is not compared, and neither are `$defs` names.
    - An `anyOf` branch is keyed by its `title`, or by its position when it has none, so a job result added anywhere
      in `job_status` is an addition.
    - From 1.0.0 the check fails a breaking change while the major is the baseline's, an addition in a patch release
      over the baseline, a version below the baseline's, and a positional `_0` key in any schema. Before 1.0.0 it
      fails nothing.
13. **The site.** osmates.com copies `docs/reference/schemas` to `/schemas/` from its pinned commit, serves it as
    `application/schema+json` with `Access-Control-Allow-Origin: *`, shows each command's and tool's output fields,
    and its link check fetches every schema `api.json` names and compares `$id` with the URL. It is RL-04's site
    work; deploying stays the owner's. `docs/guide/api.md` says what is promised, for people.

Not chosen:

- A version of the API apart from OSMates' own: a second number that moves with the first.
- A version field in every output: it wraps the outputs that are arrays and repeats `--version`.
- Schemas written by hand: about 190 types would drift from them.
- A Swift macro or a scanner of Swift source: a swift-syntax dependency, or a second parser of Swift.
- Schemas inferred from sample outputs: a field no sample fills is missing.
- Output schemas in tools/list: past ADR-0120's budget.
- Open output enums (`anyOf` of the known values and any string): the documented values would read as a suggestion,
  and the tests could not catch a value the schema lacks. Outputs grow only within a major instead.
- One schema folder a release on the site: the site publishes one pinned release, and grow-only outputs make the
  newest schema of a major enough.
- `site` as the baseline: it moves on betas and docs fixes, so a beta's addition could not change before its release.
- A shell exit status for `vm exec --json` from the program: a script reading the JSON with `set -e` would stop before
  reading it.
- The comparison in the shipped `osmates`: tests hold it, and no user runs it.

## Consequences

- A change to a printed type, a tool's result, a code or a status shows in the reference's diff and in the pull
  request's API notices. From 1.0.0 a break fails CI unless the version takes a new major.
- A new `--json` command conforms to `JSONCommand`; a new case of `ServiceError` is listed in its `EncodedCase` and
  `ServiceErrorSamples`; with part 2, a new tool gets a `ToolOutputs` case, a new case of a listed enum is listed and a
  new hand-written Codable type is described. Each is a compile error or a reference failure that names it. Within a
  major, a new output property is optional.
- Swift's encodings become the published shapes: positional `_0` keys, `{}` for a case without values, `HostText` as
  pieces, the raw `Explanation` in a job's failure, `MachineConfiguration` as stored. DV-13 reviews them before 1.0, and
  1.0.0 cannot ship with `_0` keys.
- Scripts that read `vm events --json` read lines now, `license --json` prints no `null`, a refusal found while a
  command runs exits 65 instead of 64 (a check of the command line alone stays 64), a cancelled job exits 1 or 130
  (125 from `osmates run`) instead of 0, `diagnostics` cancelled exits 130, a Windows program's status outside 0 to 255 exits 1 instead of its
  low 8 bits, and with `--json` every failure ends standard error with the error object.
- With part 2, `vm set --json` prints the machine's info whatever it changed, where `--disk` alone printed the growth
  and forwards alone the forwards; `agents list --json` keys `machineNames` by identifier instead of an array of
  pairs; MCP's `vm_delete` result names its `job`, and `vm_import`'s check has structured content; `vm compact --json`,
  a disk growth's result and `vm info`'s activity give `elapsed` in milliseconds instead of `seconds`.
- An accessibility tree in a recording made before this change no longer decodes, since its `elapsed` was a `Duration`;
  the recording shows it as unavailable.
- The repository holds the generated schema files, 118 with part 2 (1.3 MB); a change to a shared type rewrites each
  file that embeds it.
- MCP clients see no change in tools/list.
- `osmates --help`, `help` and every command's `--help` exit 0, where part 1 printed ArgumentParser's internal
  error and exited 1. A machine request's problem found while `vm create` runs exits 65 with
  `machineRequestRefused`, where it exited 1 with `invalidSpecification`, and MCP's refusals of a request gain
  that code.
