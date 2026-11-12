# Clone a machine

Copy a machine to try something risky. For many machines from a state that never changes, use a [template](templates.md).

## Clone a machine

In Terminal:

```sh
osmates vm clone dev scratch
osmates vm clone dev scratch --snapshot clean
osmates vm clone dev scratch --ephemeral
```

- `--snapshot` clones a snapshot instead of the current state.
- `--ephemeral` makes a clone that deletes itself when it stops.

Cloning a running machine copies its current state and leaves it running. A clone takes almost no space until it writes.

### What a clone gets

A clone has its own name, MAC address and identity. It keeps the source's shared folders and clipboard setting. It has no forwarded ports.

A Linux clone doesn't run the source's user-data again.

A Windows clone needs its own license: [Activate Windows](windows.md#activate-windows).

A macOS clone may ask you to sign in to your Apple Account again: [Use iCloud](macos.md#use-icloud).

## Keep a macOS machine's identifier

Xcode knows a Mac by its provisioning UDID. A clone gets a new one, so an app signed with a provisioning profile for the source doesn't run in it. To keep it, keep the source's machine identifier.

In Terminal:

```sh
osmates vm clone xcode xcode-2 --keep-identifier
```

To make a machine from a macOS template in the app, choose **Keep Its Identifier** under **Identity** before you click **Create**.

Only one machine with an identifier runs at a time. Starting a second one is refused, with the name of the one that runs. Shut that one down first.

The source needs to have started once. It makes its identifier at its first start.

## Run one command in a temporary clone

```sh
osmates run dev --copy-in src:/srv/src -- make -C /srv/src test
```

This clones `dev`, starts the clone, copies in `src` and runs the command. Then it deletes the clone and returns the command's exit code. The source stays unchanged.

Add `--copy-out` to bring files back. They arrive with [quarantine information](files.md#open-files-copied-from-a-guest), like downloads.

Leave out the machine to use the [template for agents](templates.md#the-template-for-agents):

```sh
osmates run -- uname -a
```

These clones have no shared folders or forwarded ports.
