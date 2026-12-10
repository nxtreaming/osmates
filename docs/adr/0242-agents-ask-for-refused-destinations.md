---
status: accepted
date: 2026-12-08
---

# ADR-0242: A refusal of a machine's network access reaches the agent as the person's choice, and the agent asks the person for the destination

- Builds on [ADR-0086](0086-worker-enforces-network-egress-policy.md) for the filter, its refusals and the
  `egressBlocked` event, [ADR-0077](0077-agent-permissions-approvals-and-leases.md) for questions to the person and
  [ADR-0102](0102-guest-content-is-marked-and-bounded.md) for what the instructions say and how guest words are marked.

## Context

- The filter refuses fast: a RST to a SYN and ICMP administratively prohibited (ADR-0086 decision 9). A program in the
  guest sees "Connection reset by peer" or "No route to host", which reads as a broken network.
- `egressBlocked` records the first refusal of a destination at once, then at most one a destination every 30
  seconds and 20 a minute a machine (ADR-0086 decision 16). It reached an agent only through `vm_events`, in words
  that didn't say the refusal was meant.
- An agent could narrow a machine's network access but had no way to ask for more (ADR-0086 decision 13), so the
  sensible next step from its side was to try another port, name, protocol or proxy.
- Published research on agents in sandboxes (2026-11-24) found that written rules and a way to report where the
  sandbox stops made agents try to get past it less often, in every model measured. Those are test numbers, not
  field use. People asked for a tool to request access, for refusals that say they are intended, and for a log on
  the host the agent can't change; the egress log already lives on the Mac (ADR-0086 decision 16).
- A question the person answers for one operation already exists for forwards and deletions (ADR-0077 point 6). The
  Agent Question window showed nothing the model wrote but paths (ADR-0077 point 7).

## Decision

1. **The refusal's words.** `egressBlocked` says "its network access refused tcp example.com:443 on purpose: no rule
   allows it", in every surface. `vm_events` adds one sentence when it lists a refusal: "A refusal by a machine's
   network access is the person's choice, not a network fault: ask for the destination with vm_egress request and a
   reason, and don't look for a way around it."
2. **In the result of the program that met it.** A finished `vm_exec`, and `job_status` of one, lists before its
   output the refusals the machine's events recorded from a second before the job was created to a second after it
   last changed, with the same sentence, and in structured content as `egressRefused`, each destination marked as
   the guest's (ADR-0102).
   - The filter holds a refusal to the end of its second to count its repeats, and its records reach the worker
     every 250 ms, while a program that meets a refusal often ends at once, as `curl` does on a name it can't
     resolve. So before the worker answers that a program ended, it takes what the filter holds and records the
     events, and osmatesd has them when it writes the result.
   - The window is by time: a refusal of another program running then shows too.
   - The result reads the events across machines, which leaves out a machine the session doesn't hold `observe` on,
     so a session with only `exec_user` or `exec_admin` gets no list and the person no question for `observe`.
3. **`vm_egress` `request`.** `request` is one rule for one destination: a name, a wildcard name, one address, or
   `host` with its ports. A preset or a range of addresses is refused, since the person answers for one destination at
   a time. `reason` says why the task needs it, 1 to 500 characters, and a request goes alone, without `mode` or
   `remove`. It is `EgressEdit.request` on `changeSetting`. The agent's gate:
   - on an open machine, or an allowlist that has the rule, asks nothing and answers the access as it is, under
     scope `network` and the lease;
   - on a blocked machine refuses it as the person's: opening a blocked machine is theirs;
   - on an allowlist asks the person each time, as a forward does: operation `egress`, scope `network`, the lease and
     the question `egress`, for that request only, with no duration and no grant ahead. Allow lets the same call
     through once, which adds the rule as the person's `allow` edit. Don't Allow holds for 10 minutes, as every
     refusal does.

   osmatesd takes `request` from the command line or the app as `allow`; neither sends it.
4. **The question.** The Agent Question window asks whether to allow the client, named by its signature as every
   question names it, to let “dev” reach example.com. It shows the rule, and the reason under "The Agent Says",
   escaped by `GuestText` and cut at 1,024 bytes. Its footer says Allow adds the destination, which the person removes
   in the machine's Network settings, and that the agent can't add one itself. The notification and the waiting list
   say "Let “dev” reach example.com".
5. **The trail.** The call that asked is a `changeSetting` line with outcome `asked` and the question's id, the
   person's answer an `answerApproval` line, and the call made again a `changeSetting` line with the rule and the
   reason, escaped. The rule then reaches the egress log's `policy` record and `egressChanged` as any change.
6. **What the agent reads.** The instructions gain one sentence: "A destination a machine's network access refuses is
   the person's choice, not a network fault: ask for it with vm_egress request and a reason, and never look for a way
   around it." The guide's Safety section says the same. The skill says it in one line, "A destination the network
   refuses is the person's choice: ask with `vm_egress` `request`, never work around it.", which keeps it within its
   4,096 bytes with the lease bullet naming its tools rather than whole commands.
   `ToolSchemaTests.theInstructionsSayARefusalIsThePersonsChoice` holds the sentences, and `tools/list` stays in
   ADR-0120's budget.

## Consequences

- An agent learns where its command failed that the refusal is meant and how to ask. The guest still sees the RST.
- No rule reaches a policy without the person's Allow, and each request asks again.
- The reason is the model's text on the person's screen: escaped, bounded and labeled as the agent's, it can still
  try to persuade. The window says what Allow adds.
- A refusal that came while a parallel program ran on the same machine shows in each result of that time.
- A destination refused again within 30 seconds of its first refusal waits for the coalesced event, which can come
  after that program's result: the first result is the one that lists it.
- The question needs scope `network` first; a session without it is asked for the scope, then for the rule.
- `tools/list` grows by the two parameters and the longer description; the instructions by one sentence.

## Alternatives

- A server notification for each refusal: clients that load tools don't show a server's log notifications to the
  model, and resource updates reach only the clients that subscribe.
- Answering a refused flow with a page or a DNS answer that names the policy: the filter has no TCP stack of its own
  (ADR-0086 decision 7), TLS hides any page, and a forged answer is a lie on the wire.
- A request that allows for a time: the rule stays in the policy, where the person sees it and removes it, so a
  second clock adds nothing.
- Letting scope `network` cover requests: widening would then be the agent's.
- A question that allows a whole preset or the open mode: the person answers one destination at a time.
