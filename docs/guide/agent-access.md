# Control what an agent can do

Answer an agent's questions, give it access in advance, and change or revoke what it has. Access is per program and per machine.

## Allow an agent

When an agent first asks to use a machine, a question window opens.

1. Read the program name and what it wants to do.
2. Click **Allow** or **Don't Allow**.

Escape also refuses. Return does neither.

If you close the window, answer later: select **Permissions** in the library, select the question under **Waiting for You** and click **Answer…**.

When you're in another app, the Dock icon bounces once and a notification appears. Click it to open the question.

Some actions ask every time:

- Copies between your Mac and a machine, unless you allowed that folder.
- An installation file or disk image from an agent.
- A machine folder or disk read by `vm_import`.
- A new forwarded port on your Mac.
- Deleting a machine the agent didn't create.

### Unattended agents

An agent run with `claude -p` or `codex exec` can't show the question, so the call fails. When a saved permission would fix it, the error includes an `osmates agents allow` command. Run it yourself, or answer in the app while the agent is still running.

## Give access before the agent asks

1. Select **Permissions** in the library.
2. Click **Allow an Agent…**.
3. Choose a program under **Agent**.
4. Choose a machine, what the agent may do and for how long.
5. Click **Allow**.

**Agent** lists programs that have asked before. For another program, choose **Choose Program…** and select the program or its app.

In Terminal:

```sh
osmates agents list
osmates agents allow ~/.local/bin/claude --vm dev --scope observe,input --for 24h
```

In Terminal, use the program's executable path for one that hasn't asked yet.

How long access lasts depends on the program:

- A program signed by Apple or a developer team can have permanent access.
- Any other program gets at most 24 hours.
- A program OSMates can't identify gets access for its current session only.

## Change or revoke access

**Permissions** has one row per program and machine. It shows what the program may do and when access ends.

1. Find the row. Search matches agent, developer and machine names.
2. Click **Edit…** to change access, or **Revoke** to remove it.

To remove everything, Control-click a row and choose **Revoke Everything for** the agent. In the same menu, **Allow on Another Machine…** copies access to a second machine.

In **Edit…**, clearing every checkbox revokes the permissions. The duration you choose applies to the permissions you select now.

In Terminal:

```sh
osmates agents allow ~/.local/bin/claude --vm dev --scope observe --for always --replace
osmates agents revoke claude-code --vm dev
```

`--replace` swaps all access on that machine for what you give. Revoking `host_transfer`, the permission to copy between your Mac and a machine, also removes its folder exceptions.

## Access to machines an agent made

An agent can use a machine it created without asking again. Copies with your Mac, forwarded ports and USB devices still ask.

A clone gets the same access as the original.

You can't edit this access directly. To end it, revoke the right to create machines, or revoke access to the original. In **Permissions**, choose **Show Permissions** of the original machine to find the source.

For a program inside a machine, see [Let programs in a machine save and restore it](snapshots.md#let-programs-in-a-machine-save-and-restore-it).

## Limit every session of an agent

An access limit caps one agent program on every machine and in every session.

1. Select **Permissions** in the library.
2. Select one of the program's rows.
3. Click **Inspector** (⌃⌘I) in the toolbar.
4. Choose a profile under **Access Limit**.

In Terminal:

```sh
osmates agents profile ~/.local/bin/claude operator
```

The limit applies from the next call. A program has no limit, which means Full, until you set one. `osmates agent` uses this limit. An MCP session uses the narrower of this limit and its [connection profile](agents.md#pick-a-profile).

`osmates agents list` shows the limit too. In **Permissions**, a limited program says **Limited by** and the profile name. Programs in a machine and programs OSMates can't identify have no limit to set.
