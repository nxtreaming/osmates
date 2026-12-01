# Shared-folder probe

`probe.sh` asks Virtualization.framework's shares, through OSMates, what Apple does not document
([ADR-0082](../../../docs/adr/0082-workspaces-and-shares-on-virtualization.md) point 1): whether a share set while the
machine runs shows in a mount made before it and in use, and whether OSMates then counts it mounted, what a guest
reads after the Mac rewrites a file in place or saves it by rename, with and without the replay of the Mac's changes,
whether a fresh read gives the Mac's new time, whether a remount is refused while a shell's folder is on the mount,
whether a machine's memory saves and restores while it serves shares, with a file open for writing in the guest, and,
after it stops and starts the machine once, whether a share set before the start is seen at boot. It is evidence, not
product code.

```sh
scripts/probes/shared-folders/probe.sh <machine> <work folder>    # a running library machine with its agent
```

It prints one line per question and the times it measured. Run it on a new Debian 13 machine of the library and on a
macOS machine with its agent; it adds and removes shares named `probe-*`, takes and deletes snapshots named `probe-*`,
stops the machine once and starts it again with `--wait agent`, and leaves nothing else. The results go into the ADR's
Evidence.
