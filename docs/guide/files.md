# Copy files and share folders

Move files between your Mac and a machine, share a folder or share the clipboard. For code changes, copy a repository into a machine and bring back a patch to review.

## Copy files

Use `osmates vm copy` in Terminal. Put the machine's name before its path:

```sh
osmates vm copy notes.txt dev:/tmp/
osmates vm copy dev:/var/log .
osmates vm copy notes.txt 'win:C:\Users\Public\'
```

The guest path must be absolute. On Windows, include the drive letter. A destination ending in a slash, or an existing folder, receives the item under its original name.

The guest agent copies files without a network connection or SSH key. Folders travel as tar streams. OSMates checks each file's SHA-256 checksum at the destination.

Files copied into Linux or macOS belong to root by default. To assign them to another guest account, use the account option in the [command reference](https://osmates.com/docs/cli). Sparse files, such as raw disk images, arrive in full and use space for their empty regions too.

To stream input and output of any size, use `vm exec -i`:

```sh
tar c src | osmates vm exec -i dev -- tar x -C /srv
```

## Share a folder of your Mac

1. Select the machine and choose Machine > Machine Settings… > Sharing.
2. Click + and choose a folder.
3. Turn on Read Only if the machine should only read its files.

Changes apply while the machine runs. To remove a share, select it and click - or press Delete. Changing Read Only affects only that folder.

From Terminal:

```sh
osmates vm set dev --share code=$HOME/Projects/code
osmates vm set dev --share docs=$HOME/Documents/specs --read-only
osmates vm set dev --unshare code
```

`osmates vm info dev` lists the shares.

| System | Where to find a share |
|---|---|
| Windows | The drive labelled `osmates`, usually Z: unless that letter is taken |
| Linux | `/mnt/osmates/<name>` |
| macOS | `/Volumes/osmates/<name>` |

Windows uses virtio-win's viofs and WinFsp, installed at the first sign-in. Your account in a Linux guest owns the shared files.

Changes made on your Mac reach file watchers such as inotify and FileSystemWatcher in writable shares. Add `--no-events` to leave those notifications out. For Linux and macOS deletions, see [Keep watched files inside a shared subfolder](known-issues.md#keep-watched-files-inside-a-shared-subfolder).

If a Linux or macOS guest shows stale content, mount the shares again:

```sh
osmates vm remount-shares dev
```

A clone keeps its source's shares. `osmates run` and the MCP tool `vm_run` get none. Agent tools can't add shares.

Reading a shared file in Windows can fail intermittently. See [known issues](known-issues.md#retry-a-failed-read-from-a-windows-shared-folder).

## See what a machine changed that your Mac runs

Programs in a machine can change files in a writable shared folder that your Mac runs later. Git hooks, `.git/config`, editor tasks and build files are examples.

OSMates notes these files when the machine starts. It checks them again when the machine stops or an agent's session ends. When one was added, changed or removed:

- A notification lists the files. Click **Show in Finder** to see them.
- Activity in the library has a line for each file. In Terminal, run `osmates audit show dev`.

Look at a changed file before Git or your editor runs it.

Read-only folders aren't checked. **Sharing** shows a warning for a writable folder that holds a Git repository. Turn on **Read Only**, or copy the repository in as a workspace instead. See [Work on a copy of a repository](#work-on-a-copy-of-a-repository).

A large folder can be checked only in part. See [Limits](#limits).

## Drag files onto a Windows machine

Drag files from Finder into the machine's window. They arrive where you drop them in Windows. A shared file uses its path in the share; other files are copied first.

To copy the other way, drag a file from Windows out of the window and drop it on your Mac. Shared files use the original file on your Mac. Other files copy when you drop them.

## Share the clipboard

1. Open the machine's window and choose I/O > Clipboard, or Clipboard in the toolbar.
2. Pick Off, Mac to Machine, Machine to Mac or Both Ways.
3. Paste with ⌘V to send your Mac's clipboard into the machine. For copies back, keep the machine's window in front when its clipboard changes.

Windows and macOS take text, images and files. Linux takes plain text only; Last Copy lists an image or files it left out. Linux needs `wl-clipboard` or `xclip` in the guest. See [Give it a display](linux.md#give-it-a-display). Without them, Status says the clipboard isn't available and ⌘V goes to the guest.

If a macOS guest asks whether OSMates Agent can paste from other apps, allow it. Until you do, copies in the guest don't reach your Mac.

The menu works while the machine runs or is paused. Use Machine Settings… > Sharing to change the setting at any time.

Status explains what the clipboard is doing. Last Copy shows what it carried, the direction and time, and anything left out with a reason.

New machines share the clipboard both ways. Clones keep the source setting. Machines an agent creates or clones have clipboard sharing off.

From Terminal, `--clipboard` on `vm create`, `vm clone` or `vm set` takes `off`, `to-guest`, `to-mac` or `both`:

```sh
osmates vm set win --clipboard to-guest
osmates vm clipboard read win
echo hello | osmates vm clipboard write win
```

`vm clipboard` reads or writes only the guest's clipboard. It doesn't touch the clipboard on your Mac. On Linux it reads and writes plain text.

## Open files copied from a guest

Files copied from a guest arrive with quarantine information, like downloads. macOS checks an app or script before it first opens.

This applies to:

- `vm copy`, `vm_pull`, `osmates run --copy-out` and `vm_run`'s `copy_out`;
- `vm clipboard read --files`;
- files pasted from a Windows or macOS machine's window, and files dragged from a Windows one.

Files written into a shared folder aren't quarantined. Neither are changes applied from a workspace patch with `git apply`.

`vm clipboard read --files` never replaces a file. A name already in the destination stops the copy. Volumes that can't store quarantine information refuse copies, including some network and FAT volumes. Use a folder on the local disk instead.

If you trust the copied files and want to remove quarantine information, run:

```sh
xattr -dr com.apple.quarantine ~/Downloads/build
```

If read-only files prevent this, make them writable and run `xattr` again. This changes their file modes:

```sh
chmod -R u+rwX ~/Downloads/build
```

## Work on a copy of a repository

A workspace is a folder copied from your Mac into a machine. OSMates returns changes as a patch and applies nothing to the original folder.

1. Create a temporary clone and start it:

   ```sh
   osmates vm clone dev scratch --preset agent-sandbox
   osmates vm start scratch --wait agent
   ```

2. Copy your repository into it:

   ```sh
   osmates workspace push scratch ~/Projects/app
   ```

3. Make your changes in the machine, then collect the patch:

   ```sh
   osmates workspace diff scratch
   ```

`workspace push` copies tracked files, untracked files that aren't ignored and submodules. It includes Git objects, refs, the index and hooks, with a configuration written by OSMates. Your credentials and Git settings stay on your Mac. Other folders copy in full. A folder writable through a shared folder is refused.

`workspace diff` writes a patch for `git apply` against the folder as it was pushed. Read the report beside the patch before applying it. It flags changes that could run code on your Mac:

- Git hooks and settings such as `.gitattributes`;
- agent settings such as `.mcp.json` and `CLAUDE.md`;
- CI configuration and build scripts;
- editor tasks and shell settings such as `.vscode/tasks.json` and `.envrc`;
- links, executables and names that refer to the same file on your Mac.

The `agent-sandbox` preset makes a temporary clone with no shares, clipboard sharing off and agent sessions recorded. Windows and macOS clones are muted too. Its network access is never open, and its guest keeps its screen on and unlocked. See [Give an agent a sandbox](agents.md#give-an-agent-a-sandbox).

When a temporary machine with a workspace stops, OSMates collects its diff before deleting it. If that fails, the machine stays until you run `workspace diff` or `vm delete`.

Use `osmates run --workspace` to do this around one command, and `osmates code` to give a coding agent a machine of its own that keeps the copy. See [Code with an agent in its own machine](code.md). Agents use `vm_workspace_push` and `vm_workspace_diff`.

## Export a disk

1. Shut the machine down.
2. Select it in the library.
3. Choose Machine > Export Disk…
4. Choose RAW or qcow2 under Format.
5. Click Export.

If the machine has more than one disk, choose one under Disk. Storage in the machine's Overview shows the progress and Cancel.

From Terminal:

```sh
osmates vm export dev ~/Desktop/dev.qcow2 --format qcow2
osmates vm export dev ~/Desktop/data.img --disk 2
```

An export runs as a job you can follow or cancel. It reads a clone of the disk, so you can start the machine again while it exports.

In Terminal, the destination must be new unless you add `--replace`. OSMates won't export into its own library. A cancelled or failed export removes a new output file. A replaced file is left empty.

RAW uses only allocated space on volumes that support sparse files, such as APFS. On exFAT it uses the disk's full size. FAT32 can't store files over 4 GB.

Import the result with `osmates vm import <file>` to get a new MAC address. For Linux, `osmates vm create <name> --image <file>` sets it up again with cloud-init.

## Limits

Each shared folder is checked for what a machine changed within these limits:

| Limit | Past it |
|---|---|
| 200,000 files and folders | Only part of the folder is checked. `osmates vm events dev` says so. |
| 10,000 files your Mac runs | Only part of the folder is checked. `osmates vm events dev` says so. |
| 16 MiB for one file | The file is compared by size and date, not content. |
| 256 MiB of files read in one folder | The rest are compared by size and date too. |

Symbolic links aren't followed.
