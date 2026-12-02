# Sign in to your account

Sign in to use your Pro or Team plan on this Mac.

Your plan is on your TablePro Account, at account.tablepro.app, the account TablePro uses too. A build from source can't sign in.

![The Account pane of a Pro Mac, with the signed-in address, this Mac as 2 of 3, and Pro's updates through November 2027](../images/account-settings.png)

## Sign in

1. Choose **OSMates > Settings**, then click **Account**.
2. Click **Sign In**.
3. Sign in on the page that opens.

To sign in from Terminal:

```sh
osmates account sign-in
```

Over SSH, or with `--device`, it prints a page and a code to enter on any device within 10 minutes.

Over SSH, the login keychain must be unlocked. If nobody is logged in at the Mac, log in there once, or [activate it without internet](#activate-a-mac-without-internet).

## Free a place for another Mac

Pro runs on 3 Macs for each person, and Team on 3 Macs for each seat. Two users of one Mac on the same account share a place. When all 3 are taken, another Mac runs Free.

1. Choose **OSMates > Settings**, click **Account**, then click **Macs**.
2. Click **Remove** next to the Mac you no longer use, then click **Remove** again.

The removed Mac runs Free after its next check of your account.

In Terminal, replace `<mac>` with a name from the list:

```sh
osmates account macs
osmates account remove-mac <mac>
```

## Activate a Mac without internet

1. Choose **OSMates > Settings**, click **Account**, then click **Activate Without Internet**.
2. Click **Copy** next to the machine ID.
3. On a device with internet, sign in at account.tablepro.app.
4. Choose **Devices > Create offline file**, paste the ID, and download the file.
5. Bring the file to the Mac, click **Import Activation File**, and choose it.

A Pro file lasts up to a year, and a Team file up to 30 days. Until it ends, the Mac holds one of your 3 places. The machine ID comes from the Mac's hardware UUID, which never leaves the Mac.

In Terminal, `osmates account machine-id` prints the ID and `osmates account import <file>` imports the file.

## Sign out

1. Choose **OSMates > Settings**, click **Account**, then click **Sign Out**.
2. To free this Mac's place too, turn on **Also remove this Mac from the account**.
3. Click **Sign Out**.

This Mac runs Free until you sign in again, unless an activation file holds its plan. While a file holds it, the switch in step 2 is dimmed.

In Terminal:

```sh
osmates account sign-out --remove-this-mac
```

## If the Mac is offline

A signed-in Mac checks your account once a day. Offline, it keeps its plan until the date next to Confirmed through, at most 14 days after the last check.

To check now, choose **OSMates > Settings**, click **Account**, then click **Check Now**. In Terminal, run `osmates account refresh`.

## What a signed-in Mac sends

| When | What it sends |
|---|---|
| When you sign in | What you type on the page, this Mac's name, and the app and macOS versions |
| After sign-in, and when one of them changes | The machine ID, this Mac's name, and the app and macOS versions |
| Once a day | Its sign-in tokens with a signed proof, the ID your account gave this Mac, and the app and macOS versions |

The proof is signed with a key this Mac made at sign-in, whose private half never leaves the Mac.

Each request carries your IP address, as any connection does. Nothing about your machines or how you use OSMates goes to your account. An activation file needs no network.
