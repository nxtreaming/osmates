# Remote

Remote serves OSMates' MCP tools over HTTP. Today that's on this Mac: an MCP client that speaks HTTP, such as an SDK in a script, a test harness or an agent you'd rather not start `osmates mcp` for, connects to `http://127.0.0.1:7330/mcp` with a token you make. It's free, and it's off until you turn it on.

## What's free, and what comes later

- Free, on this Mac: MCP over HTTP with a token you make. Nothing listens on another address, so your machines and other computers can't reach it.
- Free, later: pairing your own Macs on the same network, so one views and drives the other's machines and answers its questions, and an agent on one Mac drives the other's machines.
- Free, later: approving, viewing and driving from your iPhone's or iPad's browser over a VPN you run yourself, signed in with a passkey, with notifications.
- Remote, later, a subscription: an address that reaches your Mac from anywhere, through OSMates' relay, which can't read what passes. Cloud agents and other networks connect there with OAuth.

## Turn it on

In the app, choose OSMates > Settings, then Remote. Under On This Mac, turn on Serve MCP over HTTP on this Mac. From Terminal:

```sh
osmates remote set local on
osmates remote status
```

`osmates remote set local off` closes it again, and ends every client's session with what it held.

## Make a token

In Settings > Remote, click New Token…, name it after the client it's for, and pick the tools it gets: Read Only, Operator or Full, as [profiles](agents.md#pick-a-profile) do. From Terminal:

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

A client over HTTP gets the tools `osmates mcp` serves, with the token's profile. It's an agent like any other: OSMates asks you on your Mac before it uses a machine, it holds a machine while it drives, and Window > Agents and the activity show it by the token's name, with the name the client reports beside it.

- All of one token's requests that use MCP 2026-07-28 share one session, however the client connects, so two chats with the same token share the machine they drive and Undo Agent Session. Give each client its own token.
- A client of an earlier MCP version gets a session for each `initialize`.
- A session ends 30 minutes after its last request, when its token expires, when you revoke its token or when you turn Remote off.
- Over HTTP, OSMates doesn't open your Mac's files for a client: make a machine from installation media, or import one, in the app or through `osmates mcp`.

`osmates remote connections` lists the sessions there are now.

## What can reach it

Only programs on this Mac, at `127.0.0.1` or `localhost`. A web page in your browser can't use it: OSMates refuses any other host name and any other page's origin. A program that runs as you could connect, as it could run `osmates mcp`; without a token it gets nothing.

While a client sends requests, your Mac on power doesn't go to sleep on its own; it can once they stop. To keep an idle Mac awake for a client that hasn't come yet, let a running machine keep it awake ([When the Mac sleeps](app.md#when-the-mac-sleeps)).
