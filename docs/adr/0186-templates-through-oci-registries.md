---
status: accepted
date: 2026-11-12
---

# ADR-0186: A template goes through any OCI registry as an artifact of 32 MiB chunks, and a pull is checked whole before it joins the library

## Context

- A template ([ADR-0161](0161-templates-for-new-machines.md)) lives in one Mac's library. People want the same base
  on another Mac, a colleague's or a CI host's, and a pinned version of it.
- OCI registries already store, sign in, share and keep blobs by digest. The OCI Distribution Spec 1.1 names the
  endpoints: a blob's `HEAD` and `GET` (end-2), an upload's `POST` and `PUT` with `?digest=` (end-4a, end-6) or its
  chunked `PATCH` (end-5), a manifest's `GET` and `PUT` (end-3, end-7), the error body `{"errors": [{"code",
  "message"}]}` and a manifest of at least 4 MiB that a registry should take. Its blobs are deduplicated by digest
  within a repository, so a range pushed before is found with one `HEAD`.
- The OCI Image Spec 1.1's guidance for artifacts: an image manifest with `artifactType`, a `config` of the
  artifact's own media type, and `layers` that are the artifact's blobs, each a descriptor with a digest, a size and
  annotations; `org.opencontainers.image.title` names a layer's file.
- Docker's token authentication: a `401` with `WWW-Authenticate: Bearer realm=...,service=...,scope=...`, a `GET` of
  the realm with Basic or nothing, or, for an identity token, its OAuth 2 form: a `POST` of `grant_type=refresh_token`.
  docker-credential-helpers' protocol: `docker-credential-<name> get` with the registry on standard input, answering
  `{"ServerURL", "Username", "Secret"}`, and config.json's `credHelpers`, `credsStore` and `auths`.
- A disk is mostly holes: a Debian template's 8 GiB disk holds about 2 GiB of data. A Windows disk holds 30 to 60 GB.
- Apple's open source containerization 0.54.0 has `ContainerizationOCI`: `RegistryClient`, `LocalContentStore`,
  `Authentication` and `KeychainHelper`. Read for this decision:
  - Its push sends a blob in one `PUT` after a `POST`, with no chunked upload and no way to resume one, and its
    request function is internal, so a caller cannot add `PATCH`.
  - Its pull streams a blob whole; it never asks for a range.
  - Its credentials are `BasicAuthentication` or `KeychainHelper`, which reads and writes items of its own in the login
    keychain. It reads neither Docker's config.json nor its helpers.
  - It is built on AsyncHTTPClient and SwiftNIO with NIOSSL. [ADR-0150](0150-local-mcp-over-authenticated-http.md)
    point 2 keeps SwiftNIO in `osmates-remoted` alone, and using even its types links its target's dependencies.
  - `LocalContentStore` keeps each blob as a file named by its digest, which would hold a disk's data twice.

## Decision

1. **The artifact.** An OCI image manifest with `artifactType` `application/vnd.osmates.machine.v1`.
   - Its config, `application/vnd.osmates.machine.config.v1+json`, holds the template's settings as an image carries
     them (point 2), each file it carries with its size, and the range size.
   - Each layer, `application/vnd.osmates.machine.chunk.v1`, is one range of 32 MiB of one file, or the file's last
     range, annotated with `org.opencontainers.image.title` (the file's path in the bundle) and
     `com.osmates.chunk.offset`. A range of zeros has no layer.
   - The manifest's `org.opencontainers.image.created` is the template's `templateSince`, so pushing the same template
     again gives the same manifest and digest.
2. **What it carries.** The files a clone takes ([ADR-0033](0033-clones-and-runs.md)): `disk.img`, `disk-2.img` and
   on, `nvram.bin`, `auxiliary-storage.bin`, `hardware-model.bin`, `firmware.fd`, `clock` and `tpm/`'s files. Never
   the machine identifier, the password, snapshots, logs, the seed, user-data, the SSH key, the workspace or a disc.
   `MachineConfiguration.forImage()` leaves out what is the person's or this Mac's: shares, credential grants, forwards,
   the workspace, the owner, start at login, keep-awake, the watchdog, the disc, the recording, the USB devices, the
   creator, the preset, the origin, the generation and a network this Mac names. The guest's accounts, keys and files go
   with the disk.
3. **Push.** `osmates template push <template> <registry/repository[:tag]> [--username <user>] [--json]`.
   - It needs `EditionFeature.templatePush`, which Pro adds, through `editions.require`: the one check.
   - Only a template, else `notATemplate`. In its settings turn, which Turn Back into Machine takes too, osmatesd
     clones each file in the bundle as `.export-<job>-<n>.img`, opens it and unlinks it, as an export does
     ([ADR-0147](0147-importing-machines-and-exporting-disks.md) point 8); the next start takes up a clone left
     between the two.
   - Each range is read with `SEEK_DATA`, hashed with SHA-256, and sent with `POST` and `PUT` only when `HEAD` says the
     repository lacks it; then the config and the manifest by its tag, `latest` by default. A push that stopped sends
     only what the registry lacks when run again.
   - A manifest over 4 MiB, about 16,000 ranges with data or 500 GiB, is `tooLarge`, found as the ranges are read.
4. **Pull.** `osmates template pull <reference> [<name>] [--username <user>] [--json]`, in every edition. The name is
   the repository's last part unless given.
   - The manifest, at most 4 MiB, is checked against the digest the reference pins and the one the registry gives.
     An index, a Docker manifest list and another media type are `notAMachineImage`.
   - The config, at most 1 MiB, is checked against its digest, then `MachineImageLayout` checks the whole image before
     anything is written: each path is one a machine carries and within its size, the disks are the sizes the settings
     give, a macOS image has its platform files and a Windows image its firmware, the settings pass
     `MachineConfiguration.validate()` and the Mac's limits, and each layer is a range of its file, once.
   - The name is held, and the startup volume's library needs room for the ranges not yet received.
   - The files are made sparse at their sizes in `.pulls/<digest>` of the startup volume's library, out of backups.
     Each range's size and SHA-256 are checked before it is written, and it is recorded. Another image's pull sends an
     earlier partial pull to the trash; the same manifest's goes on from it, reading each recorded range back and
     hashing it first.
   - Once every range is in, the folder gets `config.json` and is renamed into the library as the template's bundle.
     The template has a new identifier and MAC address, the microphone off, `templateSince` now and `pulledFrom`
     with the reference and digest. Its clients hear of it as of a created machine.
5. **The registry client.** OSMates' own, on URLSession, which takes the Mac's proxies and trust settings.
   - HTTPS to every registry; plain HTTP only to one on this Mac (`localhost`, `127.0.0.0/8`, `[::1]`), as Docker
     allows. Docker Hub is `docker.io` with `library/` for a name without a namespace, at `registry-1.docker.io`.
   - A `401` is answered once per request with the registry's challenge: a bearer token from its realm, or Basic.
   - A remote registry's realm, upload location and redirects are HTTPS, or `insecure`: it can't point this Mac at a
     service of its own. Only a registry on this Mac names others here over plain HTTP.
   - A redirect to another origin drops `Authorization`, and a token request that holds an identity token in its body
     follows none.
   - `GET`, `HEAD` and a manifest's `PUT` are tried again after a failed connection, a `429` or a `5xx`, up to 4 times,
     1, 2 and 4 seconds apart; an upload starts again with a new `POST`. A body is read up to its limit: the blob's
     size, 4 MiB for a manifest, 64 KiB for an error or a token.
6. **Credentials.** `osmates`, where the person runs it, reads config.json in `$DOCKER_CONFIG` or `~/.docker`: the
   registry's `credHelpers` entry, else `credsStore`, else `auths`. A helper is `docker-credential-<name>` on the
   person's PATH, given `https://index.docker.io/v1/` for Docker Hub and `host[:port]` otherwise, and ended after 2
   minutes, time for a keychain prompt the person answers, with an error that says so. `--username` reads
   the secret from standard input, or the terminal without echo. The credential goes with the job's request to
   osmatesd, which keeps it for the job alone: no summary, log or trail line holds the secret, the trail names the user,
   and a failure's text is not recorded. osmatesd never writes a login.
7. **Agents.** No MCP tool: pushing sends a template off the Mac, and pulling makes one, which ADR-0161 point 7 keeps
   the person's. `AgentOperation.classify` refuses both as the person's. `job_status`'s output gains the two results.
8. **Errors.** `ServiceError.imageTransfer(ImageTransferProblem)`: `unauthorized`, `denied`, `notFound`,
   `blobMissing`, `tooManyRequests`, `registryFailed` with the registry's own words marked as not OSMates',
   `unreachable`, `insecure`, `notAMachineImage`, `digestMismatch` and `tooLarge`.

## Consequences

- A template moves between Macs and people through any OCI registry, with the registry's own sign-in and sharing.
- A second push of an unchanged template sends nothing but `HEAD`s. A template made from a pulled one shares the
  pulled chunks it did not change in the registry.
- Holes and zeros cost nothing to push or pull. Data goes uncompressed, so a disk's data goes over the network as it
  is on the disk.
- A pushed image holds the guest's accounts, SSH public keys and files, and a Windows image its TPM state, which
  unseals what that TPM sealed. A public repository shows them to anyone.
- A pulled template has no password: `vm sign-in` needs `osmates vm password` first.
- Resuming a pull reads the recorded ranges back once; a push reads the whole template again and sends only what is
  missing.
- A template whose data needs more than 4 MiB of manifest cannot be pushed.
- A registry that keeps blobs per repository uploads them again for another repository.
- The app has no Push or Pull yet; the command line has both.
- `IntegrationTests` do not cover it: a real push and pull is a guest check outside them, through the distribution
  project's `registry` on this Mac.

## Alternatives

- Apple's containerization: its upload cannot be chunked or resumed, its credentials are its own login keychain items,
  and it brings SwiftNIO and NIOSSL into osmatesd. Its types alone still link its dependencies.
- ORAS: a Go program, which OSMates would ship and run beside osmatesd.
- One layer per file: a 40 GB layer resumes from nothing, and an unchanged range is sent again.
- Chunked `PATCH` uploads of whole files: a range per blob resumes as well, is deduplicated, and needs no upload
  session that a registry may forget.
- gzip or zstd layers: no measurement yet says what they save on a sparse disk against what they cost on the Mac.
- A tar of the bundle: it loses holes and dedup by range.
- The credential library of [ADR-0160](0160-proxy-credentials.md): its values serve the guest's proxy and keep no user
  name, and Docker's store is where the person's other tools already signed in.
- An MCP tool: it would let an agent send a template off the Mac.

## Amendments

- Points 3, 4, 5 and 7 are amended by [ADR-0197](0197-organization-images-and-their-signatures.md) on 2026-11-13:
  `template push --publisher` writes `org.opencontainers.image.authors`. A pull reads the organization's keys before
  it asks the registry anything, refuses an image outside `ImageRepositories` while `AllowOtherMachineSources` is
  `false`, and with `ImageSigningKeys` checks the image's cosign bundle after the manifest's digest and before anything
  else, keeping `pulledFrom.signedBy` and `publisher`. The client also reads tags (end-8b) and referrers (end-12a, or
  the referrers tag schema). `template list --remote` and `template repositories` list an organization's images and
  name the person's repositories; neither is an agent's, and no tool is added.
- Point 2 is amended by [ADR-0198](0198-usb-camera-on-the-engine.md) and
  [ADR-0199](0199-fido-security-key-on-the-engine.md) on 2026-11-13: `forImage()` also leaves out the camera, whose
  setting names this Mac's camera, and the security key's setting. `security-key.json` is not among the files, so a
  pulled template has both off.
- Point 2 and the consequence on a Windows image's TPM state are amended by
  [ADR-0260](0260-one-machine-on-several-macs.md) on 2026-12-17: a push never carries `tpm/`, since a template has no
  TPM state ([ADR-0161](0161-templates-for-new-machines.md)'s amendment of that date), and a pull drops the `tpm/` of
  an image pushed before that date, so a machine made from a pulled template gets a new TPM. Images pushed before that
  date still hold their template's TPM state in their registry.
