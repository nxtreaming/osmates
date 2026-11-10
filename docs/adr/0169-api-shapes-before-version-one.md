---
status: proposed
date: 2026-11-10
---

# ADR-0169: Before 1.0 the API labels every value, names a case without values and writes one shape on both surfaces

## Context

- [ADR-0130](0130-api-versioning-and-published-json-schemas.md) made Swift's encodings the published shapes and left
  them to a review before 1.0: positional `_0` keys, `{}` for a case without values, `HostText` as pieces, the raw
  `Explanation` in a job's failure and in `lastFailure`, `MachineConfiguration` as stored. 1.0.0 cannot ship with a
  `_0` key.
- The reference before this decision: 43 schema files held positional keys, from 17 enums. 20 enums mixed cases with
  and without values; 68 cases were `{}`.
- `HostText` was pieces in `--json` and in MCP results built with `JSONValue(encoding:)`, and one marked string in
  `vm_info`, the resources and the agents' form of other results.
- The raw `Explanation`, with Swift's `RecoveryAction` cases and `HostText` pieces, sat in a machine's
  `status.failure`, a creation's `failure`, a job's `failure.explanation`, an interrupted creation and three event
  kinds. `vm_info` also gave the failure as MCP's error object under a `failure` of its own.
- `MachineConfiguration`, the type of `config.json`, was the machine in `vm info`, `vm list`, `vm set`, `vm create`,
  `vm clone`, `vm import`, `template make` and `template remove`, a job's result, `vm_info`, `vm_create`, `vm_clone`,
  `vm_import` and the info resource, with what only osmatesd uses: the file's `version`, the VM Generation ID, whether
  the agent answered in the last run, a notice the agent has yet to hear and a host name the guest has yet to take.
- Of the 10 millisecond fields in outputs, 7 carried no unit and the type `Milliseconds`: `elapsed` in five types and
  `device` and `osmates` in `SoundLatency`. `elapsed_ms` in `screen_elements`, `duration_ms` in the egress log and
  `offsetMilliseconds` of a guest's clock named it.
- Output keys: 875 distinct names were camelCase or one word, Swift's property names. 24 were snake_case: MCP results
  built by hand (`frame_id`, `exit_code`, `timed_out`, `next_offset`, `read_id`, `guest_data`) and the egress log.
  MCP's own result fields are camelCase (`structuredContent`, `isError`). Tool arguments are snake_case, as the
  computer-use vocabularies of Anthropic, OpenAI and Gemini that `input_actions` takes. ATIF v1.6 names its own
  fields.
- Swift's synthesized Codable writes a case without values as `{"name": {}}`, and SE-0295 lets a case's own
  `CodingKeys` name its values. Nothing is released.

## Decision

1. **Labels.** Every value of an enum's case sits under a label. A case without Swift labels names its values in its
   `CodingKeys` (SE-0295) or in its hand-written coding: a creation's `{"interrupted": {"interruption": ...}}`, a job's
   result under `configuration`, `status`, `record`, `result`, `state` or `copy`, an explanation under `error`.
   `GuestFields` names the labels, as `kind.clockChanged.clock.drifted.setError`.
2. **A case without values is its name.** An enum that mixes cases with and without values writes a case without
   values as its name, a string, as a raw enum's case is. A case with values stays an object whose one key names it.
   - `CaseDecoder` and `CaseEncoder` (Domain) code the 19 such enums under the outputs. A string that names a case with
     values does not decode.
   - `TypeSchema` writes the name as an `enum` branch of the `oneOf`, and `APIReference` keys it `<name>` as before.
   - Enums outside the outputs keep Swift's synthesized form.
3. **Text is one string.** `HostText` in the API is one string: the guest's words escaped, as the text line shows them,
   on the command line, and marked inline with `<guest-data>` on MCP. MCP results built with `JSONValue(encoding:)`
   take MCP's form. An encoder chooses through `HostText.formKey`; XPC and the stores keep the pieces.
4. **A failure is the error object.** Wherever an output holds an `Explanation`, the command line writes its error
   object (`code`, `kind`, `message`, `actions` with `command` or `url`), and MCP its own (`actions` with `calls` and
   `needs`).
   - The places: a machine's `status.failure`, a creation's `failure`, an interrupted creation's `failed`, a job's
     `failure`, and the events `notStartedAtLogin`, `watchdogRefused` and `watchdogLeftStopped`.
   - A job's `failure` is the object itself, without `explanation`.
   - `vm_info` drops its own `failure`: `status.failure` holds the same object.
   - An encoder chooses through `Explanation.formKey`. `SchemaContext` names each surface's error object, so its
     schemas say the same.
   - `PublishedJSON.decoder()` (Domain) reads the API's JSON back into these types, as the integration and UI tests
     do: `HostText` from its string, an explanation from the code, kind and message both error objects hold.
5. **A machine as clients see it.** `MachineDetails` (Domain) is a library machine as osmatesd reports it: its settings
   and what describes it, the build that last ran it and its agent's first answer included, without `config.json`'s
   `version`, `generation`, `agentAnsweredInLastRun`, `guestNotice` and `guestHostName`.
   - `MachineInfo`, `ListedMachine`, a job's `machine` result, `cloneMachine`, `makeTemplate` and `removeTemplate`
     carry it, so every output in the context above prints it, under the same key.
   - The app reads it too. What both types answer is `ConfiguredMachine`, and a setting change applies to either
     (`ConfigurableMachine`).
6. **Milliseconds.** An output's duration is `Milliseconds`, an integer named for what it measures, without a unit, as
   7 of the 10 millisecond fields were: `elapsed` in `screen_elements`, `duration` in the egress log's `end` lines,
   `offset` of a guest's clock. A tool's argument keeps its unit in its name (`wait_seconds`, `quiet_ms`), as every
   duration argument does.
7. **camelCase keys.** Every key OSMates writes in an output is camelCase, as 875 of 899 were and MCP's own fields are:
   the command line's `--json`, MCP's structured content and resources, and the egress log.
   - MCP results: `frameId`, `exitCode`, `timedOut`, `nextOffset`, `readId`, `guestData`, `coordinateSpace`.
   - The egress log: `queryType`, `nameSource`, `bytesOut`, `bytesIn`.
   - Tool arguments keep their snake_case names, which the vocabularies give: `input_actions` takes `frame_id`, a
     screenshot's `frameId`. Values are not keys.
   - `recordings show --json` keeps ATIF v1.6's names; OSMates' part under `extra` is camelCase.
8. **Checks.** `PublishedShapesTests` reads every file under `docs/reference/schemas`: no positional key, no case that
   holds an empty object, no unit in an output's name, and camelCase output keys outside ATIF.
   `APIBaselineTests.theReferenceShipsAsOnePointZero` reads the committed reference as 1.0.0's.

## Consequences

- A script or an agent reads one shape for a failure, a machine and a piece of text, whichever command or tool gave
  it. A case reads as a string or as an object whose key names it; no value is positional.
- 1.0.0 can ship: the reference has no `_0` key.
- The formats change for every reader, as nothing is released. Files written before this change that hold a changed
  enum no longer decode, such as a snapshot's `manifest.json` (`origin`), `config.json` (`imported`, a credential's
  `expires`), `Permissions.json` (a grant's `target`) and the audit trail's event records. On a Mac that ran an earlier
  build, every agent session fails with `storageFailed` until the person moves or deletes
  `~/Library/Application Support/OSMates/Permissions.json`; then its agents ask for their grants again.
- `HostText` is no longer pieces in any output, so a script cannot tell the guest's words from OSMates' in `--json`
  except by the escapes. MCP keeps the marks.
- Nineteen enums carry hand-written Codable, and a new case of one is a compile error until it is coded.
- `MachineDetails` copies the configuration's fields by hand. `MachineDetailsTests` fails when a field of
  `config.json` other than the five osmatesd keeps is not in it.
- Tool descriptions, the instructions and `osmates://guide` name `frameId`, `readId`, `nextOffset` and `guestData`,
  so the `tools/list` sizes and digests change: full's takes 61,909 of 64,000 bytes, operator's 47,681 and
  read-only's 15,758, the largest tool `input_actions` 5,692 of 8,000 (`MCPStaticSurfaceTests`, 2026-11-10).

## Alternatives

- `{"name": {}}` for a case without values, as Swift and protobuf's JSON write it: one shape for every case, but a
  case without values reads unlike the same choice in a raw enum.
- `{"name": true}`: no gain over `{}`.
- A discriminator key in every case (`{"type": "manual"}`): one shape for all, but every enum with values would take
  hand-written Codable, 36 instead of 19.
- A JSON transform at the surfaces, or a custom `Encoder`, that rewrites `{}`: the schemas would describe what the
  types do not decode.
- Pieces for `HostText` on both surfaces: MCP's marks are ADR-0102's form for agents.
- An error object of its own for failures inside results: a third shape beside the two a failed call gives.
- `MachineConfiguration` with its internal fields left out at encoding time: a hand-written encoder for 50 fields that
  a new field could skip, or a key that changes what `config.json` holds.
- snake_case keys everywhere, through `convertToSnakeCase`: it renames dictionary keys too, such as a machine's name,
  and leaves case names that are values in camelCase.
- camelCase tool arguments: the computer-use vocabularies name them in snake_case.

Tests: `PublishedShapesTests`, `APIBaselineTests.theReferenceShipsAsOnePointZero`, `TypeSchemaTests`,
`DomainSchemasTests`, `HostTextTests`, `MachineDetailsTests`, `CommandLineJSONShapesTests`,
`DisplayTests.resultsEncodeTheirReasonsByName`, `MachineInfoRecoveryTests`, `ToolResultCheckTests`,
`MCPStaticSurfaceTests.toolsListFitsItsBudget`, `IntegrationTests.APIOutputs`, `IntegrationTests.APIErrors`.
