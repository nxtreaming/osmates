---
status: accepted
date: 2026-12-05
---

# ADR-0229: The repository is public with its history, under the MIT License, with DCO sign-off and a trademark policy

## Context

- osmates/osmates was private from its first commit. [ADR-0087](0087-open-source-notices-and-sbom.md) left its
  publication to an ADR of its own.
- The code has been under the MIT License from the first commit. What only the official app has is a private package,
  `Packages/OSMatesEdition/Pro`, a submodule of osmates/pro with `update = none`
  ([ADR-0164](0164-free-pro-and-team-editions.md)). A clone without it builds, and runs without an account.
- An audit of the tree, every commit GitHub serves, the pull requests and the repository's settings on 2026-12-05
  found no credential, private key or personal data beyond the author's name and address in commit metadata. Every
  token-shaped string is a published test vector, a published Windows setup key or a fake.
- Releases are built on a Mac since 2026-12-01 ([ADR-0083](0083-notarized-releases-and-sparkle-updates.md) point 8,
  amended). No job on GitHub Actions needs a credential.
- GitHub-hosted runners cost nothing for a public repository. The private repository's runs stopped on billing, and CI
  last passed on 2026-10-11.

## Decision

1. **Visibility.** The repository is public as it is: its history, its tags, the branches `main`, `site` and
   `screenshots`, and its pull requests. Nothing is rewritten, so the signed tags, the site's pin
   ([ADR-0092](0092-publishing-docs-with-each-release.md)) and the soak records keep their commits.
2. **License.** The code stays under the MIT License in `LICENSE`, copyright TablePro. `Packages/OSMatesEdition/Pro`
   stays private, and only official builds carry it, under the OSMates License Agreement (`docs/legal/eula.md`): the
   release job builds them from a tag with a read-only key to osmates/pro and publishes them on GitHub, and osmates.com
   links them ([ADR-0230](0230-releases-built-and-hosted-on-github.md)). `sdk/python`, `sdk/typescript`,
   `integrations/hermes` and `integrations/vagrant` each carry a copy of `LICENSE`, since each is published as a
   package of its own.
3. **Contributions.** Every commit of a pull request carries a Developer Certificate of Origin 1.1 sign-off,
   `Signed-off-by:` with its author's name and address, which `git commit -s` adds. There is no contributor license
   agreement. CI's Sign-off job fails a pull request with a commit whose sign-off doesn't match its author, and skips
   GitHub's bot accounts, which sign off with another address. Sign-off starts with the public repository; earlier
   commits stay as they are.
4. **Trademarks.** `TRADEMARKS.md` at the root, which was `docs/legal/trademarks.md`, keeps the OSMates name and icon
   for official builds. The MIT License covers the code, not the marks, and a build someone shares gets a name and icon
   of its own.
5. **CI.** CI runs on GitHub-hosted runners for pull requests and pushes to `main`, and by hand. Its
   jobs read the repository's contents and nothing else, keep no token in the checkout and use no secret. Every action
   is pinned to a commit with its version beside it, and `.github/dependabot.yml` proposes new versions weekly. The
   caches of libtpms and the GPU renderer are saved as soon as each is built, so a run that fails later still keeps
   them. CI on a pull request from outside the team runs only after a maintainer approves each run. A pull request
   whose files are all in `sdk/` and `integrations/` skips the jobs that build or test the app, and its SDK suites,
   schemas, links and sign-off are checked on Ubuntu, so such a change needs no Mac from its author or from CI.
6. **Secrets.** The repository holds no secret. The release's credentials are secrets of the environment `release`,
   which only a job on a `v*` tag reaches, with no reviewer: the tag ruleset "release tags" lets only the repository's
   admins create, move or delete such a tag ([ADR-0230](0230-releases-built-and-hosted-on-github.md)).
7. **Reports and questions.** Bugs and requests go to GitHub's issues through the forms in `.github/ISSUE_TEMPLATE`.
   Questions go to the repository's Discussions, whose one category is Q&A, where an answer can be marked and found
   again. The issue chooser, the README and Help > Ask a Question… link it (`HelpLinks.questions`). The guide's Why
   OSMates page answers how OSMates differs with facts a reader can check, and names no other product; the README and
   Help > Why OSMates link it (`HelpLinks.whyOSMates`). A vulnerability goes to security@osmates.com or to GitHub's
   private vulnerability reporting, as `SECURITY.md` says, never to an issue or a discussion.

## Consequences

- Anyone can read, build and change the code. A build from source runs everything before 1.0.0, and Free from 1.0.0.
- The pull requests and commit messages of the private period are public as they were written.
- Outside the development team in `Configs/Shared.xcconfig`, `make check` and an unsigned build work, but a build that
  runs machines needs its own bundle identifiers and signing, which `docs/development/setup.md` describes.
- A maintainer's commits need `git commit -s` too, or the Sign-off job fails their pull request.
- The first CI runs build libtpms and the GPU renderer without a cache.
- osmates.com renders `/trademarks` from `docs/legal/trademarks.md` at its pinned commit of `site`. Before `site` moves
  past this change, the site reads `TRADEMARKS.md` instead.
- GitHub attests each release, built from its tag on GitHub Actions and published immutable
  ([ADR-0087](0087-open-source-notices-and-sbom.md) point 10).

## Alternatives

- A new repository from today's tree: it would drop the pull requests and their discussion, and the tags, the site's
  pin and the soak records would name commits it doesn't have.
- Rewriting the history to change commit messages: GitHub keeps every pull request's head, which nobody but GitHub can
  change, so the old commits stay reachable. It would also drop every commit's signature and the signed tags.
- A contributor license agreement: more for a contributor to sign than the MIT License needs. The DCO keeps the same
  terms in and out.
- The DCO app from GitHub's marketplace: a third party that writes checks, for what a short job in CI does.
- Discussions with GitHub's other default categories: General, Ideas, Polls and Show and tell overlap the issue forms
  and Discord, and Announcements the release notes.

## Amendments

- Points 2 and 6 and the consequence on attestation are rewritten in place by
  [ADR-0230](0230-releases-built-and-hosted-on-github.md) on 2026-12-05: releases are built on GitHub Actions from a
  tag only the repository's admins may push, with the environment `release`'s secrets and no reviewer, published on
  GitHub and attested there.
- Point 5 is rewritten in place on 2026-12-08: a pull request from outside the team runs once a maintainer approves
  each run, and one that changes only `sdk/` and `integrations/` skips the jobs that build or test the rest.
- Point 7 is rewritten in place on 2026-12-08: questions go to Discussions, which has the one category Q&A, and the
  README and Help link it and the guide's Why OSMates page.
