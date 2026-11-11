---
status: proposed
date: 2026-11-11
---

# ADR-0182: Programs outside OSMates drive it through its command line: agents with `osmates agent call`, the person's tools with `--json` commands

- Builds on [ADR-0130](0130-api-versioning-and-published-json-schemas.md) for the API promise,
  [ADR-0143](0143-agent-commands-share-mcp-sessions.md) for `osmates agent` and its sessions and
  [ADR-0077](0077-agent-permissions-approvals-and-leases.md) for questions, grants and leases.

## Context

- The SDKs in `sdk/python` and `sdk/typescript`, their computer-use drivers, the OSWorld and Harbor adapters, the
  Hermes Agent terminal backend in `integrations/hermes` and the Vagrant provider in `integrations/vagrant` are programs
  outside OSMates that drive its machines.
- The documented ways in are commands with `--json`, whose output, exit statuses, error objects and schemas are the
  API (ADR-0130); `osmates mcp` over stdio; MCP over HTTP through `osmates-remoted` with a token the person makes
  (ADR-0150); and `osmates agent` for an agent's shell (ADR-0143). XPC and the library's files are private.
- Ordinary commands act for the person: no profile, no grant, no question and no agent session in the trail.
  `osmates mcp` and `osmates agent` act for an agent: the profile, grants, questions, the lease, the session's
  snapshot, recordings and Take Control apply.
- A model's computer-use actions and a coding agent's terminal commands are the agent's. `vagrant up` is the person's,
  typed in their project.
- An MCP client needs the protocol's library in each language, a child that lives across calls and its own
  initialization. `osmates agent call <tool> <arguments> --json` runs any tool in one process a call, prints its
  structured content, and its session is the program above it (ADR-0143 point 6).
- The vendor SDKs call back before a computer-use action: `confirm` of Anthropic's computer toolset (`anthropic` 2.8.0,
  `@anthropic-ai/sdk` 1.8.0) and `before_action` or `beforeAction` of OpenAI's `ComputerToolset` (`openai` 3.49.0 for
  Python, 7.55.0 for Node).

## Decision

1. **Two contracts.** A program that acts for an agent or a model runs `osmates agent call <tool> - --json`, with the
   tool's arguments as one JSON object on standard input. A program that acts for the person, as the Vagrant provider
   does, runs the person's commands with `--json`. Neither speaks XPC, reads the library's files or parses text
   printed without `--json`.
2. **What they read.** Standard output is the result: the tool's structured content, or the command's `--json` output.
   A failure's error object is the last line of standard error, and its `code` maps to an error class of the SDK.
   Exit statuses are [the guide's](../guide/api.md#read-the-exit-status): 64 a wrong command line, 65 wrong input, 75
   try again, 1 failed, 128 and above a signal. An `image: <path>` line on standard error names a result's image,
   which the SDK reads and deletes.
3. **Sessions and questions.** A program's calls share the session of its own process, the first above `osmates`
   that is neither part of macOS nor a login shell. The person allows it in the question window. No SDK or
   integration answers a question, takes control back or runs `osmates agents allow`. While a question waits
   (`approvalPending`), the SDK sends the same call again, for up to 10 minutes.
4. **Computer use.** The drivers take screenshots at a fixed size, 1280 pixels on the long edge by default, send the
   model's actions through `input_actions` with the vendor's names and the screenshot's `frame_id`, and text through
   `type_text`. The vendor's hook is OSMates' approval. In Python, `HostApproval` takes the machine's lease with
   `control_acquire` before the first change, waits while the person has the machine, and lets the action reach
   OSMates, which asks, when the agent may change nothing yet. In TypeScript, the hook sends the action, so OSMates
   asks; the driver then returns what OSMates did. A refusal gives the model a fixed phrase, never an error message
   that can quote the guest.
5. **Long work and cancellation.** `exec` without a time limit runs as a job and follows it with `job_status` and
   `job_output`. A timeout or an abort sends `osmates` SIGINT, so held keys go up (ADR-0143 point 2), and cancels a
   job the call follows.
6. **Throwaway clones.** A clone made for one task has `bind_to_session`, so it stops when the program's session ends,
   even when the program is killed. The Hermes backend's clones are also `ephemeral`, so that stop deletes them. The
   program deletes the clone at the task's end, after a failure and on cancellation. Vagrant's machines are the
   person's and stay until `vagrant destroy`.
7. **Versions and dependencies.** Each SDK's core uses only its language's standard library: Python 3.9, Node 22.18.
   The vendor parts are optional extras or peer dependencies pinned to the release whose source they were built
   against. The Hermes backend implements Hermes Agent 0.23.1's terminal environment provider on the Python SDK, and
   needs Python 3.11. The Vagrant provider needs Vagrant 2.4 and uses its plugin API.
8. **Where they live and how they are tested.** `sdk/<language>` and `integrations/<tool>` each hold one package with
   its README, examples and tests. The tests run against a fake transport or a fake `osmates`, with no machine.
   `make test` runs the Python suite; the TypeScript, Vagrant and Hermes suites run with their own tools, as each
   README says.

## Consequences

- The SDKs follow the API promise and change with it before 1.0: a schema change reaches them through the published
  schemas, not a private contract.
- An unsigned Python or Node gets at most 24 hours of access, and one OSMates can't identify gets its session only. A
  long unattended job needs `osmates agents allow` ahead, which only the person runs.
- Each call costs a process launch and an XPC connection.
- The SDKs drive only the Mac they run on: `osmates agent` has no `--mac`.
- A vendor SDK's new release needs a new pin and a check of its extension point.

## Alternatives

- **An MCP client over stdio in each SDK.** It needs the MCP library in each language for the core, a child kept for
  the program's life and a client name the program reports. The tools and permissions would be the same.
- **MCP over HTTP.** It needs Local turned on and a token the person makes and the program keeps, for no change in
  what the program may do.
- **The person's commands for everything.** A model's actions would skip profiles, questions, the lease and the
  agent session in the trail.
- **XPC or the library's files.** They are private, change with each build and skip the agent gate.

Tests: `sdk/python/tests` (`test_transport.py`, `test_approval.py`, `test_anthropic.py`, `test_openai.py`),
`sdk/typescript/test`, `integrations/vagrant/test`, `integrations/hermes/tests`.
