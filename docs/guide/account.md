# Sign in to your account

Sign in to use your Pro or Team plan on this Mac. Free needs no account, and a Mac that isn't signed in sends nothing to one.

## Before you start

- You need the app from osmates.com with account sign-in. A build from source has none. See [Account sign-in](editions.md#account-sign-in).
- Your plan is on your TablePro Account at account.tablepro.app. The same account signs in to TablePro.

## Sign in

1. Choose **OSMates > Settings…** and click **Account**.
2. Click **Sign In…**.
3. Sign in on the page that opens, with your email, a passkey, GitHub, Google or Apple.

The pane shows your address, your plan and this Mac.

## Sign in from Terminal

In Terminal:

```sh
osmates account sign-in
```

At the Mac's screen, this opens the same page in OSMates. Over SSH, it prints a page and a code. Open the page on any device and enter the code within 10 minutes. Add `--device` to get a code at the Mac's screen too.

Signing in over SSH needs an unlocked login keychain. If nobody is logged in at the Mac, log in there once, or [activate it without internet](#activate-a-mac-without-internet).

## Free a place for another Mac

Pro runs on up to 3 Macs for each person. Team runs on up to 3 Macs for each seat. Two users of one Mac signed in to the same account share one place.

1. In **Settings > Account**, click **Macs…**.
2. Click **Remove…** next to the Mac you no longer use.
3. Click **Remove**.

The removed Mac signs out the next time it checks your account. It then runs Free, and machines that run keep running.

When all 3 places are taken, another Mac runs Free. **Settings > Account** names the Macs that hold the places.

In Terminal:

```sh
osmates account macs
osmates account remove-mac <mac>
```

## Activate a Mac without internet

A Mac that can't reach the internet uses an activation file made for it.

1. In **Settings > Account**, click **Activate Without Internet…**.
2. Click **Copy** next to the machine ID.
3. On a device with internet, sign in at account.tablepro.app.
4. Choose **Devices > Create offline file…** and paste the ID.
5. Bring the file to the Mac.
6. Click **Import Activation File…** and choose the file.

In Terminal:

```sh
osmates account machine-id
osmates account import <file>
```

A Pro file lasts up to a year. A Team file lasts up to 30 days. While you keep your seat, make a new one before it ends and import it.

The Mac holds one of your 3 places. You can't remove it before the file ends. After that, the Mac keeps its place until you remove it.

The machine ID is derived from your Mac's hardware UUID. The UUID never leaves the Mac.

## Sign out

1. In **Settings > Account**, click **Sign Out…**.
2. To free this Mac's place, turn on **Also remove this Mac from the account**.
3. Click **Sign Out**.

This Mac runs Free until you sign in again, unless an activation file holds its plan. Machines that run keep running. Without the option, the Mac keeps its place on the account.

You can't turn the option on while an activation file holds this Mac.

In Terminal:

```sh
osmates account sign-out --remove-this-mac
```

## When the Mac is offline

A signed-in Mac checks your account once a day. If it can't, it keeps its plan until the day **Confirmed through** shows. That's at most 14 days after the last check.

To check now, click **Check Now** in **Settings > Account**.

In Terminal:

```sh
osmates account refresh
```

## What a signed-in Mac sends

| When | What it sends |
|---|---|
| When you sign in | What you type on the page, this Mac's name, and the app and macOS versions |
| After you sign in, and when one of them changes | The machine ID, this Mac's name, and the app and macOS versions |
| Once a day | Its sign-in tokens with a signed proof, the ID your account gave this Mac, and the app and macOS versions |

This Mac signs the proof with a key it made when you signed in. The proof carries the key's public half. The private half never leaves the Mac.

Each request carries your IP address, as any connection does. Nothing about your machines, what runs in them or how you use OSMates goes to your account.

A Mac that isn't signed in sends nothing to an account. An activation file needs no network.
