---
status: accepted
date: 2026-11-13
---

# ADR-0201: The creator's setup assistant drafts a machine with Apple's on-device model, and only the person creates it

- Builds on [ADR-0047](0047-library-window-and-machine-creator.md) for the creator and its form,
  [ADR-0079](0079-snapshots-and-machine-settings.md) for the limits a request is checked against,
  [ADR-0086](0086-worker-enforces-network-egress-policy.md) for network access,
  [ADR-0043](0043-shared-folders.md) for shares, [ADR-0157](0157-accelerated-linux-graphics.md) for 3D,
  [ADR-0164](0164-free-pro-and-team-editions.md) for editions and [ADR-0187](0187-linux-on-the-engine.md) for
  engines. It sits beside [ADR-0200](0200-the-persons-own-agent-over-acp.md): that agent is the person's own and
  drives machines; this model only fills a form.

## Context

- The creator asks a person to know which image, engine and resources fit what they want. Most people can say it in
  a sentence: "a Windows machine to test my installer", "a Linux box with 3D for a game engine".
- macOS 27 has Apple's Foundation Models framework. Its `SystemLanguageModel` is the on-device model behind Apple
  Intelligence; it works offline, with a context of about 4,000 tokens
  (developer.apple.com/documentation/foundationmodels/systemlanguagemodel,
  /adding-server-side-intelligence-with-private-cloud-compute). The framework also has
  `PrivateCloudComputeLanguageModel`, which needs a network.
- Availability: `SystemLanguageModel.default.availability` is `.available` or `.unavailable` with
  `deviceNotEligible`, `appleIntelligenceNotEnabled` or `modelNotReady`. Apple asks apps to check it first and to
  plan a fallback; the model downloads after Apple Intelligence is turned on
  (/systemlanguagemodel/availability-swift.enum,
  /generating-content-and-performing-tasks-with-foundation-models#check-for-availability).
- Guided generation: a type marked `@Generable`, with `@Guide` descriptions and constraints such as `.range` and
  `.maximumCount`, is filled by constrained sampling, so the answer always reads as that type. Properties are
  generated in declaration order (/generating-swift-data-structures-with-guided-generation, /generable).
- Tool calling: a `Tool` has a name, a description, `@Generable` arguments and `call(arguments:)`, which the model
  calls when it decides to; Apple advises three to five short tools a request
  (/expanding-generation-with-tool-calling, /managing-the-context-window). Errors come as `LanguageModelError`
  (context exceeded, guardrail, refusal, language) and `SystemLanguageModel.Error.assetsUnavailable`.
- Locale: outside U.S. English, Apple asks apps to start the instructions with the exact phrase "The person's locale
  is <identifier>.", which comes from the model's training (/supporting-languages-and-locales-with-foundation-models).
- The creator's form checks a `MachineRequest` with the rule osmatesd uses (ADR-0047, ADR-0079). Its request had
  3D and network access but the form did not show them, and a new machine took no shares until it existed.

## Decision

1. **The model.** `OSMatesLanguageModel` is the Foundation Models adapter. `SystemLanguageModelDrafter` uses
   `SystemLanguageModel.default` only, never Private Cloud Compute, and opens a new `LanguageModelSession` for each
   draft with greedy sampling. Its tools read values the app holds; nothing in it reaches a network.
2. **The port.** `MachineDrafter` (Application) has `availability` and `draft(from:facts:)`, which throws
   `SetupAssistantFailure`. `FakeMachineDrafter` (Testing) stands in for the model session in tests.
3. **The draft.** `DraftOutput` is `@Generable`, in this order: system, image, engine, CPUs, memory and disk in GiB,
   3D, network access, the presets an allowlist allows, up to four share suggestions and a short note. It becomes
   `MachineDraft` (Domain). A share is a name, read-only and what it is for; the model never gives a path.
4. **The tools.** Two, each answered by `MachineDraftFacts` (Application) in short lines:
   - `images`: the creator's own templates of a system, with engines and defaults;
   - `limits`: this Mac's CPUs, memory and disk for an image on an engine, the memory the Mac keeps, and whether it
     draws 3D.
5. **The check.** `MachineDraft.fitted(to:host:)` refuses an image the creator does not offer (an agent's or Xcode's
   template, another app's machine) or of another system. It fits the rest and lists what it changed: an engine the
   image lacks, CPUs and memory within `ResourceLimits` and the 4 GiB the Mac keeps, the disk within the image's
   minimum and the largest disk, 3D only on a Linux image with a display on an engine that draws it, presets only
   with an allowlist, and share names a machine takes.
   - A macOS draft gets no fewer CPUs than its template's 4, as web pages stay blank in macOS 27 with fewer (WebKit
     bug 323881); the `limits` tool gives the model the same floor. The person can still lower them in the form.
6. **The form.** `SetupAssistantModel` (Presentation) runs a draft and hands the fitted one to
   `MachineCreatorModel.apply`, which chooses the system as the first step would and fills the form. The form shows
   the note, what fitting changed and that nothing is created until Create. A suggested share waits for the person
   to choose its folder, and blocks Create until then. A Windows draft still asks for Microsoft's ISO and a password.
7. **Hidden when unavailable.** The first step shows the field only while the model is available, read again each
   time the step shows. Otherwise the creator is as before.
8. **The form gains what the draft sets.** 3D for a Linux machine with a display, network access with its presets,
   and shared folders. `MachineRequest.shares` records them at creation, checked as a machine's shares are, OSMates'
   own folders refused. An agent's request with shares is refused: a share is the person's, as it is later.
9. **Words.** The person's words are at most 500 characters. The note is one line of at most 400 visible
   characters, without control or hidden characters, and shown as the model's.

## Consequences

- A person who can describe the machine gets a filled form in a few seconds, on the Mac, with nothing sent anywhere.
- The model can still choose badly. The draft is a starting point the person reads; every value goes through the
  same check as a value typed by hand, and the person's click on Create is the only way a machine is made.
- Macs without Apple Intelligence, or with it off, see the creator as before.
- The app links FoundationModels through `OSMatesLanguageModel`; no other program does.
- The creator now sets 3D, network access and shares, for any machine, with or without a draft.
- A machine's name, account, language and region are left to the form; the draft keeps the model's context small.

## Alternatives

- **Private Cloud Compute or another server model.** More capable, but the person's words would leave the Mac.
- **The person's own agent of ADR-0200.** It may not be installed or signed in, and it acts rather than drafts.
- **The catalog and limits in the prompt instead of tools.** Fewer calls, but the images and limits would be copied
  into every prompt; the tools keep the answer to what the model asks.
- **A dynamic schema with the catalog's ids as choices.** Constrains the image, but the catalog is checked after
  anyway and `@Generable` keeps the type checked by the compiler.
- **Creating the machine from the draft.** Faster, but a model would decide what is created on the person's Mac.

## Amendments

- Point 6 is amended by [ADR-0215](0215-linux-account-passwords.md) on 2026-12-02: a Windows draft asks for
  Microsoft's ISO and a password, and a Linux desktop's draft for a password.
- Amended by [ADR-0221](0221-current-and-previous-macos.md) (2026-12-03): before macOS 27 the session answers through
  `respond(generating:includeSchemaInPrompt:options:)` and `LanguageModelSession.GenerationError` gives the failures.
- Point 4 is rewritten in place by [ADR-0238](0238-free-for-every-use.md) on 2026-12-06: the `edition` tool is gone,
  since the edition sets no limit on machines.
- Point 5 gains its macOS floor on 2026-12-09: a draft no longer gives macOS the restore image's 2 or 3 CPUs, which
  the person did not choose.
