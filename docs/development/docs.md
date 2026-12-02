# Write and update docs

Update the generated reference and architecture decisions alongside behavior changes.

## User guide

The user guide is in [osmates/docs](https://github.com/osmates/docs), which osmates.com publishes at
`https://osmates.com/docs/<page>` ([ADR-0214](../adr/0214-user-guide-in-its-own-repository.md)). Its
[STYLE.md](https://github.com/osmates/docs/blob/main/STYLE.md) has the writing rules, and its checks run there.

- A change in behavior opens a draft pull request in osmates/docs that names this repository's pull request, such as
  `osmates/osmates#123`. Once that merges, the docs pull request pins the merged commit's reference and is marked
  ready.
- Link a guide page from this repository by its URL, such as `https://osmates.com/docs/known-issues`.
- A known issue with an effect users see has a section in `guide/known-issues.md` of osmates/docs. Each release's notes
  carry those sections at the commit [`release.sh` reads](releasing.md#version-and-notes).

## Architecture decisions

A change to the process model, module boundaries, platform requirements or project conventions needs an ADR.
Use [the ADR index](../adr/README.md) and [template](../adr/template.md), choose the next number and explain the
context, decision and consequences. Keep the number in the filename and link the new record from the index.
Do not rewrite an accepted decision. Supersede it with a new ADR.
See [ADR-0001](../adr/0001-record-architecture-decisions.md).

## Generated reference

Run `make docs-reference` after a command, option, MCP tool or template's defaults change, and commit its output in
`docs/reference`.
This includes `api.json`, `schemas/` and `requirements.json`, the deployment target and each template's defaults
and minimums. `ReferenceTests` checks the release notes' `osmates` commands, options, values, tool names and
`https://osmates.com` links against that reference, and `RequirementsReferenceTests` checks `requirements.json` against
`MachineTemplate.catalog()`. osmates/docs copies the reference and checks the guide against it.
For compatibility checks and schema conventions, see [API changes](conventions.md#api-changes).
`managed-preferences.json` and `managed-preferences.mobileconfig` are written by hand: update both when a `ManagedKey`
changes, and `ManagedProfileTests` checks them against it.

See also: [Development docs](index.md), [Code conventions](conventions.md), [Releasing](releasing.md).
