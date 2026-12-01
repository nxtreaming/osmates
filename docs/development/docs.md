# Write and update docs

Update the user guide, generated reference and architecture decisions alongside behavior changes.

`docs/guide` is the user documentation: one Markdown file per page, which osmates.com publishes at
`https://osmates.com/docs/<page>` from the branch `site` at each release
([ADR-0092](../adr/0092-publishing-docs-with-each-release.md)).

- A change in behavior updates its guide in the same pull request. The guides describe `main`, the next release.
- A page starts with its `#` title and a paragraph that says what it covers, and `docs/guide/navigation.json` lists
  it once. It has no front matter and no raw HTML: a placeholder such as `<machine>` goes in code.
- Link another page by its file, such as `known-issues.md#...`, the rest of the repository by a relative path, and the
  site's own pages, such as the reference, absolutely: `https://osmates.com/docs/cli/vm/create`,
  `https://osmates.com/docs/mcp/vm_exec`.
- The guides are public copy: short sentences, the reader as "you", contractions, no em dash, and no competing
  product named.
- Write for the task the reader came with: one page per task group, headings that name what you do or the symptom,
  the common path first and the rest in the generated reference.
- Lead with the action, in the order the steps happen. Say each fact once, on the page that owns the topic, and link
  to it elsewhere. Keep a page to what a reader can act on, not how the app works inside.
- Name a menu item, button or option exactly as it appears. Skip hedges ("may", "usually") unless the behavior
  really varies, and then say when.
- Keep a page's file name and the headings other pages link to. Check `x.md#anchor` links when you rename a heading.
- A known issue with an effect users see has a section in `docs/guide/known-issues.md`, which ends with
  "Workaround: ..." or "No workaround yet.". The pull request that finds it adds the section, and the one that fixes
  it removes the section.
- A docs fix for the published release merges into `main` first, and is then cherry-picked onto `site`; osmates.com's
  pin moves to it at its next deploy.

## Architecture decisions

A change to the process model, module boundaries, platform requirements or project conventions needs an ADR.
Use [the ADR index](../adr/README.md) and [template](../adr/template.md), choose the next number and explain the
context, decision and consequences. Keep the number in the filename and link the new record from the index.
Do not rewrite an accepted decision. Supersede it with a new ADR.
See [ADR-0001](../adr/0001-record-architecture-decisions.md).

## Generated reference

Run `make docs-reference` after a command, option or MCP tool changes, and commit its output in `docs/reference`.
This includes `api.json` and `schemas/`. `GuideTests` checks the guide's `osmates` commands, options, values,
tool names and `https://osmates.com` links against that reference.
For compatibility checks and schema conventions, see [API changes](conventions.md#api-changes).
`managed-preferences.json` and `managed-preferences.mobileconfig` are written by hand: update both when a `ManagedKey`
changes, and `ManagedProfileTests` checks them against it.

See also: [Development docs](index.md), [Code conventions](conventions.md), [Releasing](releasing.md).
