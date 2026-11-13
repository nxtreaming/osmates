# Work with your agent in OSMates

Chat with the coding agent you already use, such as Claude Code or Codex, in an OSMates window. It drives your machines with the permissions you give it.

## Before you start

- Install an agent that speaks the Agent Client Protocol (ACP). Claude Code needs its adapter, `claude-agent-acp`. Codex needs `codex-acp`. Gemini CLI, goose and OpenCode speak it themselves.
- Sign in to the agent in Terminal, the way its own guide says. OSMates doesn't install or sign in agents, and never sees their keys.

## Start your agent

1. Choose **Window > Agent**. For one machine, choose **Machine > Ask Your Agent** in the library or in the machine's window.
2. Choose your agent under **Agent**.
3. Choose its tools under **Tools**.
4. Click **Choose Folder…** and pick the folder the agent works in.
5. Click **Start**.
6. Type a request and press ⌘Return.

The agent runs as you, in that folder. It gets OSMates' tools with the profile you chose, as in [Pick a profile](agents.md#pick-a-profile). In a machine's Agent window, each conversation's first request names that machine.

If your agent isn't listed, click **Choose Program…** and select it. OSMates looks for agents on your PATH and in the folders their installers use.

## Watch what it does

The window shows the agent's messages, its plan and each tool call with its status. Click a tool call to see its input, the paths it touches and its output.

A change the agent proposes to a file shows as lines marked `-` and `+`. You can read it, not edit it.

Links in the agent's messages don't open.

## Answer its questions

The agent asks before some of its own steps, such as running a command.

1. Read what it wants to do and the paths it names.
2. Click **Allow Once**, **Always Allow** or **Don't Allow**.

Escape doesn't allow. The agent decides what **Always Allow** covers, and the sheet shows its words for it.

What the agent does to a machine also needs your permission in OSMates, as for [any agent](agent-access.md).

## Stop the agent

Click **Stop** or press ⌘. (Command-period).

The agent ends its current request. Its open questions close, and unfinished tool calls show **Cancelled**. The conversation stays, so you can send another request.

Click **Quit Agent** in the toolbar to end the agent's process. Closing the window does the same.

## Open an earlier conversation

1. Click **Conversations** in the toolbar.
2. Choose a conversation under **Earlier Conversations**, or choose **New Conversation**.

The list shows the agent's conversations in the window's folder. Agents that don't keep conversations show none.

## Limits

- Only agents that speak ACP version 1 work.
- Requests are text. You can't attach images or files.
- The agent's terminal output stays in the agent. The window shows only that a command ran.
- An agent that needs a sign-in shows "isn't signed in". Sign in in Terminal, then click **Start** again.
