---
status: proposed
date: 2026-11-12
---

# ADR-0194: Cloud MCP clients reach this Mac through the person's Tailscale Funnel, with OAuth on the Mac

- Builds on [ADR-0150](0150-local-mcp-over-authenticated-http.md) for the helper, its MCP endpoint and its sessions,
  [ADR-0174](0174-remote-view-and-control.md) for the tailnet name, its certificate and passkeys, and
  [ADR-0077](0077-agent-permissions-approvals-and-leases.md) for sessions, grants, questions and leases.

## Context

- MCP clients that run in the cloud, such as claude.ai's and ChatGPT's connectors and cloud agents, connect to a
  public HTTPS URL and authorize with OAuth. Local's `127.0.0.1:7330` and the tailnet page's port 7332 are out of
  their reach. The owner decided on 2026-11-11 that OSMates runs no relay, and on 2026-11-12 that these clients come
  through the person's own Tailscale Funnel with OAuth on the Mac, before the beta.
- Tailscale Funnel exposes a port of the node's MagicDNS name on the internet: 443, 8443 or 10000 only, through
  Tailscale's relays, which don't decrypt. It needs MagicDNS, HTTPS certificates and the `funnel` node attribute in
  the tailnet's policy (tailscale.com/kb/1223/funnel). `tailscale funnel --tcp=<port> tcp://localhost:<port>` sets up a
  raw TCP forwarder; `--tls-terminated-tcp` and `--https` have tailscaled end TLS. `--bg` keeps the config across
  restarts; a config is turned off by the same command with `off` at the end; `tailscale funnel status --json` prints
  the serve config (tailscale.com/docs/reference/tailscale-cli/funnel, last validated 2026-01-26;
  tailscale.com/kb/1242/tailscale-serve). In the client's source (`cmd/tailscale/cli/serve_v2.go`), turning a TCP
  forward off removes the handler and leaves its `AllowFunnel` entry, which `tailscale serve` on the same port clears.
- MCP's authorization, 2025-11-25 and 2026-07-28: servers MUST implement Protected Resource Metadata (RFC 9728) with
  `authorization_servers`, and MUST either name it in the 401's `WWW-Authenticate` or serve it at the well-known path;
  authorization servers MUST give RFC 8414 or OpenID discovery, MUST implement OAuth 2.1 for public and confidential
  clients, SHOULD support Client ID Metadata Documents and MAY support Dynamic Client Registration (RFC 7591), which
  2026-07-28 deprecates. Clients MUST send `resource` (RFC 8707) and use PKCE with S256, and refuse a server whose
  metadata lacks `code_challenge_methods_supported`. Servers MUST check that a token was issued for them, MUST answer
  an invalid or expired token with 401 and MUST NOT pass tokens on. Authorization servers SHOULD issue short-lived
  access tokens, MUST rotate public clients' refresh tokens (OAuth 2.1 section 4.3.1), MUST match redirect URIs
  exactly, MUST take only localhost or HTTPS redirect URIs, MUST show the redirect URI's host at authorization, SHOULD
  warn for localhost-only redirects, and SHOULD guard a metadata document's fetch against SSRF. 2026-07-28 adds that
  they SHOULD send `iss` in authorization responses (RFC 9207) and say so in their metadata, and that a resource
  SHOULD NOT list `offline_access` (modelcontextprotocol.io/specification/2025-11-25/basic/authorization,
  /specification/2026-07-28/basic/authorization, its client-registration, authorization-server-discovery and
  security-considerations pages).
- The tailnet page already ends TLS in `osmates-remoted` under Tailscale's certificate, signs the person in with a
  passkey bound to the name, and stays inside the tailnet.

## Decision

1. **Cloud Clients.** `cloudClients` in `Remote/settings.json`, off by default, which only the tailnet page turns on:
   turning the page off turns Cloud Clients off, and turning them on while it is off is refused. Settings > Remote >
   Cloud Clients and `osmates remote set cloud-clients on|off`.
2. **The funnel.** While on and the tailnet page serves, the helper:
   - reads `tailscale status --json` for the `funnel` capability at each try, once a minute until it serves, and
     fails as `funnelOff` without it, before any command that would start Tailscale's interactive enablement;
   - reads `tailscale funnel status --json`: port 8443 serving anything but a raw forward to `127.0.0.1:7333`, a
     foreground session's included, fails as `portInUse` and is left alone. 443 is the port a person's own
     `tailscale serve` takes by default;
   - listens on `127.0.0.1:7333` with TLS under the certificate the tailnet page got from `tailscale cert`, so TLS ends
     in the helper as on the tailnet page and no other program reads a client's requests;
   - records the funnel in `osmatesd` (`recordFunnel`), then runs `tailscale funnel --bg --yes --tcp=8443
     tcp://127.0.0.1:7333` unless the forward is already OSMates' and public.
   Turning Cloud Clients off closes the listener, ends the cloud sessions and, if the port still forwards exactly to
   `127.0.0.1:7333`, runs `tailscale serve --bg --yes --tcp=8443 tcp://127.0.0.1:7333`, which takes the internet's
   access away first, then `tailscale serve --tcp=8443 off`; a forward the person changed meanwhile stays. The record
   goes either way, and `osmatesd` keeps waking the helper while one is left, so a crash before the removal still
   ends in one. A drain or update leaves the funnel, whose setting is still on.
3. **What the Funnel name serves** (`CloudEndpoint`), at `https://<name>:8443`:
   - `/mcp`, ADR-0150's MCP endpoint with Host `<name>:8443` and Origin absent or `https://<name>:8443`, for
     `osa_` access tokens alone. A request without one is 401 with `WWW-Authenticate: Bearer
     resource_metadata="https://<name>:8443/.well-known/oauth-protected-resource/mcp", scope="mcp"`, and one with a
     refused token adds `error="invalid_token"`.
   - `/.well-known/oauth-protected-resource/mcp` and `/.well-known/oauth-protected-resource`: the resource
     `https://<name>:8443/mcp`, the issuer `https://<name>:8443` as its authorization server, the scope `mcp`.
   - `/.well-known/oauth-authorization-server`: the issuer, the authorization endpoint on the tailnet page
     (`https://<name>:7332/oauth/authorize`), the token and registration endpoints here, `code` with `query`,
     `authorization_code` and `refresh_token`, S256 alone, `none`, `client_secret_post` and `client_secret_basic`,
     the scopes `mcp` and `offline_access`, `client_id_metadata_document_supported` and
     `authorization_response_iss_parameter_supported`.
   - `/oauth/register` (RFC 7591) and `/oauth/token` (RFC 6749): a POST of JSON or of a form with a Content-Length up
     to 16 KiB, answered `no-store`.
   - Requests to the discovery, registration and token endpoints reach their checks 10 times a second, 429 past it;
     256 connections, a body within 30 seconds of its head, 16 MiB for `/mcp` as Local's.
4. **The authorization server.** The helper parses what clients send and serves the endpoints; `osmatesd` keeps the
   registrations, grants and the SHA-256 of every code and token in `Remote/cloud.json`, 0600, and decides each
   request, as it decides tokens (ADR-0150 point 7), so a fault in the helper can't make a grant.
   - Registration: 1 to 8 redirect URIs, each `https` or `http` to a loopback address, without a fragment or user
     info; `code` and the code grants alone; `client_secret_basic` when no method is named (RFC 7591 section 2). The id
     is `osmc-` and 128 random bits; a confidential client's secret is `oss_` and 256 bits, shown once. At most 10
     registrations a minute, and 64 kept: an unused one goes after 24 hours or when room is needed, oldest first.
   - Client ID metadata documents: an `https` URL with a DNS name, the default port and a path. The helper fetches it
     with no cookie, cache or redirect, only after every address the name resolves to is on the internet, within 15
     seconds and 16 KiB; it must name itself as `client_id` and give `client_name` and `redirect_uris`, a public client
     alone. A document is kept 5 minutes.
   - Authorization, on the tailnet page after a passkey's sign-in: a client or redirect URI it can't trust is shown,
     never redirected (RFC 6749 section 4.1.2.1); the redirect URI matches a registered one exactly, a loopback IP's
     port aside (OAuth 2.1 section 8.4.2), and may be left out when only one is registered; anything else wrong goes
     back to the client with `error`, `state` and `iss`. `response_type=code`, an S256 `code_challenge` and a `resource`
     that is this server's or none are required. The page names the client as it calls itself, the host its codes
     go to, where its document came from, warns when it sends codes only to a loopback address, and offers a profile,
     Operator by default.
   - The Mac's approval: Continue on the page asks `osmatesd` (`requestCloudConsent`), which shows the request to the
     app for 5 minutes (`cloudConsents`) and opens the app as an agent's question does. The page asks the helper for
     the answer every 2 seconds, since a browser's request doesn't wait minutes. The app shows a window, or a
     notification while it isn't active, naming the client, its redirect host, where its details came from, the
     profile and the passkey that asked; only its Allow (`answerCloudConsent`, the app's alone) issues a code.
     Don't Allow on either side, no answer, or Cloud Clients going off sends the client `access_denied`. The
     notification opens `osmates://cloud-client/cns-<12 hex digits>`, which brings up the window at that request
     only while it waits and answers nothing. At most 32 clients are allowed at once: a new one is refused until the
     person revokes one.
   - Codes: `osc_` and 256 bits, 2 minutes, once, for their client, redirect URI, verifier and resource. A code sent
     again revokes what it made.
   - Tokens: `osa_` access tokens for 1 hour, `osr_` refresh tokens rotated at each use, bound to the resource
     `https://<name>:8443/mcp`. A superseded refresh token sent again revokes its grant. A grant whose client doesn't
     come back within 30 days ends. Unknown scopes are left out, as RFC 6749 section 3.3 allows; every grant gets
     `mcp`. A client registered with a secret sends it, by Basic or the body, and one without sends none.
   - A token is for the name it was issued at: after a rename of the Mac it gets 401 and the client authorizes again.
5. **Sessions.** An access token stands for its grant: `RemoteCredential.cloud(<digest>)`, a session's
   `RemoteCredentialID.cloud(<grant>)`, client key `remote:<grant id>`, kind `remote`, named `<client> (<host>)`. A
   grant's 2026-07-28 requests share one session whatever access token they carry; an older client's has one per
   `Mcp-Session-Id`. Profiles, grants, questions, leases, the session snapshot and the trail apply as to
   `osmates mcp`; the session's record says listener `funnel` and address `funnel`, since tailscaled's loopback
   connection tells nothing of the client. The helper asks `osmatesd` about an access token once, at most 20 times a
   second, keeps at most 256 until they expire, and forgets those of grants `osmatesd`'s state no longer names. The
   2-minute keep, the drain and `remoteHandoff`, which carries the grant, apply as to tokens.
6. **The person's.** Settings > Remote lists each allowed client with Revoke…; `osmates remote clients` lists them
   and `osmates remote clients revoke <grant>` revokes one, both with `--json`. A revoked client's sessions end with
   their leases, its permissions go, and its tokens stop at once. `osmates remote status` says whether Cloud Clients
   serve and the connector URL.
7. **Trail.** The page's request to the Mac is recorded by the helper with the client's name, redirect host, document
   host, profile and passkey; the app's answer and a revocation as the person's changes. No code, token, secret or
   challenge is recorded.
8. **Threat model and fuzzing.** A new boundary, anyone on the internet to `osmates-remoted` through the Funnel. The
   fuzz targets `oauth-forms` (authorization queries, token forms and Basic headers, registrations, metadata documents,
   redirect URIs and resources) and `cloud-http` (requests to the Funnel's endpoint); `tailnet-http` also takes the
   authorization page's bodies and `app-links` the approval link.

## Consequences

- A cloud client connects with `https://<mac>.<tailnet>.ts.net:8443/mcp` and nothing else: the person signs in on
  the tailnet page from a device in the tailnet, then allows the client on the Mac.
- The authorization endpoint is reachable only from the tailnet, so a browser outside it can't approve a client, and
  nobody on the internet reaches a consent page.
- The Funnel name, its port 8443 and the discovery documents are public while Cloud Clients are on; MCP, registration
  and the token endpoint answer anyone, within the limits above.
- A person who uses port 8443 for something else can't turn Cloud Clients on until it is free.
- The Mac must be awake and logged in for a client to reach it, as for Local.

## Alternatives

- `tailscale funnel --https=443 --set-path=/osmates http://127.0.0.1:<port>`: tailscaled would end TLS and hand
  plain HTTP to a loopback port any local program can reach, as ADR-0174 rejected for the browser; RFC 8414's
  well-known path of an issuer under `/osmates` is outside that mount, and port 443 is the person's own serve's.
- `--proxy-protocol=2` for the client's address: Network.framework ends TLS before NIO reads a byte, so the header
  would need a framer under TLS, and any local program could forge it.
- Dynamic Client Registration alone: 2026-07-28 deprecates it; metadata documents alone would leave clients that only
  register.
- A consent page on the Funnel name: anyone on the internet would reach the passkey prompt and the page's code.
- The approval on the page alone: a stolen phone with its passkey would approve a client without the Mac.
- Grants kept in the helper: `osmatesd` decides tokens, so a fault in the helper can't issue one.

Tests: `CloudClientsTests`, `RemoteCloudClientsTests`, `CloudClientsWebTests`, `CloudConsentsModelTests`, `RemoteFuzzTests.cloudSeedsReachWhatTheyAimAt`, `DaemonRequestAuditTests.recordsCloudClientsWithoutTheirSecrets`, `PeerRoleTests.onlyTheAppAnswersACloudClient`, `PeerRoleTests.remoteTakesOnlyTheHelpersOwnRequests`, `RemoteHelperTests.aFunnelLeftKeepsTheHelperUntilItIsRemoved`, `UpdateBootstrapTests.everyMessageMatchesTheFixture`, `RemoteCommandOutputTests.cloudClientsOutputsMeetTheirSchemas`, `ThreatModelTests`, `oauth-forms`, `cloud-http`, `tailnet-http`, `app-links`.
