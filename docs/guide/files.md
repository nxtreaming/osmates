# Files, the clipboard and shared folders

Copy files in and out, or share a folder of your Mac with a machine. Or push a repository in, and take the guest's changes back as a patch.

## Copy files

```sh
osmates vm copy notes.txt dev:/tmp/
osmates vm copy dev:/var/log .
tar c src | osmates vm exec -i dev -- tar x -C /srv
```

- Name the guest side `<machine>:<absolute path>`, as scp does. In Windows the path starts with its drive.
- A destination that ends with a slash, or is a folder, gets the item under its own name.
- Folders move as tar streams. Each file is checked by its SHA-256 at the other end.
- A file with holes, such as a raw disk image, arrives in full, and its holes take room in the guest.
- What's copied into a Linux or macOS guest belongs to root, unless `--owner` names another account.
- `vm exec -i` streams input and output both ways, however large.

The guest agent does the copying, so the guest needs no network or SSH key.

## Share a folder of your Mac

```sh
osmates vm set dev --share code=$HOME/Projects/code
osmates vm set dev --share docs=$HOME/Documents/specs --read-only
osmates vm set dev --unshare code
```

A share works at once while the machine runs, and `vm info` lists them. The Sharing pane of Machine Settings… does the same: + adds a folder, - or Delete removes the selected one, and each folder has its own Read Only switch, which changes only that while the machine runs.

- Windows shows shares under a drive labelled `osmates`, which is Z: unless that letter is taken. It reads them through virtio-win's viofs and WinFsp, which its first sign-in installs.
- Linux mounts a share at `/mnt/osmates/<name>`, and macOS at `/Volumes/osmates/<name>`. Your account in a Linux guest owns your files there.
- `--read-only` keeps the guest from changing a share.
- Changes on your Mac to a writable share reach the guest's file watchers, such as inotify and FileSystemWatcher. `--no-events` leaves them out. On Linux and macOS, deleting a file right in a share's top folder doesn't reach them; deleting one in a folder below it does.
- `osmates vm remount-shares` mounts the shares again, when a Linux or macOS guest still shows stale content.
- A clone keeps its source's shares. `osmates run` and `vm_run` get none, and no agent tool adds one.

Reading a share from Windows can fail now and then. See [known issues](known-issues.md#reading-a-shared-file-in-windows-can-fail).

## Drag files onto a Windows machine

Drag files from Finder onto a Windows machine's window, and they drop where they land in Windows. A file in a share drops as its path there. Others are copied in first.

It works the other way too. Files you drag in Windows off the window carry on as a drag on your Mac. A file in a share arrives as the file on your Mac, and others are copied once dropped.

## Use the clipboard with Windows

A Windows machine's clipboard meets the one on your Mac:

- text, images and files go to the guest when you paste (⌘V) in its window;
- they come to your Mac when they change in the guest while its window is in front.

`--clipboard` on `vm create`, `vm clone` and `vm set` picks the way: `off`, `to-guest`, `to-mac` or `both`. A Windows machine you create shares both ways, and a clone keeps its source's setting. Machines an agent makes or clones don't share the clipboard.

In the app, the Clipboard menu in the machine's toolbar and I/O > Clipboard pick the same: Off, Mac to Machine, Machine to Mac or Both Ways, while the machine runs or is paused; the Sharing pane of Machine Settings… picks it any time. Below the choices, Status says what the clipboard is doing, and Last Copy what it carried last, which way and when, and what it left out and why.

```sh
osmates vm set win --clipboard to-guest
osmates vm clipboard read win
echo hello | osmates vm clipboard write win
```

`vm clipboard` reads and writes the guest's clipboard only, never the one on your Mac. Linux and macOS guests share no clipboard with your Mac yet.

## Files from a guest are quarantined

What you copy, pull, paste or drag from a guest arrives on your Mac as a download does. macOS checks an app or a script from it before it first opens.

- That covers `vm copy` and `vm_pull` from a guest, `osmates run --copy-out` and `vm_run`'s `copy_out`, `vm clipboard read --files`, and files you drag or paste from a Windows machine's window.
- Files a guest writes into a shared folder aren't quarantined, and neither is what `git apply` makes of a workspace's patch.
- `vm clipboard read --files` replaces nothing. A name already in the folder stops the copy.
- A volume that can't keep the quarantine, such as some network or FAT volumes, refuses the copy. Copy to a folder on your Mac's disk instead.

When you trust what came from the guest, remove the quarantine:

```sh
xattr -dr com.apple.quarantine ~/Downloads/build
```

If some of the items are read-only, `xattr` can't change them. Make them writable first, which changes their modes:

```sh
chmod -R u+rwX ~/Downloads/build
```

## Work on a copy of a repository

A workspace is a folder of your Mac copied into a machine. Its changes come back as a patch, and OSMates applies nothing.

```sh
osmates vm clone dev sbx --preset agent-sandbox
osmates vm start sbx --wait agent
osmates workspace push sbx ~/Projects/app
osmates workspace diff sbx
```

`workspace push` copies a git work tree's tracked files, and the untracked ones no rule ignores, with its submodules. The copy gets a `.git` of its objects, refs, index and hooks, with a configuration OSMates writes. Your credentials and git settings stay on your Mac. Any other folder goes in whole. A folder that a machine can write through a share is refused.

`workspace diff` writes a patch that `git apply` takes on the folder as it was pushed. Beside the patch, a report lists the changed files that can run something on your Mac once applied:

- git hooks, and git settings such as `.gitattributes`;
- agents' settings, such as `.mcp.json` and `CLAUDE.md`;
- CI workflows and build scripts;
- editor tasks and shell settings, such as `.vscode/tasks.json` and `.envrc`;
- links, executables and names that are one file on your Mac.

The `agent-sandbox` preset makes an ephemeral clone with no shares, the clipboard off and agents' sessions recorded. A Windows or macOS clone is muted too. It keeps the source's network. When an ephemeral machine with a workspace stops, OSMates takes its diff first. One whose diff can't be taken stays, until `workspace diff` or `vm delete`.

`osmates run --workspace` does the same around one command. Agents use `vm_workspace_push` and `vm_workspace_diff`.
