# ADR-0150: MCP clients on this Mac reach OSMates over HTTP through `osmates-remoted`, with tokens the person makes

- Status: proposed. Roadmap RL-18, its first direct part (On This Mac), and HZ-03's loopback line. Accepted once a group
  run on main has `osmates-remoted`, started by its LaunchAgent, serve an MCP client with a token on 127.0.0.1:7330,
  answer 401 without one, let a client drive a Linux machine and a clone of the Windows base with a lease and a
  question the person answered, keep two tokens' sessions apart, stay closed to a guest at the Mac's gateway and LAN
  addresses, close with Local off, and keep a session's lease across an update's drain. Amends:
  - point 3 of [ADR-0012](0012-mcp-server.md): MCP also runs over Streamable HTTP, served by `osmates-remoted` with the
    same `MCPServer`;
  - point 8 of [ADR-0036](0036-mcp-surface.md): an HTTP session's profile is its token's; the tools, their text and
    their outputs are the stdio server's;
  - points 1, 2 and 9 of [ADR-0077](0077-agent-permissions-approvals-and-leases.md), and its amendment for RL-18's
    part 0: the `.remote` service now serves the helper's own requests and the agent sessions it opens; a session is an
    `AgentSessionID`, a process or a remote session, whose client is the token it opened with; its grants, questions
    and leases end with it;
  - points 4 and 15 of [ADR-0093](0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md): the
    bootstrap gains `remoteHandoff`, which `osmates-remoted` sends whatever `osmatesd`'s build; it drains as
    `osmates mcp` hands over;
  - points 2 and 3 of [ADR-0098](0098-osmatesd-keeps-a-chained-audit-trail-that-outlives-machines.md): a session is
    `<pid>@<start>` or `remote:<id>`, and a remote session's records carry its transport, listener, address and era;
  - point 1 of [ADR-0101](0101-an-agents-session-is-recorded-beside-the-audit-trail.md): a recording belongs to an
    agent session of either kind;
  - point 6 of [ADR-0033](0033-clones-and-runs.md), as ADR-0143 left it: `bind_to_session` is refused to an HTTP
    session, which has no process for its clone to end with;
  - [ADR-0130](0130-the-api-is-versioned-with-osmates-and-its-json-schemas-are-published.md): `osmates remote` with
    `--json` and schemas, the code `remoteTokenRefused`, and session ids as strings in every output that names one;
  - [ADR-0006](0006-project-structure-and-tooling.md) and [ADR-0087](0087-open-source-notices-and-sbom.md):
    swift-nio, swift-nio-transport-services, swift-atomics, swift-collections and swift-system join the package and
    the SBOM, linked only into `osmates-remoted`;
  - [ADR-0103](0103-every-parser-of-untrusted-bytes-has-a-fuzz-target.md): the fuzz target `mcp-http`.
  Points 1, 3, 6, 8, 9, 11 and 12 are amended by [ADR-0151](0151-the-persons-macs-pair-on-this-network-and-an-agent-drives-another-macs-machines.md) on 2026-11-04: This Network is the next part, with its
  Device listener on port 7331; the helper's state also carries the paired Macs, the pairing window, the machine
  networks it closes out and the dials it makes, and the helper stays up while a dial's connection runs;
  `Remote/devices.json` sits beside the settings and the tokens; a session's credential is a token or a paired Mac,
  and the 2-minute keep, the drain and the resume hold for both; NIOWebSocket, swift-certificates, swift-asn1,
  swift-crypto and BoringSSL join the helper alone; and the threat model gains other computers on the network.
  Point 6 is amended on 2026-11-06 (roadmap UI-17, part 2 of the UI overhaul): a client sends only the switches it
  turns, `RemoteSettingsChange`, which `osmatesd` applies to the settings it has, with the same ends of sessions and
  wakes of the helper; a client that read the settings before another changed them turns back nothing of that
  change. Evidence: `RemoteTests.aChangeTurnsOnlyTheSwitchesItNames`,
  `RemoteSessionsTests` (`changesOfDifferentSwitchesAtOnceBothStay`,
  `aStaleToggleOfOneSwitchLeavesTheOtherAsChangedElsewhere`), `RemoteSettingsModelTests`
  (`twoPanesTurningDifferentSwitchesKeepBoth`, `aStaleToggleLeavesTheCommandLinesChange`),
  `RemoteAuditTests.twoClientsChangesOfDifferentSwitchesBothStay`,
  `DaemonRequestAuditTests.recordsTheConfirmedSnapshotAndOnlyTheSwitchesTurned`,
  `MessageEnvelopeTests.roundTripsAnUndoARemoteChangeAndTheirRefusal`.
  Point 6 is amended again by
  [ADR-0155](0155-the-library-is-the-one-window-for-machines-and-agents-and-every-surface-takes-its-actions-and-words-from-one-engine.md)
  (2026-11-07, roadmap UI-17 part 13): Remote's pane and its New Token sheet live in `OSMatesInterface/Settings`, a
  token's row one fact a line. A sheet that closed takes no late answer: a token made after its sheet closed is revoked
  and never shown, and one that cannot be revoked then says so. Evidence: `RemoteSettingsModelTests`
  (`aTokenMadeAfterTheSheetClosedIsRevokedAndNeverShown`, `aLateTokenThatCannotBeRevokedSaysSo`),
  `AgentsRemoteWordsTests.aTokenSaysOneFactALine`, `RemoteSettingsUITests`.
- Date: 2026-11-04
- Evidence: `RemoteTests` (`secretsAreOsmAnd52Base32CharactersOf256Bits`,
  `onlyTheDigestIsKeptAndItMatchesItsSecretAlone`, `aTokensClientIsThePersonsNameNeverTheClients`,
  `requestsAreCheckedBeforeAnythingIsMade`, `agentSessionIDTrailFormsAndCodable`,
  `localListensOnLoopbackPort7330Alone`),
  `RemoteSessionsTests` (`tokensAreShownOnceListedWithoutTheirSecretAndHashedAtRest`,
  `aSessionPerTokenForModernClientsAndPerMCPSessionForOlderOnes`,
  `refusesTokensItDoesNotKnowAndEverythingWhileLocalIsOff`, `revocationAndLocalOffEndSessionsAndTheirLeases`,
  `survivesAHelperRestartFor2Minutes`, `drainHandsMCPStateOverAndTheNextHelperResumes`,
  `aRecoveredHolderTakesTheEraAndAddressOfTheHelloThatTakesItBack`,
  `aModernClientTakesItsRecoveredHolderBackWithItsToken`, `aRecoveredHolderIsItsTokensAndEndsIn2MinutesWithItsLease`,
  `aHolderWhoseTokenWentEndsAtOnce`, `turningLocalOnWakesTheHelperAndItsWaitsSeeTheChange`,
  `anExpiredTokenEndsItsSessionsAndTheirLeases`, `aTokenIsCheckedWithoutASession`,
  `aRevocationOrLocalOffWhileASessionOpensEndsIt`, `aRevocationWhileAHandedSessionComesBackEndsIt`,
  `aHolderFoundAgainWhileAHelloTakesItBackIsKeptOnce`, `aRecoveredHoldersWaitDoesNotEndItOnceAHelloHasItBack`,
  `aRevocationWhileAHelloTakesAHolderBackEndsItOnce`, `aHolderTakenBackEndsOnceWhateverEndsIt`,
  `aHandOverWhileAHelloTakesAHolderBackReachesTheNextHelper`, `aHandOverWhileAHelloTakesAHolderBackEndsWithThatOpen`,
  `aModernHelloWhileAHandOverOpensItsTokensSessionTakesThatSession`,
  `aModernHelloOpensItsOwnSessionWhenTheHandOverItWaitedForEnds`),
  `AgentGateRemoteTests` (`aTokensProfileBoundsItsSessions`, `aRemoteSessionAsksForWhatItsClientLacksAndIsAllowed`,
  `aRemoteSessionNarrowsNetworkAccessUnderItsLeaseAndNeverWidensIt`, `sessionGrantsAreEachSessionsOwnAndEndWithIt`),
  `StreamableHTTPExchangeTests` (`headersMustMatchTheBodyElseMinus32020`, `mcpNameBase64Sentinel`,
  `unsupportedVersionAndUnknownMethod`, `notificationGets202`, `modernRefusesGetAndDeleteWith405`,
  `missingVersionHeaderIs20250326`, `legacySessionIdsAreUnguessableAndOneARequest`, `getAndDeleteCheckTheirVersion`,
  `originAndHostRulesPerListener`, `bearerTakesOnlyATokensForm`), `MCPServerRoutingTests`
  (`responsesAndProgressGoToTheirRequest`, `listenNotificationsGoToTheListenRequest`, `stdioOutputUnchanged`),
  `MCPEndpointTests` (`everyRequestNeedsATokenThePersonMade`, `theScreenNeedsNoBody`,
  `modernRequestsOfATokenShareOneSession`, `concurrentRequestsKeepTheirOwnIDsAndProgress`,
  `eachLegacySessionHasItsOwnServerAndAgentSession`, `aLegacySessionIdIsItsTokensAlone`,
  `aDeleteOfAnUnservedVersionEndsNothing`, `closingTheStreamCancelsAModernCall`,
  `anOlderClientsDisconnectionLeavesItsCallRunning`, `idleSessionsEndAndOsmatesdIsTold`,
  `anExpiredTokenEndsItsSessionsInBothEras`, `aRevokedTokenGets401InBothErasOnceItsSessionsAreGone`,
  `anExpiredTokenGets401InBothErasAfterTheSweep`, `aSessionThatIsGoneIs404OnlyForATokenOsmatesdTakes`,
  `theSweepEndsSessionsWhoseTokenExpired`,
  `sessionsOsmatesdNoLongerHasEnd`, `anEndedSessionEndsItsOpenAnswers`,
  `drainHandsSessionsOverAndTheNextHelperTakesAnOlderClientsBack`, `concurrentRequestsTakeAKeptSessionBackOnce`,
  `anotherTokenLeavesAKeptSessionToItsOwnToken`, `aRefusedTokenThatWaitedForAFailedRestorationGets401`,
  `aTokenThatWaitedForAnotherTokensAttemptTakesItsSessionBack`, `onlyARequestThatReachedItsSessionCounts`), `RemoteHelperTests` (`exitsWhenNothingIsOn`,
  `listensWhileLocalIsOnAndExitsWhenItGoesOff`, `aPortStillHeldIsTriedAgainThenItGivesUp`,
  `exitsWhenOsmatesdIsSilentAndHandsItsSessionsOver`, `exitsWhenOsmatesdNeverAnswersItsWait`, `drainOnUpdate`,
  `drainAtSIGTERM`, `runReturnsOnlyAfterTheHandOver`), `RemoteServerTests`
  (`aClientListsTheToolsAndCallsOneIn2026_07_28`, `anOlderClientInitializesAndGetsItsSession`,
  `whatAClientListsIsTheStdioServersByteForByte` for each profile in both eras, `aClientOverHTTPGetsNoFileOfTheMac`:
  the helper's session server in the test process on a free port, a fake `osmatesd` and URLSession as the client;
  `twoConnectionsOfOneTokenShareItsSessionAndAnotherTokenHasItsOwn`, `stalledRequestsHoldNoConnection`,
  `aRefusedHeadIsAnsweredBeforeItsBody` over raw sockets), `RemoteAuditTests`
  (`aTokensCreationAndRevocationNameItNeverItsSecret`, `aRemoteSessionsRecordCarriesItsTransportListenerAddressAndEra`,
  `aRecoveredSessionsRecordCarriesTheHandedEraAndAddress`),
  `DaemonListenerRemoteTests` (`aSessionWhoseXPCSessionEndsWhileItOpensIsDetachedAndEnds`,
  `aHelperWhoseXPCSessionEndsWhileItConnectsIsNotRunning`),
  `RemoteCommandOutputTests.everyOutputMeetsItsCommandsSchema`, `NetworkActivityTests`, `FileRemoteStoreTests`,
  `RemoteSettingsModelTests` (`theOpenPaneFollowsOsmatesd` among them),
  `VirtualMachineSupervisorTests.keepsARemoteHoldersLeaseUntilRemoteEndsIt`,
  `UpdateBootstrapTests.everyMessageMatchesTheFixture` with
  `remoteHandoff` in `update-bootstrap.json`, `PeerRoleTests.remoteTakesOnlyTheHelpersOwnRequests`,
  `DaemonRequestAuditTests`, `ReleaseRemoteTests`, `ComponentManifestTests` with the five new components, the fuzz
  target `mcp-http`, and the probe in `docs/spikes/probes/rl18-local`. To come, in the next group run on main, one guest
  at a time: the helper started by its LaunchAgent, curl and an MCP client over HTTP, `IntegrationTests.APIOutputs`
  with the `remote` commands, screen capture, input, a lease and an answered question on a Linux machine and a clone of
  the Windows base with two tokens' sessions kept apart, a Linux guest refused at the Mac's addresses, Local off, and
  an update's drain; and the person's run of `RemoteSettingsUITests`.
- Builds on [ADR-0077](0077-agent-permissions-approvals-and-leases.md) for sessions, grants, questions and leases,
  [ADR-0093](0093-an-update-drains-the-old-osmatesd-and-brings-the-machines-back.md) for the bootstrap that part 0 of
  RL-18 reserved, and [ADR-0143](0143-agents-drive-machines-with-osmates-agent-in-the-session-mcp-opens.md) for a
  session that outlives the connections it uses.

## Context

- Agents reach OSMates through `osmates mcp`, a child process of their client that speaks MCP on standard input and
  output. A client that can't start a program, such as an SDK in a script or a test harness, or one that prefers HTTP,
  has no way in.
- MCP 2026-07-28 runs Streamable HTTP without protocol sessions: each message is a POST answered with JSON or with an
  SSE stream of that request; the method, the name and the version are mirrored in headers that must match the body,
  else 400 with -32020. Clients of 2025-03-26 to 2025-11-25 keep an `Mcp-Session-Id` from `initialize`, a GET stream
  and DELETE. A request without `MCP-Protocol-Version` is 2025-03-26. 2024-11-05's HTTP transport was HTTP+SSE.
- The specification says a local server should bind 127.0.0.1, check Origin and authenticate: a page in the person's
  browser can post to loopback, and DNS rebinding gives it a name that resolves there.
- Until SF-12 lands, XNU hands a guest's IPv6 to `::1` from any interface while the machine's network access is open,
  which ADR-0086's filter passes; 127/8 never comes off the wire. Accepting TCP on loopback needs no Local Network
  access.
- `MCPServer` keeps one negotiated version per instance and writes every message to one sink.
- Part 0 of RL-18 reserved the `.remote` Mach service, the helper's signing identifier and its LaunchAgent in the
  bootstrap, and `osmatesd` refused every request on that service.
- The owner decided on 2026-11-03 that everything direct is free and comes first: this part, then pairing with
  `osmates mcp --mac`, then the browser with passkeys and Web Push over the person's own VPN. OAuth serves clients that
  reach the Mac from outside, so it waits for the relay.

## Decision

1. **This part.** MCP over HTTP on this Mac with a token the person made, free, off until the person turns it on, in
   `osmates-remoted`. The later parts add, each with its own ADR: pairing and viewing between the person's Macs on the
   same network and `osmates mcp --mac`; the browser with passkeys and Web Push over the person's own VPN; and, through
   OSMates' relay with Remote, OAuth 2.1 with connect windows, the Public and Device listeners, the relay bridge and
   tokens that work from anywhere. Nothing here listens on another address.

2. **The helper.** `osmates-remoted` is the LaunchAgent of part 0: RunAtLoad, KeepAlive only after a failure, one Mach
   service, `com.osmates.OSMates.Remote`, through which `osmatesd` has launchd start it, AssociatedBundleIdentifiers the
   app. It is a bare executable with its Info.plist embedded, signed with the hardened runtime and no App Sandbox, as
   `osmates` is. The probe in `docs/spikes/probes/rl18-local` found a sandboxed build listens on loopback and reaches
   `osmatesd`'s service through the mach-lookup exception, but can't read the app it runs from outside `/Applications`
   (-67028), so a development build, the integration tests' build and a copy elsewhere would have no build to speak to
   `osmatesd` with. It is the only program that links SwiftNIO, and the only one that parses requests from other
   programs over a socket.

3. **The helper and `osmatesd`.** The helper connects to the `.remote` service, which takes only its signature, and
   `osmatesd` is held to its own. `remoteHello` returns the settings, the sessions `osmatesd` has and those it keeps for
   a helper to take back, with a sequence; `remoteHelperState` waits up to 30 seconds for a later sequence. The helper
   listens while Local is on, follows each change, and exits 0 when nothing is on, when `osmatesd` doesn't answer for
   10 seconds and when `osmatesd` is of another build; a port still held is tried for 30 seconds, then it exits 1 and
   launchd starts it again. `osmatesd` wakes it with a message on its Mach service when Local turns on, at its own
   start when Local is on, and 2 seconds after its session ended while Local is on, at most every 10 seconds.

4. **The Local listener.** `127.0.0.1:7330`, plain HTTP/1.1 through SwiftNIO on Network.framework, path `/mcp`.
   - Host must be `127.0.0.1:7330` or `localhost:7330`, else 421; an Origin other than `http://127.0.0.1:7330` or
     `http://localhost:7330` is 403; a request without Origin, as clients that are not browsers send, passes.
   - `[::1]:7330` joins once SF-12 has landed. No other address, so no Local Network prompt and no guest reaches it.
   - A request's head is checked before its body is read: Host, path, Origin, method and a bearer token of a token's
     form; a refusal is answered at once and the connection closes.
   - 256 connections, 16 MiB a request body (413 past it), the body within 30 seconds of its head (408 past it), a
     connection waiting for a request, its head included, closed after 120 seconds; only a request whose head passed
     and whose body came runs without a deadline. A quiet SSE stream gets a comment every 15 seconds; tokens no
     session holds yet reach `osmatesd` at most 20 times a second (429 past it).

5. **MCP over Streamable HTTP.** `OSMatesMCP` has the transport's rules, `StreamableHTTPExchange`, and the endpoint,
   `MCPEndpoint`, with its sessions and routes, without sockets; `OSMatesRemote` has the listener and the helper's
   life. They meet in the helper's composition root through Application's `RemoteEndpoint` port and plain data of
   HTTP, as ADR-0004 rule 2 has adapters meet.
   - 2026-07-28: each POST stands alone; `MCP-Protocol-Version`, `Mcp-Method` and `Mcp-Name` (with its `=?base64?...?=`
     form) must match the body, else 400 with -32020; an unknown version is 400 with -32022 and the versions served;
     an unknown method is 404 with -32601. A notification is 202. A GET or DELETE is 405. The answer is JSON when the
     first message is the response and the client takes JSON, else an SSE stream with `X-Accel-Buffering: no`;
     closing the stream cancels the request. Two requests in flight with the same id each get their own messages.
   - 2025-03-26 to 2025-11-25: `initialize` gets an `Mcp-Session-Id` of 128 random bits, which only requests with the
     same token find; an unknown one is 404 when `osmatesd` takes the token, and the client starts over. GET opens the
     session's stream and DELETE ends it; a GET or DELETE naming a version the endpoint doesn't serve is 400, one naming
     2026-07-28 is 405. There is no resumption, and a disconnection cancels nothing, as MCP 2025-11-25 says: the call
     goes on and the client's `notifications/cancelled` with its own id still reaches it. 2024-11-05 is not offered over
     HTTP: an `initialize` asking for it is answered with 2025-03-26.
   - `MCPServer`'s sink names the exchange of each message, `MCPRoute.request(id)` or `.session`. Stdio ignores it.
     The helper sends each request to the server under an id of its own and gives the client's back on the way out,
     so two exchanges never share one.
   - The tools, their text, the profiles, the instructions and the outputs are the stdio server's, byte for byte; no
     tool is added. `MCPEndpoint.sessionServer` makes each session's server. Over HTTP the helper opens no file of the
     Mac for a client: `vm_create` from installation media and `vm_import` answer that the app or `osmates mcp` does
     that.

6. **Settings and surfaces.** `osmatesd` keeps `Remote/settings.json` and `Remote/tokens.json` under Application
   Support/OSMates, its protected folder (ADR-0098 point 12), 0600 and written whole. Settings > Remote > On This Mac
   has Local's switch, the URL with Copy, the tokens with New Token... and Revoke..., and says when the helper isn't
   running and when no running machine keeps the Mac awake, and follows `osmatesd` every 2 seconds while it is open.
   `osmates remote status`, `set local on|off`, `tokens`,
   `token create`, `token revoke` and `connections` do the same, with `--json` and schemas where they print data.
   The pane's switch and `set` send only the switch they turn.

7. **Tokens.** `osm_` and 52 characters of base32's lowercase alphabet, 256 random bits, shown once. `osmatesd` keeps
   its SHA-256 and compares digests in constant time. A token has a name of the person's, a profile (operator unless
   they pick another), and lasts until revoked or 1 to 365 days. Every request carries one as `Authorization: Bearer`;
   without one, or with one `osmatesd` doesn't know, has revoked or has seen expire, the answer is 401 with
   `WWW-Authenticate: Bearer realm="OSMates"` (`ServiceError.remoteTokenRefused`), also when the session it names is
   gone: the helper asks `osmatesd` with `checkRemoteToken` before it answers 404. A token works on this Mac only:
   `--anywhere` comes with the relay. Revoking a token ends its sessions with their leases. At a token's expiry
   `osmatesd` ends its sessions with their grants, questions and leases, and the helper ends one at its next request,
   which gets 401, since each session carries its token's expiry. The trail records a token's creation and revocation
   by name and id, never its secret.

8. **Remote sessions are agent sessions.** `AgentSessionID` is `.process(MachineOwner)`, `osmates mcp`'s or the client's
   above `osmates agent`, or `.remote(RemoteSessionID)`. It keys `AgentAccess`'s sessions, leases, session grants,
   questions, the session snapshot's mark, the input caller, the recordings and the trail's `session`. The helper opens
   each one with `openRemoteAgentSession` on an XPC session of its own, as `osmates mcp`'s hello: the token's digest,
   the era, the client's address and the name it reported. `osmatesd` trusts it as it trusts that hello, since the
   service takes only the helper's signature. RL-18's design calls the client the person allowed a connection: its
   2026-07-28 requests share one session, which the client takes back after a helper's restart. On this Mac that
   connection is a token, so a token's 2026-07-28 requests share one session whatever TCP connections carry them, and
   with it a lease and Undo; an older client has one for each `Mcp-Session-Id`, which no other token finds. The client
   is the token: key `remote:<token id>`, kind `remote`, name the token's escaped, allowed for the session, 24 hours
   or always; the client's reported name is shown as reported. AgentGate, profiles, grants, questions, the session's
   snapshot, the person's touch and the trail apply as to `osmates mcp`; the trail's `session` record says transport
   `http`, listener `local`, the address and the era. A clone can't be bound to an HTTP session.

9. **Ends, restarts and updates.** A session ends after 30 minutes without a request, at its token's revocation or
   expiry, when Local goes off and at an older client's DELETE; its leases end with it, and so does every answer it
   still has open. One that `AgentAccess` opens while its token is revoked or Local goes off ends at once. When the
   helper's XPC session that held it ends, even while the session opened, `osmatesd` keeps it 2 minutes for the next
   helper, whose next request with the token, or with the `Mcp-Session-Id` and its token, takes it back once: requests
   that come together wait for the first, and try their own token when it fails. Another token of the person's gets
   404 and a refused one 401, and neither takes the session from its token; only `osmatesd`'s next state drops one
   that ended. The helper's wait for `osmatesd` is bounded by its own 30 seconds and the 10 seconds of silence. At
   SIGTERM and when `osmatesd` is of another build, the helper closes its listener, closes every exchange, which cancels
   its call, and hands each session over in the bootstrap's `remoteHandoff`, which an `osmatesd` of any build reads: the
   session, its token, era and address, an older client's `Mcp-Session-Id` and its MCP state as ADR-0093 point 15's
   handoff. The helper exits only once the hand-over is done. A restarted `osmatesd` keeps a lease or a live session
   mark whose holder is a remote session, and gives the session 2 minutes for a helper; one whose token is gone ends at
   once. Such a holder keeps its id and token, and has no agent session or connection listed until the hand-over or the
   first request of its token that takes it back says its era and address: an older client's by its session, which
   a helper that outlived `osmatesd` still holds, a 2026-07-28 client's by its token. A session id has one state at a
   time in `osmatesd`: kept for a helper, opening, open or ending. A holder found again while its id has one adds
   nothing, and one being taken back stays in the helper's state while `AgentAccess` opens it; a revocation, Local off,
   expiry, the end of its 2 minutes or an older client's DELETE meanwhile ends it once that open returns. A draining
   helper's hello and its hand-over come on two XPC sessions, so the hand-over can come while that hello opens the
   session: one of its token and era is kept with that open, the session takes its `Mcp-Session-Id` and MCP state when
   it opens, and they go with it if it ends instead, never to a later session of the id. In an update the next helper
   can serve while the last one's hand-over still opens a session: a 2026-07-28 client's hello that comes while its
   token's session opens waits for that open and takes the session with its lease, or opens its own if that open ends.
   A session's agent session and leases end once, and only then is its id free; a wait for a helper that an attachment
   or a later wait replaced ends nothing.

10. **Reachable.** The helper holds no sleep assertion. A request that reached its session calls
    `IOPMDeclareNetworkClientActivity` at most every 10 seconds, which keeps a Mac on power from idle sleep while
    clients are active and lets it sleep once they stop. Keeping an idle Mac awake for a client that hasn't come yet is
    a machine's Keep Mac Awake (ADR-0109 point 10).

11. **Code and release.** Everything here is in this repository. `OSMatesRemote`, an adapter over Application and
    Domain with NIOCore, NIOHTTP1 and NIOTransportServices, is linked by `osmates-remoted` alone, whose composition
    root makes the XPC links and gives the listener the MCP endpoint. The fakes of the new ports are in
    `OSMatesTesting`, which links no SwiftNIO. swift-nio, swift-nio-transport-services and what they take in,
    swift-atomics, swift-collections and swift-system, are pinned in `Package.resolved` and listed in the SBOM;
    NIOHTTP1's llhttp is MIT. `make release` checks that the app, `osmatesd`, the worker and `osmates` carry none of
    SwiftNIO and that the helper carries no `OSMatesLicensing`. TLS, swift-certificates and BoringSSL wait for the
    listeners that need them.

12. **Threat model and fuzzing.** A new boundary, other programs of this Mac's user to `osmates-remoted` over loopback
    HTTP, and the helper to `osmatesd`. A fault in the helper gives an attacker the requests of any token's sessions
    and the person's account, since it runs unsandboxed. The fuzz target `mcp-http` runs requests through the screen,
    the bearer and the checks of a POST, a GET and a DELETE.

## Consequences

- An MCP client on the Mac connects with a URL and a header, `http://127.0.0.1:7330/mcp` and `Authorization: Bearer`
  with the token; the guide shows Claude Code's `claude mcp add --transport http` and an SDK's form.
- A program of the person's account can reach the listener, as it can run `osmates mcp`; the token is what tells a
  client the person set up apart from one that wasn't. A page in a browser can't: its Host is refused or its Origin is.
- Two chats of one token share a lease and an Undo; a second token separates them.
- A session over HTTP can't make a machine from a file of the Mac or import one, and can't bind a clone to itself.
- The helper runs only while Local is on, and costs nothing otherwise.
- The sandbox's absence stays in the threat model until the helper no longer needs to read its app's build.

## Not chosen

- Listening on `[::1]` before SF-12: the guest of a machine whose network access is open reaches it today.
- Keeping tokens in the helper: `osmatesd` checks every session's token, so a fault in the helper can't make one.
- A session per TCP connection for 2026-07-28 clients, which reads the design's "connection" as a socket: an HTTP
  client opens connections as it likes (curl and Python's urllib one for each request, a pooled client another one
  for a request made while a stream is open, and a new one after a few seconds idle), so a lease taken in one call
  would be gone at the next, and after a helper's restart no socket is left for a client to resume by. A client that
  wants its own session uses its own token.
- A `--anywhere` flag now: it has nothing to reach until the relay exists.

## After SF-12 (2026-11-05)

Point 4's `[::1]:7330` no longer waits for a filter: a filtered run never reaches `::1`
([ADR-0153](0153-a-guest-never-reaches-the-macs-loopback-and-host-is-the-mac-at-any-other-address.md)). On a direct
run, P1 on macOS 27.0.1 showed that a guest's SYN to `[::1]` sits in the listener's incomplete queue and never
completes, while its datagrams land. Whether `[::1]:7330` joins is RL-18's change, on that figure.
