# Connect clients and other Macs

Connect an HTTP client to OSMates on this Mac, pair your Macs to use each other's machines, or use your machines from a phone's browser. All are off until you turn them on. For MCP clients on the web, see [Connect cloud MCP clients](cloud-clients.md).

## Serve MCP over HTTP

Use this for a script, test harness or agent that connects over HTTP instead of starting `osmates mcp`.

### Turn it on

1. Choose **OSMates > Settings…** and open **Remote**.
2. Under **This Mac**, turn on **Serve MCP over HTTP on this Mac**.

In Terminal:

```sh
osmates remote set local on
osmates remote status
```

MCP is served at `http://127.0.0.1:7330/mcp`. Only programs on this Mac can reach it, and they need a token. Other computers and your machines can't connect.

To close it and end every client session, run `osmates remote set local off`.

### Make a token

1. In **Settings > Remote**, under **Tokens**, click **New Token…**.
2. Name it for the client.
3. Under **Tools**, choose **Read Only**, **Operator** or **Full**. See [Pick a profile](agents.md#pick-a-profile).
4. Optionally set an expiry, then click **Make Token**.
5. Click **Copy Token** and save it in the client's settings.

The token is shown once. It starts with `osm_` and works only on this Mac.

In Terminal:

```sh
osmates remote token create my-script --profile operator
osmates remote token create ci --days 30
```

The default profile is Operator. Without `--days`, a token lasts until you revoke it. `--days` takes 1 to 365. Give each client its own token.

### Point a client at it

In a client that supports Streamable HTTP, enter:

| Setting | Value |
|---|---|
| URL | `http://127.0.0.1:7330/mcp` |
| Header | `Authorization: Bearer <token>` |

A client that takes a JSON configuration can use:

```json
{
  "mcpServers": {
    "osmates": {
      "type": "http",
      "url": "http://127.0.0.1:7330/mcp",
      "headers": { "Authorization": "Bearer <token>" }
    }
  }
}
```

The client gets the same [MCP tools](https://osmates.com/docs/mcp) as `osmates mcp`, limited by the token's profile. Before it uses a machine, you're asked on your Mac.

### Check or disconnect clients

```sh
osmates remote connections
osmates remote tokens
```

A session ends after 30 minutes without requests, when its token expires or is revoked, or when you turn Remote off. To disconnect a client now, revoke its token:

```sh
osmates remote token revoke my-script
```

## Pair your Macs

The Mac with the machines is the host. The other Mac connects to it, on the same network or through a VPN you run.

1. On the host, open **Settings… > Remote**. Under **This Network**, turn on **Let your other Macs connect**.
2. Under **Paired Macs**, click **Pair a Mac…**. The host waits five minutes.
3. On the other Mac, open **Settings > Remote** and click **Connect to a Mac…**.
4. Choose the host, or enter its name or address, then click **Connect**.
5. Type the six-digit code from the other Mac into the host's sheet and click **Pair**. You have five attempts.
6. On the other Mac, click **It Did** if the host names it as paired.

Allow local network access on both Macs when macOS asks. Without it, nearby Macs don't appear.

If the other Mac isn't listed, enter its name or address, such as `studio.local` or a VPN address like `100.64.0.2`.

Later connections don't need a code. If you close the sheet after clicking **Pair**, check **Paired Macs** on both Macs and [unpair](#unpair-a-mac) any you didn't intend.

### Pair from Terminal

This also works for a Mac without a screen. Both commands need an interactive terminal.

On the host:

```sh
osmates remote set network on
osmates remote pair
```

On the other Mac:

```sh
osmates remote pair --to studio.local
```

Enter the code at the host's prompt. `osmates remote devices` lists paired Macs and their keys.

## Use a paired Mac

Select the host under **Remote Macs** in the library sidebar. You see its machines, their states and any agents controlling them.

When an agent on the host asks you a question, it appears on every paired Mac that has OSMates open. Answer on whichever Mac you're using, including for a host without a screen.

To drive the host's machines from an agent, see [Drive another Mac's machines](agents.md#drive-another-macs-machines).

### Open a host's machine

1. Select the host under **Remote Macs**.
2. Select a running machine and click **Open**, or double-click it.
3. Click in the window to type in the machine.
4. Press Control-Option to release the keyboard.

Keys reach the machine by their place on the keyboard. Windows and Linux machines get **Mac Style** shortcuts, as in [Choose what Command does in the guest](window.md#choose-what-command-does-in-the-guest).

A Linux or macOS machine's view comes from inside the machine. It shows even when the machine's window on the host is closed.

### Let a macOS machine send its screen

A macOS machine's view needs one permission in the machine. Clones of the machine keep it.

1. On the host, open the machine's window.
2. In the machine, open **System Settings > Privacy & Security > Screen & System Audio Recording**.
3. Turn on **OSMates Agent**.

The view starts by itself once you allow it. macOS asks about the permission again from time to time. Answer in the machine's window on the host.

### Take control from an agent

While an agent drives the machine, its pointer shows in the window with its name.

A click, scroll or key in the window takes the machine from the agent. Click **Take Control** in the toolbar to do it without touching the machine.

Click **Resume Agent** to give the machine back. Click **End Agent Session** to end the agent's session instead. Both are also in the **Machine** menu while the window is in front.

### Undo an agent's session

Undo returns the machine's disks to where they were before the agent's session. Changes since then are lost, yours too. Copies on the host stay.

1. Take control from the agent.
2. Click **Undo Agent Session…** in the toolbar.
3. Read what the host saves first, then click **Undo Session**.

The host records it as your Mac's.

### Start, shut down or suspend a machine

Click **Shut Down** in the toolbar to ask the machine's system to shut down.

Click **Start** in the window to start a machine that's off. The view opens again once it runs. The host doesn't open the machine's window for it.

Choose **Machine > Suspend** to save the machine's memory on the host and turn it off. Click **Resume** to go on from there.

### Send keys your Mac keeps or lacks

1. Click **Keys** in the toolbar.
2. Choose a key, such as **Ctrl+Alt+Delete**.

The window offers the keys the machine's own window does, as in [Use a machine's window](window.md). They're also under **Machine > Send Keys**. Sending keys takes the machine from an agent that drives it.

### Sign in to a machine

For a macOS or Windows machine, click **Sign In** in the toolbar. The host types the password it keeps for the machine. The host records it as your Mac's.

### When the view pauses

When the machine can't send its screen, the window dims and says why and what to do. The view goes on by itself once the screen comes back.

If the window says the view ended, click **Open Again**. If the machine stopped, click **Start**. Input that can't reach the machine within 10 seconds ends the view, so it never lands late.

### See who views a machine on the host

When another Mac or a browser views a machine, the host shows it in two places:

- Under the toolbar of the machine's window, **Viewed from** and the device's name.
- In the menu bar extra, an eye beside the machine. Its submenu names the device.

## Keep a host reachable

The host must be awake and logged in. After a restart, log in before connecting.

A running machine with **Keep This Mac Awake While It Runs** on keeps the host awake. See [Keep a machine running while you're away](power.md#keep-a-machine-running-while-youre-away).

## Restore access to this Mac's key

The pairing key is in your login keychain. If macOS needs your permission to use it, for example after a build from source, network listening stops. **Settings > Remote** shows why.

1. Click **Allow…** in **Settings > Remote**.
2. Click **Always Allow** in the Keychain dialog.

In Terminal, run `osmates remote key allow`. Your Macs stay paired.

If the key is missing, choose **New Device Key…** or run `osmates remote key new`. Every Mac must pair with the new key again.

## Unpair a Mac

In **Settings > Remote**, click **Unpair…** beside the Mac. In Terminal:

```sh
osmates remote unpair studio
```

On the host, this ends the Mac's connections and agent sessions and revokes its agents' permissions. On the other Mac, the host leaves **Remote Macs**. Pair again to reconnect.

## Open this Mac from a browser in your tailnet

Open this Mac from a phone or another computer in your Tailscale tailnet. Sign in with a passkey, view and drive your machines, take them from agents, answer agents' questions and get them as notifications.

### Before you start

- Tailscale runs on this Mac and on the other device, both in the same tailnet.
- Your tailnet issues HTTPS certificates. Turn them on under **DNS** in Tailscale's admin console.

The certificate puts this Mac's tailnet name in public certificate logs.

### Turn on the tailnet browser

1. On this Mac, open **Settings… > Remote**.
2. Under **Tailnet Browser**, turn on **Let browsers in your tailnet sign in**.
3. Wait until **Status** says **Serving**. The address appears below it.

In Terminal:

```sh
osmates remote set tailnet on
osmates remote status
```

The address looks like `https://studio.tail1234.ts.net:7332`.

### Add a passkey

1. In **Settings > Remote**, click **Add a Passkey…**.
2. Scan the QR code with the phone's camera, or open the link on the other computer.
3. Name the passkey and tap **Add Passkey**.
4. Confirm with Face ID, Touch ID or the device's code.

The link works once, for 10 minutes. You're signed in when the passkey is added.

In Terminal, `osmates remote passkey add` prints the link.

### Sign in and answer questions

1. Open the address on the device.
2. Tap **Sign In with Passkey**.

You see your machines and any questions waiting. Tap **Answer** to allow or refuse. A session ends after 12 hours, or 30 minutes without use.

### View and drive a machine

1. Sign in on the device.
2. Tap **View** beside a running machine.
3. Tap or click in the view to use the machine.
4. Enter text in the box above the view and press Return to type it in the machine.
5. Press Return in the empty box to press Return in the machine.

On a computer, you can also click the view and type on the keyboard. Keys reach the machine by their place on the keyboard.

From a Mac, iPhone or iPad keyboard, Windows and Linux machines get **Mac Style** shortcuts, as in [Choose what Command does in the guest](window.md#choose-what-command-does-in-the-guest). From another keyboard, the Windows key is the machine's. A Control-click is a right-click in Mac Style.

When the machine can't send its screen, the view dims and says why and what to do. It goes on by itself once the screen comes back.

A machine can be viewed from 2 places at a time. Paired Macs and browsers count together. An open view keeps you signed in. It closes when you sign out, remove the passkey or reach the session's 12 hours.

### Take control in the browser

While an agent drives the machine, the line above the view names it. Its pointer shows in the view with its name.

A tap, click or key in the view takes the machine from the agent. The line then says the agent is paused.

- Tap **Take Control** to pause the agent without touching the machine.
- Tap **Resume Agent** to give the machine back.
- Choose **Machine > End Agent Session** to end the agent's session instead.

### Undo an agent's session in the browser

Undo returns the machine's disks to where they were before the agent's session. Changes since then are lost, yours too. Copies on this Mac stay.

1. In the view, choose **Machine > Undo Agent Session…**.
2. Read what this Mac saves first, then tap **Undo Session**.

### Start, shut down or sign in from the browser

1. Tap **Start** beside a machine that's off, or **Resume** for a suspended one. This Mac doesn't open the machine's window.
2. Tap **View** once it runs.
3. For a macOS or Windows machine, choose **Machine > Sign In**. This Mac types the password it keeps for the machine.

To ask the machine's system to shut down, choose **Machine > Shut Down**. **Machine > Suspend** saves its memory on this Mac and turns it off.

Your Mac or iPad keeps keys such as ⌘Tab and ⌘Space. To send one of those, a key your keyboard lacks or a combination such as **Ctrl+Alt+Delete**, choose it from **Keys**.

This Mac records each of these as the passkey's. From the browser, **Shut Down** never forces the machine off.

### Get notifications

1. On an iPhone or iPad, open the address in Safari and add it to the Home Screen. Open it from there.
2. Sign in, then tap **Turn On Notifications**.
3. Allow notifications when asked.

Each new question sends a notification. Tap it to answer. Notifications name the Mac and the machine, never what the guest shows.

### Remove a passkey

In **Settings > Remote**, click **Remove…** beside the passkey. In Terminal:

```sh
osmates remote devices
osmates remote unpair "My iPhone"
```

Its browsers are signed out and get no more notifications. A new tailnet name needs new passkeys.

## Use your machines from another device

Share your Mac's screen to see machine windows, or use ssh to run commands.

1. On the Mac running OSMates, open **System Settings > General > Sharing**.
2. Turn on **Screen Sharing**. Turn on **Remote Login** for ssh.
3. From another Mac, connect with Screen Sharing. From an iPhone, iPad or other computer, use a VNC app.
4. For commands, connect with `ssh` and run `osmates` there.

Screen Sharing shows your whole screen, machine windows included.

Your Mac must be awake and logged in. After a restart with FileVault on, it waits at the login screen. With Remote Login on, an Apple silicon Mac on macOS 26 or later can unlock FileVault over ssh. Then log in once through Screen Sharing.

## Limits

- MCP over HTTP can't open files on your Mac. Create machines from installation files, or import them, in the app or with `osmates mcp`.
- A macOS machine at its login window sends no picture. Click **Sign In** to log in.
- A Wayland desktop, such as GNOME, KDE or Omarchy, can't be viewed from another Mac or a browser, except on [OSMates' own engine](linux.md#run-a-server-on-osmates-own-engine). Use Xfce, or open the machine on the host.
- Another network reaches this Mac only through a VPN you run, such as your tailnet.
- An agent that runs in the cloud connects only through [Cloud Clients](cloud-clients.md).

## If it doesn't work

- [MCP client can't connect to localhost](known-issues.md#mcp-client-cant-connect-to-localhost)
- [Mac isn't found when pairing](known-issues.md#mac-isnt-found-when-pairing)
- [Paired Mac is unreachable while asleep](known-issues.md#paired-mac-is-unreachable-while-asleep)
- [Keychain asks for the pairing key again](known-issues.md#keychain-asks-for-the-pairing-key-again)
