# Install and update OSMates

Install the private beta and connect your account for updates. Your Mac must meet the [requirements](requirements.md).

## Download OSMates

1. Open the invite sent to your email.
2. Sign in with Discord at [osmates.com/beta](https://osmates.com/beta). You need the OSMates Beta role and must accept the server's rules.
3. Download `OSMates-<version>.dmg`.

## Open it the first time

1. Open the disk image. In its window, drag **OSMates** onto **Applications**.
2. Open OSMates from **Applications**. Confirm the prompt about an app downloaded from the internet.
3. In the welcome window, click **Connect…** under **Beta Updates** and [connect your account](#connect-your-beta-account).
4. Click **Create Debian Machine**, or **Another System…** to open [New Machine](create-machine.md).

**Create Debian Machine** makes a machine with the [Debian defaults](requirements.md#what-each-machine-gets), your account name and the public keys in `~/.ssh`. The machine has no desktop. It's meant for Terminal or an agent. Nothing downloads until you click the button.

Crash reports and usage statistics are off. You can turn them on in the welcome window or in **Settings > Privacy**. OSMates goes online only to check for updates and download systems, and once a day for [your account](account.md#what-a-signed-in-mac-sends) while you're signed in.

To reopen the welcome window, choose **Help > Welcome to OSMates**.

## If OSMates asks to be moved

Opened from the disk image, or as a temporary copy macOS made, OSMates asks you to move it to **Applications**. It can't start its background service or install updates from there.

1. Click **Show in Finder**. OSMates quits, and Finder shows it.
2. Drag **OSMates** to the **Applications** folder.
3. Open OSMates from **Applications**.

Move it with Finder. A copy made in Terminal keeps asking.

## Start the background service

A background service keeps machines running after you quit the app. OSMates registers it the first time you open the app.

If the welcome window or the library asks you to allow it:

1. Click **Open Login Items Settings**.
2. Turn on OSMates in **Login Items**.
3. Return to OSMates.

**Settings > General** shows the service's **Status** and **Version**. Click **Unregister…** to turn it off and **Register** to turn it back on.

## Add the command line

1. Choose **OSMates > Settings… > Command Line**.
2. Turn on **osmates in Terminal**.
3. Turn on **Add ~/.local/bin to the PATH**, unless your shell already searches that folder.
4. Open a new Terminal window and run:

```sh
osmates status
```

The first switch links `~/.local/bin/osmates` to the command inside the app. It needs no administrator password. If you move the app and Terminal says `command not found: osmates`, open OSMates once to repair the link.

To install the command for every account on the Mac:

```sh
sudo mkdir -p /usr/local/bin && sudo ln -sfn /Applications/OSMates.app/Contents/Helpers/osmates /usr/local/bin/osmates
```

Commands to try next are in [Use the command line](cli.md).

## Add the command line to your shell

The PATH switch adds two lines to your login shell's startup file, after backing up the file.

| Shell | File |
|---|---|
| zsh | `~/.zprofile` |
| bash | The first of `~/.bash_profile`, `~/.bash_login` and `~/.profile` that exists, or a new `~/.bash_profile` |
| fish | `~/.config/fish/conf.d/osmates.fish` |

If OSMates can't edit the file, **Settings** shows the lines with a **Copy** button. Add `~/.local/bin` to your PATH yourself if you use another shell or set `ZDOTDIR` or `XDG_CONFIG_HOME`.

Turning off a switch removes only what it added. The PATH lines stay when you turn off the command link.

## Connect your beta account

1. Open **Settings > Updates**, or use **Beta Updates** in the welcome window.
2. Click **Connect…** and sign in with Discord when the browser opens.
3. Return to **Settings > Updates**. **Beta Updates** shows **Connected as** and your Discord name.

Until you connect, **Check for Updates…** shows an error.

Click **Disconnect…** to remove this Mac from your account. If your access ends or changes, **Settings** tells you what to do.

Report problems in the `#osmates-feedback` forum on Discord. Release notes are in `#osmates-releases`.

## Update OSMates

Choose **OSMates > Check for Updates…**. To change automatic checks and downloads, open **Settings > Updates**.

Only official builds check for updates. Builds made from source don't.

## Finish an update with machines running

Open the new version to finish the update. If no machines or jobs are running, it finishes on its own. Otherwise:

1. In **Finish Updating OSMates**, review each machine and job.
2. Choose **Suspend**, **Shut Down** or **Wait** for each machine. Choose **Wait** or **Cancel** for each job.
3. Click **Finish Update**.

**Suspend** is the default when a machine supports it and there's room to save its memory. Click **Later** to leave the update pending. You can finish it from the library or the [menu bar](app.md#use-the-menu-bar).

Suspended and shut-down machines start again after the update, with their windows restored. Each machine's first start saves a snapshot, so you can [go back](snapshots.md#recover-after-an-osmates-update).

Until the update finishes, `osmates` commands exit with code 75 and say what's still running.

## Finish an update from Terminal

On a Mac nobody sits at, run this in the logged-in user's session. This needs [OSMates Pro](editions.md#what-pro-adds). **Finish Update** in the app doesn't.

```sh
/Applications/OSMates.app/Contents/MacOS/OSMates --finish-update
```

It applies the default choice to each machine and job. To choose, add `--choose <id>=<choice>` for each one. The choices are `suspend`, `shutDown`, `wait` and `cancel`. `osmates status` lists the IDs and the choices each one offers.

| Exit code | Meaning |
|---|---|
| `0` | Every machine is back |
| `1` | The update failed. The output lists the machines that didn't return |
| `64` | A machine or job doesn't offer the choice you gave |

Over SSH, start the app in the user's session, then check the result:

```sh
open -n -W -a OSMates --args --finish-update
osmates status
```

`open` doesn't return the exit code of the app. Use `osmates status` to confirm the update finished.

## Uninstall OSMates

1. Delete machines you don't need. Shut down the ones you keep.
2. Run `osmates mcp uninstall <client>` for each agent you connected.
3. If you set up ssh by name, run `osmates ssh-config uninstall`.
4. Turn off both switches in **Settings > Command Line**. Remove a link you made with `sudo` yourself: `sudo rm /usr/local/bin/osmates`.
5. If you signed in to an account, [sign out](account.md#sign-out) and remove this Mac to free its place.
6. In **Settings > General**, click **Unregister…**.
7. Quit OSMates and move it to the Trash.

Your machines, agent permissions, SSH keys, audit trail and recordings stay in `~/Library/Application Support/OSMates`. Downloaded images stay in `~/Library/Caches/OSMates`, or in the folder you moved them to in **Settings > General**.

To delete both folders, unlock the audit files first:

```sh
chflags -R nouchg,nouappnd ~/Library/Application\ Support/OSMates/Audit
```
