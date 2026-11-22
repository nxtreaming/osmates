# Copy files and share folders

Copy files between your Mac and a machine, share a folder of your Mac, or share the clipboard. The machine must be running with the guest agent answering.

## Copy files

In Terminal, put the machine's name before its path:

```sh
osmates vm copy notes.txt dev:/tmp/
osmates vm copy dev:/var/log .
osmates vm copy notes.txt 'win:C:\Users\Public\'
```

- The guest path must be absolute. On Windows, include the drive letter.
- A destination that ends in a slash, or an existing folder, receives the item under its original name.
- Files copied into Linux or macOS belong to root. The [command reference](https://osmates.com/docs/cli/vm/copy) lists the option for another account.

Copies need no network and no SSH key. Each file is checked with a SHA-256 checksum at the destination.

To stream data of any size, use `vm exec -i`:

```sh
tar c src | osmates vm exec -i dev -- tar x -C /srv
```

## Share a folder of your Mac

1. Select the machine and choose **Machine > Machine Settings… > Sharing**.
2. Click **+** and choose a folder.
3. Turn on **Read Only** if the machine shouldn't change it.

Shares apply while the machine runs. To remove one, select it and click **-**.

In Terminal:

```sh
osmates vm set dev --share code=$HOME/Projects/code
osmates vm set dev --share docs=$HOME/Documents/specs --read-only
osmates vm set dev --unshare code
```

Find a share in the machine:

| System | Location |
|---|---|
| Windows | The drive labelled `osmates`, usually Z: |
| Linux | `/mnt/osmates/<name>` |
| macOS | `/Volumes/osmates/<name>` |

File watchers such as inotify see changes you make on your Mac in writable shares. Add `--no-events` to turn that off.

If a Linux or macOS machine shows stale content, mount the shares again:

```sh
osmates vm remount-shares dev
```

A clone keeps its source's shares. `osmates run` and agent tools get none.

### Drag files in and out of a Windows or macOS machine

Drag files from Finder into the machine window. They arrive where you drop them. To copy the other way, drag a file out of the window onto your Mac.

Shared files are used in place. Other files are copied when you drop them.

It works while you're signed in at the machine and its screen is unlocked.

## See what a machine changed in a shared folder

Programs in a machine can change files in a writable shared folder that your Mac runs later, such as Git hooks, `.git/config`, editor tasks and build files. OSMates notes these files when the machine starts and checks them again when it stops or an agent's session ends.

When one was added, changed or removed:

- A notification lists the files. Click **Show in Finder** to see them.
- Activity shows a line for each file. In Terminal, run `osmates audit show dev`.

Look at a changed file before Git or your editor runs it.

**Sharing** warns when a writable folder holds a Git repository. Turn on **Read Only**, or [work on a copy of the repository](#work-on-a-copy-of-a-repository) instead.

Limits:

- Read-only folders aren't checked, and symbolic links aren't followed.
- A folder with more than 200,000 files and folders, or more than 10,000 files your Mac runs, is checked only in part. `osmates vm events dev` says so.
- A file over 16 MiB, and every file after the first 256 MiB read in a folder, is compared by size and date, not content.

## Share the clipboard

1. In the machine window, choose **I/O > Clipboard**.
2. Choose **Off**, **Mac to Machine**, **Machine to Mac** or **Both Ways**.
3. Press ⌘V to paste your Mac's clipboard into the machine.

To copy back, keep the machine window in front when its clipboard changes.

| System | What is shared |
|---|---|
| Windows | Text, images and files |
| macOS | Text, images and files |
| Linux | Plain text |

On Linux, the guest needs `xclip` (X11) or `wl-clipboard` (Wayland). Without them, **Status** says the clipboard isn't available. See [Give it a display](linux-use.md#give-it-a-display).

**Status** shows what the clipboard is doing. **Last Copy** shows the direction, the time and anything left out. The same setting is in **Machine Settings… > Sharing**.

If a macOS machine asks whether OSMates Agent can paste from other apps, allow it. Until you do, copies in the guest don't reach your Mac.

New machines share both ways. Clones keep the source's setting. Machines an agent creates start with sharing off.

In Terminal:

```sh
osmates vm set win --clipboard to-guest
osmates vm clipboard read win
echo hello | osmates vm clipboard write win
```

`vm clipboard` reads and writes only the machine's clipboard.

## Open files copied from a guest

Files you copy out of a machine arrive with quarantine information, like downloads. macOS checks an app or script before it first opens.

This applies to `vm copy`, `osmates run --copy-out`, `vm clipboard read --files` and files pasted or dragged from a Windows or macOS machine. Files in a shared folder aren't quarantined.

Volumes that can't store quarantine information refuse the copy. Some network and FAT volumes are like this. Copy to a local folder instead.

If you trust the files, remove the quarantine:

```sh
xattr -dr com.apple.quarantine ~/Downloads/build
```

If read-only files block this, make them writable first with `chmod -R u+rwX ~/Downloads/build`.

## Work on a copy of a repository

`workspace push` copies a repository into a machine. `workspace diff` brings back the changes as a patch for `git apply`. Nothing is applied to your folder.

```sh
osmates vm clone dev scratch --preset agent-sandbox
osmates vm start scratch --wait agent
osmates workspace push scratch ~/Projects/app
osmates workspace diff scratch
```

Read the report beside the patch before you apply it. It flags changes that could run code on your Mac, such as Git hooks, CI configuration and agent settings.

For the full workflow, see [Code with an agent in its own machine](code.md).

## If it doesn't work

- Deleted files in a shared folder go unreported: [Shared folder doesn't report deleted files](known-issues.md#shared-folder-doesnt-report-deleted-files).
- Reads from a Windows share fail now and then: [Reading from a Windows shared folder fails](known-issues.md#reading-from-a-windows-shared-folder-fails).
- A program in a Windows share won't run as administrator: [Program in a Windows shared folder won't run as administrator](known-issues.md#program-in-a-windows-shared-folder-wont-run-as-administrator).
