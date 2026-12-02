---
status: accepted
date: 2026-12-02
---

# ADR-0214: The user guide lives in osmates/docs, which checks it against the reference this repository generates

## Context

- [ADR-0092](0092-publishing-docs-with-each-release.md) points 1 to 4 keep the guide in `docs/guide`, ordered by
  `docs/guide/navigation.json`, with its screenshots in `docs/images`. `GuideTests` and `RequirementsDocumentTests`
  check it against `docs/reference` and `MachineTemplate.catalog()`, and `make lint` runs
  `scripts/check/docs-style.sh` on it. Point 5's notes take the sections of `docs/guide/known-issues.md`.
- Those tests are Swift unit tests: a change to one page waits for the package's build and CI's macOS runner, and for a
  review in the app's repository.
- osmates/docs is a public repository under CC BY 4.0 with `guide/`, `images/`, `STYLE.md` and a copy of
  `docs/reference` at the commit `reference/reference.lock.json` names. Its `scripts/check-guide.ts` runs on Node with
  no build and has the rules of `GuideTests` and `RequirementsDocumentTests`; `scripts/check-style.sh` has those of
  `docs-style.sh`, and lychee checks its relative links offline. A nightly job copies the reference from this
  repository's `main`, runs the check and keeps an issue open while it fails.
- check-guide.ts's requirements rules wait for `reference/requirements.json`, which nothing wrote: only
  `RequirementsDocumentTests` read the catalog, in Swift.
- The README's icon and screenshots are in `docs/images` with the guide's. GitHub shows a README's images from its own
  repository.

## Decision

1. **The guide's repository.** The guide is osmates/docs': `guide/<page>.md`, `guide/navigation.json`, `images/` and
   the writing rules in `STYLE.md`. osmates.com still serves a page at `https://osmates.com/docs/<page>`. This
   repository has no `docs/guide` or `docs/images`; the README's icon and screenshots are in `.github/images`. A link
   from this repository to a guide page is that URL.
2. **Changes.** A pull request here that changes behavior has a draft pull request in osmates/docs that names it, such
   as `osmates/osmates#123`, with `reference/` pinned at its head commit. Once it merges, the docs pull request pins
   the merge commit and is marked ready. `CONTRIBUTING.md` and `docs/development/docs.md` say so.
3. **Checks.** osmates/docs runs ADR-0092's guide checks against its copy of the reference. `scripts/check/docs-style.sh`
   and its call in `make lint` are removed. `GuideTests` becomes `ReferenceTests`, which checks the `osmates`
   commands, tool names, `https://osmates.com` links and raw HTML of `docs/releases`, and `osmates vm create`'s help.
   It takes a link to `https://osmates.com/docs/<page>` for any one page name, as this repository doesn't list them.
   `SkillTests` checks the plugin's skill alone. `RequirementsDocumentTests` is removed.
4. **Requirements.** `osmates api-reference` carries each template of `MachineTemplate.catalog()`, in its order: the
   id, title, defaults and minimums, in CPUs and bytes as `osmates vm images --json` prints them.
   `scripts/check/docs-reference.sh` writes them with `MACOSX_DEPLOYMENT_TARGET` of `Configs/Shared.xcconfig` to
   `docs/reference/requirements.json`, as `{deploymentTarget, templates}`, and leaves them out of `api.json` as it does
   the edition features. `RequirementsReferenceTests` fails when the file differs from the catalog or the setting.
5. **Known issues in the notes.** `release.sh`'s preflight reads `guide/known-issues.md` of osmates/docs at one commit:
   with `git show` from the checkout `OSMATES_DOCS` names, at `OSMATES_DOCS_COMMIT` or its `HEAD`, so a change not
   committed stays out; without it, through `gh api` at `OSMATES_DOCS_COMMIT` or the commit of `main`. It stops when it
   can't read the file. It writes `{repository, commit}` to `docs.json` in the release's folder and prints the commit,
   which the tag's message names. The notes carry the sections as ADR-0092 point 5 says. `test-release.sh` checks both
   ways, with a scratch checkout and `scripts/test/fakes/gh`.
6. **The site.** osmates.com takes the guide and its images from osmates/docs, pinned as the site repository decides.
   It still reads `docs/reference`, `docs/releases` and `docs/legal` from this repository's `site` branch.

## Consequences

- A guide change is checked in seconds on Node, without the app's build or its CI.
- The guide can trail the app between an app merge and its docs pull request's. An app change that no one documents
  shows only when it breaks a check, in the nightly issue. A fact that's wrong but well formed goes unchecked, as
  before.
- This repository's CI no longer fails on a guide page, and can't tell a link to a guide page that doesn't exist.
- check-guide.ts doesn't check that the AGENTS.md snippet in `agent-cli.md` names only `osmates agent` commands and
  existing tools. `SkillTests` checked it while it was in `agents.md`.
- A release needs `gh` signed in, or a checkout of osmates/docs. Its known issues are those of the docs commit it
  read, which can be newer or older than the build; `docs.json` and the tag say which.
- `make docs-reference` changes `requirements.json` when a template's defaults or minimums or the deployment target
  change. osmates/docs takes it with `npm run update-reference`.

## Alternatives

- The guide here: a page's fix waits for the macOS CI and the app's review.
- osmates/docs as a submodule: every docs change needs a pointer moved here, and the pointer is the commit record
  `docs.json` already keeps.
- The guide in the osmates.com repository: ADR-0092's reason stands, and the site's code and the text would share
  reviews.
- `requirements.json` from a unit test that writes it: tests don't write the repository, and the rest of
  `docs/reference` comes from the built `osmates`.
- The deployment target from the binary's `LC_BUILD_VERSION`: the same value, through `vtool`, which the setting
  doesn't need.
- A copy of `known-issues.md` committed here for each release: two copies drift, and a release gains a step.
- Checking guide links here against osmates/docs' navigation: a second pin to keep in step for one check.
