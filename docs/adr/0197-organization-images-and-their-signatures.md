---
status: proposed
date: 2026-11-13
---

# ADR-0197: An organization's templates come from repositories it names, and a pull checks their cosign signatures against its keys

- Builds on [ADR-0186](0186-templates-through-oci-registries.md) for pushes and pulls,
  [ADR-0195](0195-organization-policy-through-managed-preferences.md) for managed keys and
  [ADR-0164](0164-free-pro-and-team-editions.md) for the edition.

## Context

- A team keeps golden templates in its own OCI repositories and wants its people's new machines to start from them:
  a chosen push, checked, not whatever a tag points to today, and not a machine made some other way.
- ADR-0186's pull checks the manifest against a pinned digest and every chunk against its own, so a digest names one
  push exactly. Nothing says who made that push, or that the organization approved it.
- The OCI Distribution Spec 1.1 lists a repository's tags (end-8a and end-8b, `?n=` and `last=` with a `Link` to the
  next page) and the manifests that name another as their `subject` (end-12a, "Listing Referrers"). A registry without
  the referrers API answers `404`, and a client keeps an image index under the tag `sha256-<hex>` instead (the
  referrers tag schema). A registry lists no repositories in the spec: `_catalog` is an extension many registries
  don't serve.
- Sigstore's cosign is the signing tool most registries and CI systems already know. From cosign 3, `cosign sign` writes
  by default a Sigstore bundle v0.3 (`application/vnd.dev.sigstore.bundle.v0.3+json`, sigstore/protobuf-specs
  `sigstore_bundle.proto`) whose DSSE envelope (secure-systems-lab/dsse, `protocol.md`) holds an in-toto Statement v1
  (in-toto/attestation, `spec/v1/statement.md`) with the predicate type `https://sigstore.dev/cosign/sign/v1`, an empty
  predicate and the image manifest's digest as its subject. It pushes the bundle as an OCI 1.1 referrer: an image
  manifest with that `artifactType`, the empty config and one layer, the bundle, and the image as `subject`
  (cosign `specs/BUNDLE_SPEC.md`), through the referrers tag schema where the registry has no API.
- `cosign generate-key-pair` makes an ECDSA P-256 key; `cosign.pub` is its SubjectPublicKeyInfo in PEM. With `--key`
  and `--tlog-upload=false` nothing goes to a public transparency log.
- No official Sigstore library exists for Swift. CryptoKit verifies P-256 ECDSA signatures and reads PEM keys.
- An organization's profile already reaches every Mac through ADR-0195's domain, which osmatesd reads at each check.

## Decision

1. **Repositories.** ADR-0195's domain gains `ImageRepositories`, an array of `registry/repository` names without a tag
   or a digest. Without the key, the person names their own with `osmates template repositories <repository>...`
   (`--clear` removes them), kept in osmatesd's defaults; a managed list wins and the person's can't be set then. At
   most 32. `ImageRepository` parses a name with ADR-0186's grammar and refuses a tag or a digest.
2. **The listing.** `osmates template list --remote [--json]`, and the creator's Organization Images section, ask
   osmatesd's `organizationImages`, with the person's Docker logins for each registry read where the client runs
   (ADR-0186 point 6). For each repository, osmatesd reads up to 1,000 tags, leaves out the referrers tag schema's and
   cosign's older `.sig` and `.att` tags, and takes the last 30 in lexical order. For each, it reads the manifest and
   the config and keeps it only when `MachineImageLayout` takes it, as a pull would. `OrganizationImage` gives the
   repository, the tag, the manifest's digest and `repository@digest`, the system, the bytes a pull downloads,
   `org.opencontainers.image.created`, the publisher, the signature's state when the organization names keys, and the
   library's template already pulled from that digest. Newest first by `created`, then by tag. A repository that can't
   be listed is a problem of its own beside the others' images. `OrganizationImageListing` is the `--json` output.
3. **The publisher.** `template push --publisher <name>` writes the Image Spec's `org.opencontainers.image.authors`
   annotation: one line of at most 256 characters without control characters. Without it the manifest has none, as
   before. A pull records it in `pulledFrom.publisher`, kept to the same line.
4. **Signatures.** ADR-0195's domain gains `ImageSigningKeys`, an array of PEM public keys, each ECDSA P-256. A key's
   ID is the hex SHA-256 of its SubjectPublicKeyInfo. Set, even empty, every pull needs a signature by one of them, in
   every edition and from every registry. `CosignSignature` in Domain verifies only cosign's default form:
   - the referrers of the manifest's digest with the bundle's `artifactType`, through end-12a or the referrers tag
     schema's index on a `404` or `405`, at most 16;
   - each referrer's manifest, at most 64 KiB, checked against its digest, with the image as its `subject` and a bundle
     layer of at most 256 KiB, checked against its digest;
   - the bundle's `mediaType` v0.3 (or v0.2's and v0.3's older `+json;version=` form), its DSSE envelope with payload
     type `application/vnd.in-toto+json`, and a signature, DER or raw, over DSSE's pre-authentication encoding by a
     named key;
   - then the statement: `_type` `https://in-toto.io/Statement/v1`, the cosign predicate type, and a subject whose
     `sha256` is the manifest's digest.

   The transparency log's entry, a certificate and the bundle's own key hint are not read: the organization's keys
   are the trust, as `cosign verify --key --insecure-ignore-tlog` checks. Each failure names what was wrong in OSMates'
   words, never the registry's.
5. **A pull checks first.** The managed keys are read before the registry is asked anything. The signature is checked
   after the manifest's digest and before the config, the name or any chunk: the signature names the manifest, which
   names the config and every chunk, so nothing is written for an image that is refused. An image without a bundle is
   `ImageTransferProblem.unsigned`, one whose bundles don't hold is `badSignature` with the first failure; both name
   `ImageSigningKeys`. The template records the verifying key's ID in `pulledFrom.signedBy`.
6. **New machines only from the organization's images.** `AllowOtherMachineSources`, an Allow key of ADR-0195's
   domain: `false` refuses, with `managedByOrganization` naming it, every creation, resumed creation and import, a
   pull of an image outside `ImageRepositories`, and a clone, a run's included, of anything but a template whose
   `pulledFrom` is in those repositories and, with `ImageSigningKeys`, whose `signedBy` is a key the organization still
   names. The person's repositories never count for it.
7. **The creator.** The first step lists the organization's images after the library's templates: the repository's
   last part and tag, the system, the publisher, the digest's first 12 hex digits and, with keys, Signed, Not signed or
   Signature not valid. An image that would be refused can't be chosen. Create clones the library's template already
   pulled from that digest at once; otherwise it pulls `repository@digest` as a job, shows its progress, and clones the
   machine once the pull's checks passed. Cancel stops the pull, which keeps what it received. The app finds Docker's
   credential helpers on its own PATH and in `/opt/homebrew/bin` and `/usr/local/bin`.
8. **The edition.** `EditionFeature.sharedImages`, "Organization images", is Team's: listing them and setting the
   person's repositories are `add`, clearing them needs none. The signing keys and `AllowOtherMachineSources` never
   read the edition, as ADR-0195 point 7 says of every managed key, and pulling stays in every edition.
9. **Who reaches it.** `imageRepositories`, `setImageRepositories` and `organizationImages` are the app's and the
   person's requests. The trail records a change of the person's repositories by name; a listing, which carries the
   person's logins, is not recorded. No MCP tool, resource or agent's session reaches them, and tools/list doesn't
   change; MCP's instructions name the two image keys with the others.

## Consequences

- An organization publishes golden templates with `template push` and `cosign sign --key`, and its people's Macs list
  them, pull them by digest and refuse any other, with no service of OSMates' between them.
- A pull of a signed image costs a few more requests. A listing costs about three requests a tag, more with keys.
- A registry that serves neither the referrers API nor the tag schema's index has no signatures OSMates can read.
- cosign 2's default, a simple-signing layer under the `sha256-<hex>.sig` tag, isn't read: such an image is unsigned.
- A key can't be revoked by the transparency log: the organization removes it from `ImageSigningKeys`, and templates it
  verified stop counting as the organization's images for `AllowOtherMachineSources`.
- The publisher is what the pusher wrote. With keys, the signature covers it, as it covers the whole manifest.
- `pulledFrom` is in the template's `config.json`, which a program running as the person could change outside OSMates,
  as ADR-0161 says of a template's files: the rule holds the person to OSMates' own paths.
- Repositories are named, not discovered: a registry lists none in the spec.

## Alternatives

- cosign 2's simple signing under `.sig` tags: cosign 3 no longer writes it by default, and it needs the tag scheme
  every registry rewrites differently when it copies images.
- The Notary Project's signatures: an X.509 chain per organization and a trust policy file, where cosign's key pair is
  one file the profile holds.
- Signing in OSMates: it would keep a private key on each publisher's Mac, where cosign keeps it in a file, a KMS or a
  hardware key the organization already runs.
- Verifying Rekor's inclusion proof: it needs Sigstore's trust root and the network at each pull, and a private key
  pair signs without the public log.
- `_catalog` for the repositories: not in the spec, and closed on most hosted registries.
- A new MCP tool for the listing: agents clone the library's templates, and a pull stays the person's (ADR-0186
  point 7).

## Amendments

- 2026-11-22, point 4. On a registry without the referrers API, cosign 3.0.3 gives its entry in the tag schema's index
  the config's type, `application/vnd.oci.empty.v1+json`, not the bundle's, so a signed image listed as not signed. In
  the tag schema's index only, an entry of another type now takes its type as end-12a gives a referrer's: the
  `artifactType` of the manifest it names, else, when that is missing or empty, the manifest's config `mediaType`. It
  is kept only when that manifest names the image as its `subject`; one that is gone is left out. The manifest is read
  only for an entry whose type does not already match, at most 16 an index, each of at most 64 KiB and checked against
  its digest. end-12a's answers are read as before: the registry types them.

Tests: `ImageSignatureTests`, `OrganizationImageTests`, `OrganizationImagesTests`, `OCIRegistryClientTests`,
`ManagedProfileTests`, `ManagedPreferencesTests`, `EditionTests.proAddsTheDecidedFeaturesOnly`,
`DaemonRequestAuditTests.recordsTheImageRepositoriesAndNeverALogin`, `TemplateTextTests`,
`MachineCreatorModelTests` (the organization's images), `DomainFuzzTests` (`image-signature`), `GuideTests`.
