---
status: accepted
date: 2026-11-09
---

# ADR-0160: A guest holds a placeholder, and osmatesd puts the Keychain's value in its place on the way to the service

## Context

An agent that needs a token for a service in a guest puts the token in the guest: in a variable, a file or its own
transcript. The guest is untrusted, and so is whatever it echoes. [ADR-0034](0034-signing-in.md) keeps account
passwords in the Keychain and out of results, logs and events, but the worker types them, so they reach the worker.
[ADR-0086](0086-worker-enforces-network-egress-policy.md) filters a machine's traffic in its worker: every engine run,
and a Virtualization.framework run that starts with an allowlist or blocked. A direct run's frames never reach the
worker.

What the systems and standards give:

- A generic password item keeps an encrypted secret and, beside it, a generic attribute for the app's own data. The
  login keychain may ignore a query's attributes (2026-11-04), so OSMates finds an item by its attributes and then acts
  on it by reference ([ADR-0034](0034-signing-in.md)).
- `readpassphrase(3)` reads a terminal without echo and keeps one byte less than its buffer; a canonical-mode terminal
  line holds fewer than `MAX_CANON` (1024) bytes.
- A TLS server name carries no IP literal (RFC 6066 3), and `dNSName` holds A-labels (RFC 5280 4.2.1.6).
- RFC 9112 3.2: a request without `Host`, or with two, gets 400; an absolute-form target names the origin, and
  asterisk-form is for `OPTIONS` alone. RFC 9110 7.6.1 names the hop-by-hop fields. RFC 7617: Basic's user-id has no
  colon. RFC 3986 2.1: percent-encoding's hex digits are case-insensitive. RFC 9209: `Proxy-Status`.
- Network's TLS server is a listener whose identity is fixed when it is made; no documented hook picks an identity by
  the client's server name. Security issues no certificate, and swift-certificates and swift-asn1, already pinned in
  the package for [ADR-0151](0151-mac-pairing-and-remote-machine-control.md), build certificates and DER, and sign with a
  `SecKey`.
- On macOS 11 and later, changing system-wide trust needs an administrator in a GUI session; a launch daemon can't.
  Windows checks revocation through a certificate's CRL distribution point, and Schannel clients do by default.
- HTTP/3 runs over QUIC on UDP (RFC 9114). A client that can use TCP too falls back to it when QUIC fails, and an ICMP
  port unreachable fails a connected UDP socket at once (RFC 1122 4.1.3.1, RFC 4443 3.1) instead of after its
  handshake times out.

A value must reach only machines whose traffic OSMates filters. A grant therefore works only on a filtered run, which
is every engine machine and a Virtualization.framework machine with Allowed Destinations Only; on an open Linux or
macOS machine, granting says that Allowed Destinations Only is needed, and a Virtualization.framework machine with
grants doesn't become open.

## Decision

1. **Credentials.** A credential is a name, a value, an optional variable and 1 to 16 uses.
   - A name is 1 to 63 lower-case letters, digits, hyphens and underscores, from a letter or a digit.
   - A use is a host and a place. A host is an exact DNS name in lower-case A-labels with a port, 443 unless given:
     letters, digits and hyphens in at least two labels, no wildcard, no IP literal, no name the machine's own network
     answers (`local`, `localhost`, `resolver.arpa`). Each host has one place.
   - A place is a header field with an optional prefix (`Authorization` after `Bearer `, `x-api-key`), Basic
     authentication's password beside the user the guest names, or a query parameter. Framing and hop-by-hop fields
     are refused: `Host`, `Content-Length`, `Transfer-Encoding`, `Connection`, `Upgrade`, `TE`, `Trailer`,
     `Keep-Alive` and `Proxy-*`.
   - A value has 8 to 8192 bytes. In a header or Basic it has no control character, and in a header no space at
     either end, which a field's reader takes off.
   - A variable is a portable name, compared without case as Windows compares it, held by one credential. Names the
     guest's programs need to start (`PATH`, `HOME`, `SystemRoot` and the like) and `NODE_EXTRA_CA_CERTS`, which
     OSMates sets, are refused.
2. **The Keychain.** Each credential is one generic password in the login keychain: service
   `com.osmates.OSMates.credential`, account its identifier, label `OSMates credential <name>`, its value the item's
   secret and its definition JSON in the generic attribute. Listing reads attributes and references, never data. An
   item is read, changed and deleted by its reference, and a read whose answer names another item returns nothing. An
   item whose definition does not read, or names another account, is left out. Tests use an in-memory store; no test
   touches a keychain.
   - The `CredentialStore` port has `KeychainCredentialStore` in Platform and a fake in Testing. `CredentialLibrary`
     checks names, uses, variables and values before the store keeps anything. Only osmatesd's proxy reads a value.
   - The command line reads a value from standard input when it is not a terminal, at most 8192 bytes without one
     trailing line break, and otherwise with `readpassphrase(3)` without echo, refusing 1023 bytes or more with a hint
     to pipe it. No argument carries a value, and no reply, event, log or trail record does. `vm password` reads an
     account's password the same way.
3. **Changes.** A new value replaces the old one. A change of uses always comes with a value, so that no one without
   the value points it at another host; a change of the variable needs nothing. A change of uses is checked against
   the policy of every machine the credential is granted to, as a new grant would be. A running machine that holds the
   credential is served its new value or hosts at once, in the machine's settings turn. Removing a credential revokes
   it on every machine first.
4. **Grants.** A grant is part of the machine's configuration (`credentials` in `config.json`, absent when none), one
   per credential, and only a library machine has grants.
   - A grant needs a filtered run's policy: an engine machine's in any mode, or a Virtualization.framework machine's
     allowlist. On an open Virtualization.framework machine it is refused with `credentialNeedsAllowlist`. Each host
     must pass the policy by a name rule for TCP to its port, or the Open mode of an engine machine; otherwise
     `credentialHostNotAllowed` names the host. Granting never changes the policy.
   - A grant also keeps its machine filtered: moving a Virtualization.framework machine with a grant, active or
     ended, from a limit to Open is refused with `openAccessWithCredentials`, which names its credentials, since its
     next start would be direct and the services would get the placeholders. The command line adds each one's revoke.
     Revoking them lets the change through; a narrower policy only takes away the routes of hosts it no longer allows.
   - A grant ends at a time (24 hours unless asked, 1 minute to 30 days), when the machine stops (a suspension keeps
     it), or never. Granting again renews it in its place with its placeholder. An ended grant stays, inactive, until
     it is revoked, so the proxy can say why it refuses its placeholder.
   - A grant, renewal, revoke and end are `MachineSettingChange` cases recorded in the machine's settings turn
     ([ADR-0045](0045-clipboard.md)), each a `credential` event of the machine that the audit trail keeps
     ([ADR-0098](0098-persistent-audit-trail-with-hash-chains.md)). Only osmatesd makes them: a client's setting change
     with one is refused, and so is a worker's `credential` event. osmatesd ends grants that last until the machine
     stops once its run ends.
   - A clone keeps the grants made for clones, with their placeholders and ends, whoever makes it; a throwaway run's
     clone too ([ADR-0033](0033-clones-and-runs.md)). A clone with the agent sandbox preset keeps none, even one made
     for clones ([ADR-0082](0082-workspaces-and-shares-on-virtualization.md) point 12), and neither does a
     Virtualization.framework clone made with Open access, whose runs are direct.
   - Each grant has a placeholder, `osm_` and 32 lower-case base32 characters (RFC 4648 6) of 160 random bits. It is
     not secret. Remote's tokens share the prefix and have 52 characters
     ([ADR-0150](0150-local-mcp-over-authenticated-http.md)).
   - `osmatesd` adds the placeholders and `NODE_EXTRA_CA_CERTS` to a program's start, `.startProcess`, which every
     surface that runs a program sends, only while the machine has an active grant; a variable the request sets
     stays, compared without case in Windows. A start sent again carries the environment of the first.
   - The requests are the app's and the command line's alone: no agent's session, paired Mac or worker sends one, and
     MCP has no tool for credentials. The trail records each with the credential's name, hosts, places and variable,
     and whether a value came, and keeps no failure's text of an add or a change.
5. **Path.** A filtered run's worker hands a TLS flow whose ClientHello names a host and port of one of the machine's
   grants to that machine's credential listener in osmatesd on 127.0.0.1, admitted by its source port. Values exist
   only in osmatesd, never in the worker or the guest.
   - A flow is diverted at its SYN, since once the Mac's TCP ends it nothing can move it: a SYN to an address the
     worker's own DNS answered for a granted host, on that host's port, whose policy allows it. The worker's relay
     reads the ClientHello, at most 16 KiB across segments and records. A hello naming a granted host and the flow's
     port goes to the machine's listener once `osmatesd` admitted the relay connection's source port, for that host,
     within 2 seconds; any other name goes on to where the guest connected, under the checks of a held hello for a
     flow a name rule allowed on 443 ([ADR-0086](0086-worker-enforces-network-egress-policy.md)). Both sides compare
     the hello's name without case or one trailing dot.
   - UDP to such an address on a granted host's port is refused in every mode, an allowlist's UDP rule for it too,
     with ICMP port unreachable and the reason `credential`, so that HTTP/3 falls back to TCP and its SYN comes to the
     relay. The filter doesn't read QUIC's hello, so another name at that address loses HTTP/3 as well. A UDP flow
     there that began before the routes ends when they come.
   - The worker's DNS answers HTTPS and SVCB queries (RFC 9460) for a granted host empty in every mode, since ECH
     would hide the name the relay reads.
   - The worker asks `osmatesd` for the machine's routes on each network its filter takes, naming the address its
     guest reaches the Mac at, and again after a rejoin; `osmatesd` sends them live as grants, the policy and the
     credentials change. Only the machine's current worker asks and admits.
6. **Authority.** One certificate authority for the Mac's user, its P-256 key permanent and not extractable in the login
   keychain, found among the login keychain's keys by its tag and label and never deleted. Each machine's listener
   serves a leaf the authority issues for that machine's hosts, with a CRL distribution point on the gateway's
   address. swift-certificates builds the certificates and swift-asn1 the CRL, signed by the `SecKey`, so `osmatesd`
   carries X509 and BoringSSL ([ADR-0151](0151-mac-pairing-and-remote-machine-control.md) point 12).
   - The certificate and the revocation list are `authority.cer` and `authority.crl` in `~/Library/Application
     Support/OSMates/Credentials`. A certificate that another key signed, or that ends within a year, is made again
     with the key. A list whose next update is not the certificate's end is made again, with its number raised.
   - A leaf has a P-256 key made in memory, each host's name in subjectAltName, extendedKeyUsage serverAuth, 30 days,
     the authority's key identifier and the distribution point `http://<gateway>:49152/osmates/authority.crl`, which
     the worker answers while the machine has routes. Port 49152 is in the dynamic range, which IANA never assigns
     (RFC 6335 6), so a `host` rule for a service on the Mac's port 80 still reaches it.
   - The listener serves the leaf then the authority, through `SecIdentityCreate` and
     `sec_identity_create_with_certificates`, with TLS 1.2 or later and ALPN `http/1.1`.
7. **Trust in the guest.** The agent's `trust/set` installs the authority: the local machine's `Root` on Windows, the
   distribution's anchors on Linux, and on macOS a file whose trust an administrator approves when the person asks.
   Programs OSMates starts get each active grant's placeholder under its variable and `NODE_EXTRA_CA_CERTS` naming
   the authority's file (`GuestTrustFile`).
   - `trust/set` takes `{approve}`, which only an install may carry, and answers `trusted`, `awaitingApproval` or
     `removed`; its bytes are one DER SEQUENCE of at most 16 KiB.
   - Linux writes the PEM to the first anchor folder whose tool it has: Debian's with `update-ca-certificates`,
     Fedora's with `update-ca-trust extract`, or Arch's `/etc/ca-certificates/trust-source/anchors` with
     `update-ca-trust`; without one it writes only `/etc/osmates/authority.pem` and answers `-32007`.
   - Windows removes the earlier `OSMates authority` from the local machine's `Root` through CryptoAPI before it adds
     the new one. It writes the PEM in `C:\ProgramData\OSMates`, where any user may make the folder first: the agent
     takes it only as a directory without a reparse point that SYSTEM or Administrators own, gives it a protected DACL
     in which only they write, and makes the file anew.
   - macOS reads the admin trust settings of the certificate itself (`SecTrustSettingsCopyTrustSettings`); with
     `approve` it runs `security add-trusted-cert` as root in the console user's session, `-32008` with no one signed
     in, and a removal of a trusted authority runs `remove-trusted-cert -d` there and then `delete-certificate -Z`
     with its SHA-256.
   - The worker installs on every agent connection, which covers an update and a revert, and when routes name an
     authority anew, and a program's start waits for that answer up to 30 seconds.
   - `osmates credential trust VM` sends the install with `approve`, and `--remove` is refused with
     `credentialsStillGranted` while the machine has a grant, active or ended; a guest that can't trust it gives
     `credentialTrustUnavailable`. `vm info` and `vm_info` report the last answer as the guest's claim.
8. **Requests.** HTTP/1.1 only. `CredentialSubstitution` is the pure rule: CONNECT gets 405; no `Host` or two, or one
   that is no host and port, 400; another host than the connection's, 421; an absolute-form target of the connection's
   https origin becomes origin-form, another 421, one with a user 400; asterisk-form only with `OPTIONS`. An ended
   grant's placeholder anywhere in the head gets 403. An active grant's placeholder is replaced only where its use
   puts it, filling the one field, the one Basic password or the one query parameter, percent-encoded; anywhere else
   it stays and is reported.
   - Requests are read as RFC 9112 has them, and refused with Proxy-Status (RFC 9209) and a reason that starts with
     `OSMates:`, then the connection closes: 400 for a bare CR or LF, a NUL or another control character, obs-fold,
     whitespace before a colon, Content-Length beside Transfer-Encoding, a repeated or malformed length, a coding
     other than chunked alone (501), an upgrade other than WebSocket, a head over 64 KiB or 100 fields (431); 505 for
     another version; HTTP/2's preface closes without an answer.
   - A placeholder outside its place goes on as it came, the body's and the trailers' too, and the response's
     Proxy-Status names where.
   - While the host has an active grant, a request goes on without `Range`, `If-Range` and `A-IM`, whether or not it
     carries the credential: a value cut in two by a part's edge would pass the scan of point 9. A server may ignore
     `Range` (RFC 9110 14.2), so the guest's program gets the whole answer with 200.
   - The service's connection is by the grant's name with the system's trust, TLS 1.2 or later, ALPN `http/1.1`, never
     over loopback, and its address passes the machine's address rules before a byte of the request goes; any failure
     is 502 with Proxy-Status.
9. **Responses.** Fields, bodies and trailers are scanned for every value granted on the connection's host, its
   percent-encoded forms in upper- and lower-case hex, and each Basic field the proxy wrote, and each match goes back
   to the guest's placeholder or field.
   - The status line carries the status's own reason, never the service's, and the proxy's own answers carry no text
     the service chose, such as a content coding's name: either could hold what the request sent.
   - The guest's connection fields, Alt-Svc and the framing are the proxy's own: a response body goes chunked to an
     HTTP/1.1 guest and up to the close to an HTTP/1.0 one, with its trailers. An empty body on a status that can
     have one carries `Content-Length: 0`, and a response to HEAD keeps the service's length. A content coding other
     than identity gets 502.
   - While the host has an active grant, a part that comes unasked, as 206 or 226 (RFC 3229) with a body, gets 502, and
     an answer goes on without `Accept-Ranges`.
   - Scanning holds back only a tail that could still begin a value. A WebSocket upgrade goes on without
     Sec-WebSocket-Extensions; the guest's frames pass as they came, and the service's messages are scanned across
     their frames and framed again.
   - The scan finds a value the service sends whole, in one of the forms above. It doesn't find one the service itself
     cuts, spreads over fields, answers or WebSocket messages, or writes in another form, such as base64 or JSON's
     escapes, nor one the service kept and sends once the grant has ended.
10. **Records.** Each request with a substitution, a misplaced placeholder or a refusal is a record in the machine's
    egress log, with no value. `osmatesd` hands its records to the machine's worker, whose egress log takes them in
    every mode, as the filter's own. A refusal is an `egressBlocked` event too.
11. **Interfaces.** `osmates credential add`, `list`, `change` and `remove`, `grant NAME VM [--for 1m..30d |
    --until-stop | --always] [--with-clones]`, `revoke NAME (VM | --all)` and `trust VM [--remove]`, each with
    `--json`. `vm info` and `vm_info` show grants from the configuration, never a value: `MachineInfo.credentials`
    lists the machine's grants, each with its credential's name, uses and variable. The app's pane comes later.
12. **Lifetimes.** A machine with grants gets its listener when its worker checks in or with its first grant while it
    runs; the listener goes when it stops or its last grant goes.
    - A machine gets a new listener on a new port when its hosts or its gateway change or its leaf ends within 7
      days; the old one takes nothing new and closes its connections after 120 seconds. A listener takes at most 256
      connections, and a connection closes after 120 seconds without a byte.
    - A timed grant's end applies at once, and `osmatesd` records it as `.endCredential` with an `ended` event.
    - A grant that ends, by its time, a revoke, the removal of its credential or of the host, or the machine's stop,
      also ends every exchange that used it: a WebSocket, a stream, an answer or a request on its way. The service's
      connection closes. A guest whose answer hadn't begun gets 403 with the reason an ended placeholder gets; one
      whose answer had begun loses its connection, without the last chunk that would make the answer look whole. The
      record's outcome is that refusal.
    - An exchange goes on when its grant is renewed, its credential gets a new value, or another grant ends.

## Consequences

- An agent in a guest uses a service with a token it never has; the value stays out of the guest, its transcript, MCP
  results, logs and the worker.
- The value goes only to its credential's hosts, and only from machines whose traffic OSMates filters. An open
  Linux or macOS machine needs Allowed Destinations Only, and its restart, before a grant, and keeps a limit until its
  grants are revoked.
- Anything in a granted guest can use the token within its scope while the grant lasts; tokens are scoped at the
  service and grants kept short.
- Until agents' permissions cover them, a program with a shell on the Mac can add credentials whose value it knows and
  grant existing ones. It can't read a value or point one at a host of its choice.
- A service that reflects requests in a form the scan doesn't know can give a guest the value: grant a credential
  only for hosts that don't.
- A guest can still send a service a login of its own, beside the granted one or instead of it, and so carry data to
  another account at a granted host. A token the service issues for the granted login is the guest's, and lasts as long
  as the service says, past the grant's end.
- A download from a granted host starts over instead of resuming, and a program that insists on parts fails there.
- Programs with a trust list of their own need the authority's file; clients that pin certificates, need HTTP/2 or
  speak only HTTP/3 fail on a granted host. One that tries HTTP/3 first gets port unreachable and goes on over TCP.
- On an engine machine with Open access, a program that looks up names itself, as with DNS over HTTPS, or a VPN in the
  guest reaches a granted host directly. The service then gets the placeholder and refuses it.
- While a machine has grants, a `host:49152` rule, or Open access to that port, reaches the worker's revocation list
  at the gateway's address instead of the Mac. The Mac's other addresses, such as its LAN address, still reach its own
  service there.
- A Keychain item another build cannot read stays in the Keychain and out of OSMates' lists.

## Alternatives

- An explicit HTTP proxy in the guest: every program needs proxy settings, and the gateway already sees the flows.
- Ending a machine's grants when it is set to Open: the person loses grants they didn't ask to revoke, and a later
  limit doesn't bring them back.
- Holding every new TLS flow of an Open machine with a grant to read its hello, which would catch names its own DNS
  looked up: every HTTPS connection of that machine would go through the worker's relay.
- Values in the worker beside the filter: the process that emulates devices for the guest would hold them.
- A certificate authority per machine: a new approval in each macOS guest, and no attack it stops, since each listener
  serves only its machine's hosts.
- A DER encoder of OSMates' own for certificates and the CRL, as [ADR-0025](0025-secure-boot-keys.md) has: Apple's
  swift-certificates and swift-asn1 are in the package already.
- One-label wildcards, request rules per credential, decoding compressed responses and HTTP/2: each adds parsing in
  osmatesd for what scoped tokens and identity encoding already cover.
- Refusing or removing a login of the guest's own on a granted host: container registries, OAuth and Git LFS answer the
  granted login with a token that the client sends next in `Authorization`, which looks the same as another account's.
  Refusing it breaks those clients, removing it gives them a false 401, and a rule narrow enough to spare them is
  passed by another scheme, field, query parameter or body.
- Refusing a request that asks for parts: a program that resumes a download fails, where the whole answer serves it.
- Joining parts for the scan: the proxy would keep what it gave each guest of each resource, which can change between
  two requests.
- Letting open connections outlive their grant: a WebSocket keeps the service signed in for as long as the guest
  sends.
- The revocation list on the gateway's port 80: a `host:80` rule for a web server on the Mac would stop reaching it
  while the machine has grants.

## Amendments

- This decision changes [ADR-0032](0032-agent-protocol-2.md): `trust/set` carries the credential authority's
  certificate, or none to remove it (point 7).
- This decision changes [ADR-0033](0033-clones-and-runs.md): a clone, a throwaway run's too, keeps only the grants
  made for clones (point 4).
- This decision changes [ADR-0035](0035-frames-events-and-input.md): the event `credential`, which only `osmatesd`
  records (point 4).
- This decision changes [ADR-0045](0045-clipboard.md): a grant, renewal, revoke and end are setting changes that
  `osmatesd` alone records in the machine's turn (point 4).
- This decision changes point 12 of [ADR-0082](0082-workspaces-and-shares-on-virtualization.md): the agent sandbox
  preset keeps no grant (point 4).
- This decision changes points 7 and 11 of [ADR-0086](0086-worker-enforces-network-egress-policy.md): the divert seam
  takes a granted host's TLS flows and the gateway's revocation port, and the worker's DNS answers a granted host's
  HTTPS and SVCB queries empty in every mode (points 5 and 6).
- This decision changes point 2 of [ADR-0098](0098-persistent-audit-trail-with-hash-chains.md): the `credential`
  event and the credential requests, recorded without a value (point 4).
- This decision changes [ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md): the fuzz targets
  `egress-credential-hello`, `credential-http-messages` and `credential-websocket-frames`.
- This decision changes point 12 of [ADR-0151](0151-mac-pairing-and-remote-machine-control.md): `osmatesd` carries
  X509, SwiftASN1 and BoringSSL for the authority (point 6).

- Amended by [ADR-0164](0164-free-pro-and-team-editions.md), and again on 2026-12-16: granting a credential, new hosts
  for one a machine holds and installing the authority need OSMates Pro; grants set keep serving in every edition, and
  adding, changing, revoking, ending and removing a credential never need it.
- Point 11's pane is built on 2026-11-10 ([ADR-0107](0107-agent-window-and-machine-access-settings.md) point 17):
  the library's Credentials and a machine's Settings > Agents add, change, grant, revoke and remove credentials and
  ask for the authority's trust through `CredentialService`, as the command line does, the value only from a secure
  field.
- Point 2 is amended by [ADR-0184](0184-ci-jobs-in-throwaway-clones.md) on 2026-11-12: osmatesd's CI runner pools
  read a credential's value too, and send it only to the GitHub API host one of its uses names, in that use's header.
