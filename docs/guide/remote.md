# Remote

Remote serves OSMates' MCP tools over HTTP on this Mac, and lets your Macs reach each other's machines. An MCP client that speaks HTTP, such as an SDK in a script, a test harness or an agent you'd rather not start `osmates mcp` for, connects to `http://127.0.0.1:7330/mcp` with a token you make. Macs you pair on the same network, or through a VPN you run yourself, see each other's machines and answer each other's questions, and an agent on one drives the other's machines. All of it is free, and off until you turn it on.

## What's free, and what comes later

- On this Mac: MCP over HTTP with a token you make. Nothing listens on another address, so your machines and other computers can't reach it.
- This Network: your own Macs, paired on the same network or through your own VPN. One lists the other's machines and answers its questions, and an agent on one Mac drives the other's machines with `osmates mcp --mac`.
- Later: viewing and driving a paired Mac's machines in a window of their own; approving, viewing and driving from your iPhone's or iPad's browser over a VPN you run yourself, signed in with a passkey, with notifications.
- Later: an address that reaches your Mac from anywhere, through OSMates' relay, which can't read what passes. Cloud agents and other networks connect there with OAuth.

## Turn it on

In the app, choose OSMates > Settings…, then Remote. Under This Mac, turn on Serve MCP over HTTP on this Mac. The URL is there, with Copy. From Terminal:

```sh
osmates remote set local on
osmates remote status
```

`osmates remote set local off` closes it again, and ends every client's session with what it held.

## Make a token

In Settings > Remote, under Tokens, click New Token…, name it after the client it's for, pick the tools it gets, Read Only, Operator or Full, as [profiles](agents.md#pick-a-profile) do, and when it expires, then Make Token. Copy Token and Copy Header copy it. From Terminal:

```sh
osmates remote token create my-script --profile operator
osmates remote token create ci --days 30
```

The token is shown once, as `osm_` and 52 letters and digits. OSMates keeps only a hash of it and can't show it again; copy it into the client's settings then. A token works on this Mac only, and lasts until you revoke it unless you gave it a number of days.

```sh
osmates remote tokens
osmates remote token revoke my-script
```

Revoking a token ends its clients' sessions at once. A client then needs a new token.

## Point a client at it

Give the client the URL and the token as a bearer header:

- URL: `http://127.0.0.1:7330/mcp`
- Header: `Authorization: Bearer <token>`

Claude Code:

```sh
claude mcp add --transport http osmates http://127.0.0.1:7330/mcp --header "Authorization: Bearer <token>"
```

A client that takes a JSON file of servers:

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

An SDK's Streamable HTTP client takes the same URL and header. OSMates speaks MCP 2026-07-28 and 2025-03-26 to 2025-11-25 over HTTP.

## What a client gets

A client over HTTP gets the tools `osmates mcp` serves, with the token's profile. It's an agent like any other: OSMates asks you on your Mac before it uses a machine, it holds a machine while it drives, and Permissions and Activity in the library show it by the token's name, with the name the client reports beside it.

- All of one token's requests that use MCP 2026-07-28 share one session, however the client connects, so two chats with the same token share the machine they drive and Undo Agent Session. Give each client its own token.
- A client of an earlier MCP version gets a session for each `initialize`.
- A session ends 30 minutes after its last request, when its token expires, when you revoke its token or when you turn Remote off.
- Over HTTP, OSMates doesn't open your Mac's files for a client: make a machine from installation media, or import one, in the app or through `osmates mcp`.

`osmates remote connections` lists the sessions there are now.

## What can reach it

Only programs on this Mac, at `127.0.0.1` or `localhost`. A web page in your browser can't use it: OSMates refuses any other host name and any other page's origin. A program that runs as you could connect, as it could run `osmates mcp`; without a token it gets nothing.

While a client sends requests, your Mac on power doesn't go to sleep on its own; it can once they stop. To keep an idle Mac awake for a client that hasn't come yet, let a running machine keep it awake ([When the Mac sleeps](app.md#when-the-mac-sleeps)).

## Pair your Macs

Pairing lets two of your Macs reach each other. The Mac with the machines is the host; the other one connects to it.

1. On the host, choose OSMates > Settings…, then Remote. Under This Network, turn on Let your other Macs connect, then under Paired Macs click Pair a Mac…. The host waits 5 minutes for a Mac.
2. On the other Mac, open Settings > Remote too, and under Paired Macs click Connect to a Mac…. Pick the host from the Macs nearby, or type its name or address: a name such as `studio.local`, an address on your network, or one your VPN gives it, such as `100.64.0.2` or `[fd7a:115c:a1e0::2]`. Click Connect.
3. The other Mac shows six digits. Type them on the host, in the sheet Pair a Mac… opened, and click Pair. A wrong code gives you 5 tries.
4. The host says it paired with the other Mac by its name. On the other Mac, click It Did if it said so, or It Didn't.

Closing either sheet ends the pairing, and the sheet ignores an answer that comes after it closed. Closing can't take back a code the host already took: if you clicked Pair before you closed the sheet, the host may keep the other Mac. Check Paired Macs on both Macs, and [unpair](#unpair-a-mac) a Mac you didn't mean to keep.

Each Mac now keeps the other's key: they connect again without a code, and a Mac with another key can't take their place. Both Macs show the first digits of each key, in Settings > Remote and beside the code, if you want to compare them.

From Terminal, which a Mac without a screen needs:

```sh
osmates remote set network on
osmates remote pair
```

on the host, which waits for the other Mac and asks you for its code, and on the other Mac:

```sh
osmates remote pair --to studio.local
```

which shows the code to type on the host, then asks you to confirm that the host said it paired. `osmates remote devices` lists the Macs that may connect to this one and those this one reaches, with their keys.

The first time a Mac looks for others or connects to one on your network, macOS asks whether OSMates may find and connect to devices on your local network. Allow it on both Macs. Without it, Connect to a Mac… lists nothing, and only an address your VPN routes still connects.

## Use a paired Mac

On the other Mac, the library's sidebar lists Remote Macs: each host, with how many machines it has, or that it can't be reached now. Select one to see its machines with their state and the agent that drives one; when it can't be reached, it says so and shows what it last sent. They're read only here; open and drive them on the host.

When an agent on the host asks you something, the question comes to every paired Mac that has OSMates open, in its Agent Question window, which says it's on the host, and as a notification. The library's Permissions lists it under Waiting for You after that Mac's own questions, and the [menu bar](app.md#use-the-menu-bar) counts it. Click the notification to open the window at the question, even with the library closed, or choose Don't Allow there. Answer it on whichever Mac you're at; the host records the answer by that Mac. This is how a host without a screen gets its answers. A question the host no longer has, as after a long time apart or the host's restart, goes once the two Macs connect again.

## Drive another Mac's machines from an agent

An agent on one Mac drives a paired Mac's machines with `osmates mcp --mac`, as it drives this Mac's with `osmates mcp`:

```sh
osmates mcp install claude-code --mac studio
```

registers `osmates mcp --mac studio` beside the local server, under the name `osmates-studio`. Each time the agent starts it, the command is an agent session on the host: the host asks you before the agent uses a machine, holds the machine while it drives, and lists the session in its library's Activity as the agent's name on this Mac. `--profile` picks the tools as it does for `osmates mcp`, and the host's profile for that agent bounds it. [AI agents](agents.md#drive-another-macs-machines) has more.

If the connection drops, the session waits 2 minutes on the host and the command takes it back, with the machine it held. When the agent quits, its session ends.

## Unpair a Mac

In Settings > Remote, under Paired Macs, click Unpair… beside the Mac, or:

```sh
osmates remote unpair studio
```

Unpairing a Mac on the host ends its connections and its agents' sessions there at once, with the machines they held, and takes back what you allowed its agents. Unpairing on the other Mac takes the host out of Remote Macs. Pair again to connect.

## What can reach This Network

While This Network is on, OSMates listens on port 7331 of every network your Mac is on, and announces itself on your local network as `_osmates._tcp`, under the name your Mac already shows there. Only Macs you paired get past the encrypted handshake, and only while Pair a Mac… is open does a new Mac get as far as showing a code.

Your machines can't reach it: OSMates closes a connection from a machine's network before anything is sent back, whatever address the machine tries. A VPN you run yourself still reaches it, so a paired Mac away from home connects through it.

The host has to be on, awake and logged in, with OSMates' background service running: a Mac that's asleep, at the login window after a restart, or that you logged out of can't be reached. To keep it from sleeping while nobody uses it, let a running machine keep it awake ([When the Mac sleeps](app.md#when-the-mac-sleeps)). The key each Mac uses is in your login keychain; a login keychain that locks stops This Network until you unlock it.

OSMates never waits on a keychain question in the background. When the keychain wants your permission before OSMates uses this Mac's key, as after a build from source, This Network stops listening, this Mac's connections to the Macs it reaches fail, and Settings > Remote says so, with This Network on or off: click Allow…, then Always Allow in the keychain's dialog, and the same key serves again, so your other Macs stay paired. `osmates remote key allow` does the same from Terminal. If the key is gone, or you clicked Deny, New Device Key… makes a new key (`osmates remote key new`); every paired Mac then pairs again, since each knows this Mac by its key.
