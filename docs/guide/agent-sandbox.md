# Give an agent a sandbox

Run work you don't trust, such as code an agent downloaded, in a temporary clone that is deleted when it stops.

Clone a machine with the `agent-sandbox` preset:

```sh
osmates vm clone dev scratch --preset agent-sandbox
osmates vm start scratch
```

An agent does the same with `vm_clone` and `preset` set to `agent-sandbox`. Sandboxes need [OSMates Pro](editions.md#what-pro-adds).

To start from the [template for agents](templates.md#the-template-for-agents), a small Debian machine without a desktop, leave out the source:

```sh
osmates vm clone scratch --preset agent-sandbox
```

To run a coding agent inside a machine, use [`osmates code`](code.md).

## What the sandbox does

- It's deleted when it stops.
- It has no shared folders and no shared clipboard.
- It records agent sessions.
- Windows and macOS sandboxes are muted.
- Its network access is never Open.
- A Windows or macOS guest keeps its screen on and unlocked while idle.

Nobody can share a folder or the clipboard with a sandbox or set its network access to Open, including you. An agent can only narrow its access.

## Network access

Access depends on the source machine:

- A source with Open access gives **Allowed Destinations Only**, with the package registry, GitHub and model API presets.
- A source with **Allowed Destinations Only** or **Blocked** keeps that mode and its rules. `host` rules and ranges that reach a private or local address are dropped, and `vm clone` lists them.

The filter is on from the first packet. On a shared network, the sandbox reaches no other machine unless a rule allows it.

To add a rule back:

```sh
osmates vm egress scratch --allow <rule>
```

For modes and rules, see [Limit what a machine reaches](egress.md#limit-what-a-machine-reaches).

## Keep the screen on

When the guest agent connects, the guest's sleep, screen saver and screen lock are turned off. Linux desktops in the library never lock or blank, so nothing changes there.

Run `osmates vm events scratch` to see whether the guest took the settings. If a setting didn't take, it's tried again at the next connection.

Windows may report no internet connection. Allowed destinations still work.

Two Windows cases need action:

- **The source had a machine inactivity limit.** Windows applies the change after a restart. Restart it from inside the guest. The sandbox keeps running.

  ```sh
  osmates vm exec scratch -- shutdown.exe /r /t 0
  ```

- **A Group Policy sets the screen saver or a display or sleep timeout.** OSMates doesn't override it. The event names the policy. Change it in the source machine.

## Run an MCP server in a sandbox

An MCP server that your client starts on your Mac runs as you. It can read your files, including SSH keys and tokens. Claude Code runs these servers [outside its sandbox, with your full access](https://code.claude.com/docs/en/sandboxing#what-runs-outside-the-sandbox).

Put a server you don't trust in a sandbox instead. There it runs as the machine's account and sees only the machine's files. It reaches only allowed destinations.

1. Make a Linux machine for the server and open a shell in it:

```sh
osmates vm create mcp-base --image debian-13
osmates vm start mcp-base --wait agent
osmates ssh mcp-base
```

2. Install the server as its instructions say, then run `exit`.
3. Stop the machine, then clone and start a sandbox:

```sh
osmates vm stop mcp-base
osmates vm clone mcp-base mcp --preset agent-sandbox
osmates vm start mcp --wait agent
```

Start `mcp` before your client. When it stops, it's deleted with everything the server wrote. Clone it again for your next session.

The sandbox reaches package registries, GitHub and model APIs. If the server needs another host, allow it:

```sh
osmates vm egress mcp --allow api.example.com
```

To keep a rule for every sandbox, set it on `mcp-base` before you clone. A source with its own rules passes on only those, so add the presets too:

```sh
osmates vm egress mcp-base --mode allowlist --allow preset:packages --allow preset:github --allow preset:models --allow api.example.com
```

## Register the server with your client

Your client starts the server with `ssh mcp.osmates -- <command>`. This needs [ssh by Name](ssh.md#reach-machines-by-name). Replace `<command>` with the command that starts the server, and `<server>` with a name for it.

### Claude Code

```sh
claude mcp add --transport stdio --scope user <server> -- ssh mcp.osmates -- <command>
```

The first `--` ends Claude Code's options. The second ends ssh's. With `--scope user`, the server is available in all your projects.

Or add the server to `.mcp.json` at your project's root, which shares it with everyone on the project:

```json
{
  "mcpServers": {
    "<server>": {
      "type": "stdio",
      "command": "ssh",
      "args": ["mcp.osmates", "--", "<command>"]
    }
  }
}
```

[Claude Code's MCP documentation](https://code.claude.com/docs/en/mcp) lists the other scopes and settings.

### Codex

```sh
codex mcp add <server> -- ssh mcp.osmates -- <command>
```

Or add the server to `~/.codex/config.toml`:

```toml
[mcp_servers.<server>]
command = "ssh"
args = ["mcp.osmates", "--", "<command>"]
```

[Codex's MCP documentation](https://learn.chatgpt.com/docs/extend/mcp) lists the other settings.
