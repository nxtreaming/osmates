# Share templates through a registry

Push a template to an OCI registry, then pull it on another Mac. Pushing needs OSMates Pro. Pulling works in every edition.

## Before you start

- Make the template you want to share: [Make a template](templates.md#make-a-template).
- Sign in to the registry with `docker login`. OSMates uses the same login.
- A registry on your Mac can use plain HTTP. Every other registry needs HTTPS.

## Push a template

In Terminal:

```sh
osmates template push base ghcr.io/acme/base:1.0
```

The template goes up in chunks of 32 MiB. Empty parts of its disks are skipped. The command prints the image's digest when it's done.

If the push stops, run the same command again. Chunks the registry already has aren't sent twice.

The image holds the guest's accounts, keys and files, as they are on its disks. The template's password, shared folders, credentials and snapshots stay on your Mac.

## Pull a template

In Terminal:

```sh
osmates template pull ghcr.io/acme/base:1.0
osmates vm clone base web
```

The new template takes the last part of the image's name, here `base`. To choose another name, add it after the image.

Each chunk is checked before it's written. The template appears in the library once every chunk is in. If the pull stops, run the same command again to continue.

The new template has no password. Set one with `osmates vm password base` if you use `osmates vm sign-in`.

## Pull one exact push

A tag can point to a newer push later. To get exactly one push, pull it by its digest:

```sh
osmates template pull ghcr.io/acme/base@sha256:<digest> base-1
```

## Sign in without Docker

Add `--username`. Type the password or token when asked, or send it on standard input:

```sh
printf %s "$REGISTRY_TOKEN" | osmates template push base ghcr.io/acme/base:1.0 --username acme-bot
```

## Limits

- A template's data fits in about 16,000 chunks, about 500 GiB.
- Chunks aren't compressed.
- Agents can't push or pull templates.
