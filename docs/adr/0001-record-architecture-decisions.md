---
status: accepted
date: 2026-10-06
---

# ADR-0001: Record architecture decisions

## Context

OSMates is built over many months, by one developer at first, with AI agents writing part of the code.
Decisions such as "public APIs only" or "one process per VM" are easy to erode when their reasons are not
written down next to the code.

## Decision

Record every decision that changes the process model, module boundaries, platform requirements or
project conventions as an Architecture Decision Record in `docs/adr`, numbered in order, using the format
described by Michael Nygard: context, decision, consequences. A superseded ADR is kept and marked as such.

## Consequences

Reviewers and agents can check a change against a short list of written decisions. Changing a decision
costs one more file, which is intended.
