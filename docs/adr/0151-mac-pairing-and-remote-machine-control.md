---
status: proposed
date: 2026-11-04
---

# ADR-0151: The person's Macs pair on this network, and an agent on one drives another's machines with `osmates mcp --mac`

- Builds on [ADR-0150](0150-local-mcp-over-authenticated-http.md) for the helper,
  its life and its sessions, [ADR-0077](0077-agent-permissions-approvals-and-leases.md) for sessions, grants,
  questions and leases, and [ADR-0086](0086-worker-enforces-network-egress-policy.md)
  for the guests' way to the Mac.

## Context

- The person has more than one Mac and wants each to see the others' machines, answer their agents' questions and let
  an agent on one drive the machines of another. The decision of 2026-11-03 makes all direct access free: the
  same network, or the person's own VPN, without a server of OSMates' in between.
- A machine is untrusted, and its guest reaches the Mac's addresses: Virtualization.framework's NAT and the workers'
  vmnet networks put the Mac on a bridge in each, and before the loopback filtering of ADR-0153 XNU takes a guest's IPv6 to `::1` from any
  interface. ADR-0086's filter stands in front of every engine run and every Virtualization.framework run on an
  allowlist; a run in `open` mode reaches the Mac's other addresses.
- Network.framework's TLS server can require a client certificate and check it in a verify block, but has no optional
  one (SecProtocolOptions.h). Security makes no certificate; swift-certificates does, and takes in swift-crypto's
  `_CryptoExtras`, which builds BoringSSL. Keychain groups, the data protection keychain and the Secure Enclave need a
  provisioning profile in an app-like bundle (TN3137), which builds from source don't have.
- Accepting TCP needs no Local Network access; browsing Bonjour and connecting out to the local network do, and a
  LaunchAgent's are asked of the app it names in AssociatedBundleIdentifiers (TN3179).
- `osmatesd` never sends the helper a request: the helper long-polls `remoteHelperState`, and `osmatesd` wakes it
  through its Mach service (ADR-0150 point 3).
- A probe on this Mac on 2026-11-04 read what Network.framework gives an accepted connection before it starts: its
  remote endpoint, its local endpoint and the interface it came on (`currentPath`), so a filter can close it before the
  TLS handshake.
- A TLS identity check on this Mac on 2026-11-04, a Debug build signed Apple Development, keychain interaction off: the
  key and certificate made with SecKeyCreateRandomKey and swift-certificates serve TLS 1.3 from an `NWListener` and mTLS
  from an `NWConnection` with no profile (the host requires the client's certificate and pins it); a search of
  `kSecClassIdentity` by `kSecAttrLabel` returned the person's first identity (RSA, another label), and a delete of that
  class by label took every identity; a rebuild at the same path with the same designated requirement was refused the
  key (`CSSMERR_CSP_OPERATION_AUTH_DENIED`), since the key's access list names the program that made it, by path and
  requirement. The Developer ID half did not run (H5). With the dialogs off, the refusal is `errSecAuthFailed` at once;
  `SecKeychainSetUserInteractionAllowed` is the only switch for them, deprecated with the file-based keychain, since
  `kSecUseAuthenticationUI` covers an item's search and not the use of a key in a signature, which is what asks. vmnet's
  bridges (`bridge100` while a machine runs) are Ethernet-typed and none of the Mac's network services; Thunderbolt
  Bridge and Wi-Fi are; a VPN's `utun` is point-to-point.

## Decision

1. **Scope.** This Network, off until the person turns it on, in `osmates-remoted`: the Device listener on port
   7331, pairing, a paired Mac's events (its machines and questions) and `osmates mcp --mac`. Remote viewing will add `/v1/view`, viewing, input, Take Control, Resume Agent, End and Undo Agent Session, and start, stop and suspend
   from a paired Mac. The browser at the tailnet name and everything through OSMates' relay are outside this decision: no Tailnet or Public listener, no bridge port, no `<label>-d` dials.

2. **The Device listener.** While This Network is on, the helper listens on port 7331 of every interface, both
   families, through an `NWListener` it hands to swift-nio-transport-services, and advertises it on Bonjour as
   `_osmates._tcp` with the TXT record `v=1`, under the computer name macOS already announces.
   - TLS 1.3 with this Mac's device identity. A client certificate is required; the verify block takes a certificate
     that signs itself and whose key is a paired Mac's, or any such certificate while the pairing window is open.
   - Before TLS, while the accepted connection is unstarted, the peer filter closes it when its remote address is in a
     machine network's ranges, when it came on a machine network's interface or from a link-local address scoped to
     one, or when it reaches a loopback address from anywhere but loopback. A machine network's interface holds an
     address in a range `osmatesd` sent (its own networks' subnets and IPv6 prefixes, `machineNetworks` in the
     helper's state) or is vmnet's: none of the Mac's network services (SCNetworkInterfaceCopyAll), neither loopback
     nor point-to-point, holding the first address of a /24 under 192.168/16, the subnet vmnet gives a network whose
     subnet nobody asked for (vmnet.h), as Virtualization.framework's NAT and the workers' own networks are. The ranges
     of such an interface, its IPv4 subnet and its IPv6 prefixes, are closed too. A connection whose path
     Network.framework doesn't give is closed. Interface types are not filtered otherwise, so the person's VPN
     connects.
   - The listener starts with the machine networks of the state it starts from. When `osmatesd` makes a network, every
     machine that joins it waits, while This Network is on and a helper runs, until the helper asks for the state
     after the one that names it, which it does only once it followed that state; a helper counts from its hello, so
     one that starts meanwhile has the network in its first state. A helper that doesn't within 10 seconds fails the
     start with `remoteUnavailable`, since its listener may still take the network's peers; the next start tries
     again.
   - After TLS, HTTP/1.1 upgrades to a WebSocket on `/v1/pair`, `/v1/events` or `/v1/mcp`, within 10 seconds of the
     accept; any other request is 404, from a handler that leaves the pipeline before the WebSocket's first byte. At
     most 64 connections. The request carries `OSMates-Device-Protocol: 1`. A pairing's hello and reveal and an MCP
     connection's opening each come within 10 seconds; a connection whose key isn't paired closes when no window is
     open, unless it paired in it.
   - Each frame is checked before fragments are joined (RFC 6455 5.1 to 5.3): masked from a client, unmasked from a
     host, no reserved bit and no reserved opcode, else the connection closes with 1002. A connection reads only while
     less than 16 MiB of its frames wait for the route, and the socket a dial hands over reads only while less than
     its line limit waits, so a peer that writes without pause waits instead.
   - A port 7331 another program holds fails This Network alone: the helper reports it to `osmatesd`, which Settings
     and `osmates remote status` show, and Local goes on.

3. **The device identity.** The helper makes, the first time This Network or a dial needs it, a P-256 key with
   SecKeyCreateRandomKey and a self-signed certificate with swift-certificates (subject `OSMates device`, a random
   serial, 20 years, key usage digital signature, TLS server and client), both in the person's login keychain under
   the label `OSMates device`, with the helper on each item's access list. No keychain group, data protection keychain
   or Secure Enclave, so the key is not bound to the hardware. Its fingerprint is the SHA-256 of its
   SubjectPublicKeyInfo, which `osmatesd` keeps from the helper's hello for `osmates remote status`; both Macs show its
   first 16 hexadecimal digits beside a code. The login keychain's identity search ignores a label, so the helper reads
   every identity with its attributes and takes only the one under its label whose certificate signs itself with a
   P-256 key. No query of the helper's deletes, since the file-based keychain ignores attributes of a query (on
   2026-11-04 a probe's delete by identity and label took every identity the person had): before it makes a key, or
   makes a new one, it reads every certificate and key with its attributes, keeps in code only a certificate under its
   label with that label alone as subject and issuer, signed by its own P-256 key, and a key whose label and
   application tag are both its own, and deletes each by its reference (`kSecValueRef`). `kSecClassIdentity` never
   reaches `SecItemDelete`.
   - The helper turns the keychain's dialogs off for its whole process, with `SecKeychainSetUserInteractionAllowed`,
     deprecated since macOS 10.10 and still the only switch the file-based keychain has for the use of a key: it runs
     in the background and never waits on a dialog. It signs once with the key before it serves, so a keychain that
     would ask says so then, not in a handshake. After a refusal This Network doesn't listen, its setting stays on,
     and `osmates remote status` (`deviceKey`: `needsPermission`, `denied`, `missing` or `unreadable`) and Settings >
     Remote say why: a build whose signature differs from the one the key allows, as after a build from source or a Debug
     rebuild , or a locked keychain, needs the person; a key gone from the keychain, or not the one
     `devices.json` knows, is missing, and none is made in its place, since every paired Mac pins it. A dial the key
     refuses fails with the same reason and sets the same `deviceKey`, This Network on or off, so a Mac that only
     connects out offers Allow… and New Device Key… too; a dial that connects, an allow and a listener that listens
     clear it.
   - Allow… (`osmates remote key allow`) puts an ask in the helper's state; the helper reads the key once with the
     dialogs on, in the person's session, off the path that follows the state, and no other read starts meanwhile.
     Always Allow there lets that build use the key from then on; the key and every pairing stay. New Device Key…
     (`osmates remote key new`) says first that every paired Mac must pair again, then the helper makes a new key and
     certificate in place of the old, and `osmatesd` drops every pairing, both ways, ending the paired Macs' sessions
     as an unpairing does. An update that keeps the designated requirement, as an official build's does, is expected
     to keep the key with no dialog: H5 measures it on a Developer ID build.

4. **Pairing.** Numeric comparison with commitments and a typed code.
   - On the host, Settings > Remote > Pair a Mac... or `osmates remote pair` opens a window of 5 minutes, 5 tries and
     one Mac at a time. On the other Mac, File > Connect to Mac... lists Bonjour's `_osmates._tcp` and takes a name or
     an address typed by hand, such as a VPN's; `osmates remote pair --to <address or name>` does the same without a
     screen.
   - Inside TLS, the other Mac sends its name and SHA-256 of a 32-byte nonce; the host answers its own nonce and name;
     the other Mac reveals its nonce, which the host checks against the commitment. Both compute six digits from
     SHA-256 of `osmates-pair-1`, the host's SPKI, the other Mac's SPKI and both nonces, each from the keys TLS showed
     it. A party in between has keys of its own on each side and committed before it saw the other nonce, so the codes
     match by chance only.
   - The other Mac shows the code; the person types it on the host, in the sheet or at `osmates remote pair`'s prompt.
     Only then does the host keep the other Mac's key, name and an id of its own in `devices.json`, and answer
     `paired` with the name it kept. 5 wrong codes end the window; a Mac that leaves gives it back to the next.
   - The other Mac keeps the host's key, name and address only after its person confirms there that the host said it
     paired with this Mac's name. If the person says no, the host takes the key off again. Without this step, a party
     that failed at the host could still tell the other Mac it paired.
   - Codes and nonces are kept nowhere and recorded nowhere.

5. **Outgoing connections and sockets.** The other Mac's own helper makes every outgoing device connection, so the app
   parses no other computer's bytes.
   - The app or the CLI asks `osmatesd` with `connectRemoteMac`: an address to pair with, or a paired Mac and the route
     `events` or `mcp`. `osmatesd` puts a dial in the helper's state, with the host's pinned fingerprint unless it
     pairs, wakes the helper if it doesn't run, and waits up to 30 seconds.
   - The helper connects with its device identity, pins the host's key, upgrades to the route and speaks the device
     protocol. It makes a socket pair, keeps one end and hands the other back in a request of its own, `remoteDialed`,
     whose attachment `osmatesd` accepts only as a socket and hands on in its reply, under ADR-0084 point 10's rule.
   - On that socket the app and the CLI read only lines the helper parsed and wrote again: pairing progress, events,
     answers; for MCP, lines the helper passed on unread past its check.
   - The helper waits 10 seconds for a route's first message from the host, as the host does for the other Mac's, and
     for a pairing's answer as long as the host's window lasts. A pairing hands its socket over first, so the sheet or
     the command that closes it ends the dial. A dial `osmatesd` stopped waiting for leaves the helper's state, which
     cancels it unless it began to hand over its socket, and `osmatesd` refuses its late answer.
   - The helper runs while something is on, while `osmatesd` waits for a dial or the person's ask of the device key,
     and while a connection a dial made or that ask runs; it exits 0 once none is left.

6. **`osmates mcp --mac <Mac>`.** An agent session on the paired Mac, as `osmates mcp` is one on this Mac.
   - The CLI asks `osmatesd` for the `mcp` route; `osmatesd` finds the program above the CLI as it does for `osmates
     mcp` and puts it in the dial with `--profile`. The CLI then copies lines between standard input and output and
     the socket, unread.
   - The other Mac's helper passes on, each way, only frames that are one line of UTF-8 JSON within 16 MiB.
   - The host's helper opens an agent session with the credential `device(<Mac>, <client>)` on `.remote`: one a
     command, era `stdio`, transport `device`, listener `device`, its origin naming the Mac. Its client is keyed
     `remote:<Mac id>:<that client's key>`, named `<client> on <Mac>`, and keeps the kind the other Mac found, so its
     durations are no longer than that kind allows there; a guest's or a token's client is refused. Its profile is
     `--profile`, full by default, bounded by the host's profile for that client. Grants, questions, leases, the
     session's snapshot, the trail and recordings are the host's.
   - The host serves it with one `MCPServer` in stdio's mode, made as `MCPEndpoint.sessionServer` makes them: no file
     of the host is opened, and no clone binds to it (ADR-0150 point 5).
   - When the command's input ends, the other Mac closes the connection as done (WebSocket close 1000); the host lets
     the running calls answer, then the session ends with its leases. The other Mac's helper that drains or exits
     closes it as going away (1001), never as done, and its own close or the process's end is a cut to the host. A
     connection cut otherwise keeps the session 2 minutes in the host's
     helper, with what its server answered meanwhile up to 64 MiB; the CLI asks again with the session id the first
     connection gave and takes it back, else the session ends with its leases. 30 minutes without a line ends it. On
     one Mac paired with itself one helper is both sides, so its restart checks the host's keep only; a restart of the
     dialing Mac's helper alone needs a host that runs on its own, another Mac or a macOS guest.
   - Each connection that takes a session back holds it under a later number, one connection at a time, and what an
     earlier connection's end does after that changes nothing. A session that ends otherwise than by its input, past
     the 64 MiB, its 2 minutes or 30 minutes idle, an unpairing, ends in `osmatesd` at once, its calls cancelled,
     without waiting for them.
   - A hand-over carries the client the other Mac found, its kind, name, organization, signer and reported name, so
     the next `osmatesd` opens the session as that client with its durations; one whose client it can't name ends.
   - The host's helper hands `osmatesd` the lines that make the session's server again (its initialize, log level and
     subscriptions) whenever they change, before the answer that changed them goes out, so a helper that goes at once
     still leaves a session the next one can take back initialized. An update drains the session to `osmatesd` in
     `remoteHandoff`, as ADR-0150 point 9 does: its calls get 5 seconds to answer and those still running are answered
     with why; the handoff carries the answers the command hasn't had, sent first by the next helper, and the lines
     that came meanwhile. The CLI's next connection takes it back from the next helper.
   - Each request of a session declares network client activity at most every 10 seconds (ADR-0150 point 10), and so
     do a pairing's messages and a paired Mac's answers; the host's own reads for a Mac's events don't.
   - `osmates mcp install <agent> --mac <Mac>` registers `osmates mcp --mac <Mac>` beside the local server, named
     `osmates-` and the Mac's name or id in lowercase letters, digits and hyphens. Two names can give one entry name
     (`Mac A` and `Mac-A`, or names without Latin letters): an entry of that name for another Mac, or a server OSMates
     didn't register, stays, and install and uninstall say whose it is; the Mac given by its id gets a name of its own.
     Uninstalling a Mac's entry takes that entry and the tools its agent cached for it, nothing of the local server's.

7. **A paired Mac is the person, within limits.** Its `/v1/events` connection gets the host's machines with their state
   and who drives them, when they change, and the person's questions as `approvals` gives them, every change oldest
   first in events of at most 64, the next read after the last one sent; its answers come back on the same connection.
   Each connection starts with every question the host still has, then `caughtUp`: an open question the other Mac
   showed that the host no longer has, after a long time away or the host's restart, leaves the sheet and its
   notification there. A Mac taken off Remote Macs takes its notifications along.
   - The host's helper asks `osmatesd` with `asDevice(<Mac>, <request>)`, which `osmatesd` serves as the caller
     `device`, only for `library`, `approvals` and `answerApproval`, only while the Mac is paired, and records by the
     Mac. Anything else is `deviceNotAllowed`.
   - On the other Mac, the library's sidebar lists Remote Macs, each with whether it can be reached and its machines'
     state and who drives them, read only. A paired Mac's question comes as the same sheet, titled with that Mac's
     name, and as a notification while the app runs, as this Mac's own do (ADR-0077 point 7): active without the
     library, the app opens it; the notification's click opens `osmates://mac/<Mac id>/approval/<question id>`, which
     brings the library back with that Mac's question in front, and its Don't Allow answers through that Mac. Like a
     question's own link, the link only brings it forward. A host without a screen is answered so.

8. **Unpair.** On the host, Settings or `osmates remote unpair` takes the Mac off: its connections close, its agent
   sessions end with their leases, and its clients' grants, refusals and profiles go. On the other Mac, Unpair takes
   the host off Remote Macs.

9. **Versions and errors.** Each upgrade carries the device protocol's version. A host on another version answers with a
   refusal that names its own, and the other Mac says which of the two to update: `deviceProtocolMismatch`, with the
   Mac's name. A pairing's progress carries the refusal with its code, so the sheet and `osmates remote pair --to`
   explain it as the error it names. A Mac that isn't paired, or asks what it may not, gets `deviceNotAllowed`. Both are
   ServiceError cases with their codes and explanations.

10. **Surfaces.** Settings > Remote gains This Network: the switch, whether it listens on 7331, This Mac's Key and Pair
    a Mac...; and Paired Macs, both kinds, with Unpair.... File > Connect to Mac... in the library, whose list of nearby
    Macs comes from a `NearbyMacs` port the app's composition root gives `BonjourNearbyMacs`.
    `osmates remote set network on|off`, `devices` (`--json`), `pair`, `pair --to`, `unpair`, `key allow` and `key new`
    (`--json`); `remote status` says This Network's state, this Mac's key and, when the key needs the person, why.
    Settings > Remote offers Allow… and New Device Key… then, This Network on or off. Connect to Mac…'s Cancel, or
    another Mac chosen, makes a connection still being made stale: it is closed unread when it comes, and neither it
    nor its failure changes the sheet. The app's Info.plist names `_osmates._tcp` in
    NSBonjourServices and its Local Network text covers the person's Macs; a local-network attribution check reads which
    app macOS names when the helper connects out.

11. **The trail.** `osmatesd` records a pairing by the reply of the code typed, a Mac kept by the other Mac, an
    unpairing and each paired Mac's connection's start and end, by the Mac's id, name and fingerprint; the end of a
    connection an unpairing closed is recorded as the Mac it began as, once. A device session's `session` record names
    the Mac too. Codes and nonces never.

12. **Code and release.** Everything is in this repository. `OSMatesRemote` gains the Device listener, the dialer, the
    device protocol's routes and the keychain identities, with NIOWebSocket, X509, SwiftASN1 and Crypto; only
    `osmates-remoted` links it. `DeviceMCPSessions` is in `OSMatesMCP`, the relay of `--mac` in `OSMatesClients`, the
    line socket in `OSMatesPlatform`, which the helper's composition root hands `DeviceDialing` as a `LineChannel`,
    the rules in Domain and Application. swift-certificates 1.9.0, swift-asn1 1.7.4
    and swift-crypto 3.15.1 are pinned; X509 still takes in `_CryptoExtras`, so BoringSSL at the commit swift-crypto
    vendors is a component of its own. `make release` checks that the app, `osmatesd`, the worker and `osmates` carry
    none of NIOWebSocket, X509, SwiftASN1 or BoringSSL, and that no Release binary carries `OSMATES_REMOTE_TEST_`.
    A Debug helper reads `OSMATES_REMOTE_TEST_OUTGOING_IDENTITY` and `OSMATES_REMOTE_TEST_OUTGOING_NAME`, which give
    its dials a second identity and name, so that one `osmatesd` pairs with itself over 127.0.0.1 or its LAN address.

13. **Threat model and fuzzing.** New boundaries: other computers on the network or the person's VPN to
    `osmates-remoted` (TLS, then pairing frames, events, answers and MCP lines), a paired host to the other Mac's
    helper, the helper to the app through `osmatesd`'s socket, and paired Macs to `osmatesd` within decision 7's set.
    The helper runs without App Sandbox (ADR-0150 point 2), so a fault in it reaches the person's account and the
    keychain items it owns. The fuzz targets `pairing-message` and `device-message` run the frames of each route.
    A paired Mac's questions are answered in that Mac's app alone, never by a command, as ADR-0077 point 1 has it for
    this Mac's: an agent at a terminal of the other Mac could otherwise answer its own.

14. **Reachable.** The host has to be logged in, awake and on the network: a LaunchAgent runs only in a login session,
    and the helper holds no sleep assertion. A machine's Keep Mac Awake keeps an idle Mac up (ADR-0109 point 10).

## Consequences

- Two of the person's Macs pair once, with a code typed on one and a confirmation on the other; afterwards neither
  asks again, and either can unpair.
- An agent on a laptop drives the machines of a Mac Studio in the next room or behind the person's VPN, asked about
  and held to what the person allows on the Studio; the Studio's questions can be answered on the laptop.
- macOS asks once on each Mac whether OSMates may use the local network. A Mac that says no reaches others only by an
  address it can route to without that permission, and lists none on Bonjour.
- A guest never reaches the Device listener's TLS: a machine network's peers and interfaces close before it.
- The key is in the login keychain, not the hardware: a program of the person's account can ask the keychain for it,
  and the keychain asks first. A login keychain set to lock stops This Network until it is unlocked.
- A build from source, or a Debug build, asks once after each rebuild: This Network waits until the person chooses
  Allow… and Always Allow, and the pairings stay. Whether an official build's update keeps the key without asking is
  H5's to measure.
- Nothing here is through a server of OSMates': no account and no price.

## Alternatives

- Filtering by interface type: it would close the person's VPN, which is an allowed connection.
- Waiting for TLS to see who connects: a guest's bytes would reach the handshake.
- A PIN shown on the host and typed on the other Mac: the host is the one that keeps a key, so the person types on it.
- Pairing without the other Mac's confirmation: a party that failed at the
  host could still make the other Mac keep its key.
- The app making outgoing connections itself: it would parse another computer's bytes and link SwiftNIO.
- A new key made by itself when the old one is refused or gone: every paired Mac pins the old one, so the person
  would find each pairing broken without being asked.
- A session per WebSocket for `--mac`, or one shared by every command of a Mac: each `osmates mcp` process is one
  session, and so is each `--mac` command.

## Amendments

- 2026-11-09, [ADR-0160](0160-proxy-credentials.md): point 12. `osmatesd` links swift-certificates and swift-asn1 for
  the credential authority's certificates and revocation list, so it carries X509, SwiftASN1 and, through
  `_CryptoExtras`, BoringSSL; its TLS stays Network's and Security's. `make release` checks that the app, the worker
  and `osmates` carry none of them, and that only `osmates-remoted` carries SwiftNIO.
- This decision builds on [ADR-0101](0101-recording-and-exporting-agent-sessions.md) and [ADR-0130](0130-api-versioning-and-published-json-schemas.md).
- This decision changes points 1, 3, 6, 8, 9, 11 and 12 of [ADR-0150](0150-local-mcp-over-authenticated-http.md):
  This Network adds remote access; the helper's state carries the paired Macs, the pairing window, the machine
  networks and the dials; `devices.json` beside the settings; a session's credential is a token or a paired Mac;
  the 2-minute keep, drain and resume apply to both; NIOWebSocket and swift-certificates join the helper; a new
  boundary;
- This decision changes points 1, 2 and 7 of [ADR-0077](0077-agent-permissions-approvals-and-leases.md): a paired Mac's command opens an
  agent session on the `.remote` service; its client is the program the other Mac found, keyed under that Mac; a
  paired Mac answers questions in a sheet of its own;
- This decision changes points 2 and 3 of [ADR-0098](0098-persistent-audit-trail-with-hash-chains.md): the actor
  `device`, and a device session's records naming the Mac by id, name and fingerprint;
- This decision changes points 4 and 15 of [ADR-0093](0093-daemon-updates-restore-running-machines.md):
  `remoteHandoff` carries device sessions, by their Mac, client and profile;
- This decision changes point 10 of [ADR-0084](0084-port-forwards-through-the-guest-agent.md): a socket goes from the helper through
  `osmatesd` to the CLI or the app, under the same rule;
- This decision changes point 3 of [ADR-0012](0012-mcp-server.md): MCP also runs as lines between two Macs' helpers;
- This decision changes points 8 and 11 of [ADR-0036](0036-mcp-surface.md): `--mac` keeps `--profile`, and `osmates mcp install --mac`
  registers a server of its own name;
- This decision changes point 6 of [ADR-0033](0033-clones-and-runs.md): a device session binds no clone;
- This decision changes [ADR-0130](0130-api-versioning-and-published-json-schemas.md): `osmates remote
  devices --json` with its schema, `remote set network`, `remote key allow` and `remote key new` with `--json`,
  `deviceKey` in `remote status`, and the codes `deviceNotAllowed` and `deviceProtocolMismatch`;
- This decision changes [ADR-0006](0006-project-structure-and-tooling.md) and [ADR-0087](0087-open-source-notices-and-sbom.md):
  swift-certificates, swift-asn1, swift-crypto and BoringSSL join the package and the SBOM, linked only into
  `osmates-remoted`;
- This decision changes [ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md): the fuzz targets `pairing-message` and
  `device-message`.
- Points 4, 7 and 10 are amended by
  [ADR-0155](0155-library-window-and-shared-engine.md)
  (2026-11-07): File > Connect to Mac… and the library's sheet are gone; the other
  Mac's side is Settings > Remote > Paired Macs > Connect to a Mac…, beside Pair a Mac…, and both sheets live in
  `OSMatesInterface/Settings` (`ConnectToMacSheet`, `PairingSheet`) with words that say which Mac shows the code and
  which types it. Both ends ignore in the sheet an answer that comes after it closed: closing Connect to a Mac… ends the
  attempt, and a confirmation that could not be sent says so. On the host, `PairingModel.closeWindow` waits for a
  code already sent and closes the window after it, so a close ignores that code's answer but can't undo the pairing
  it made: `RemoteSessions.typePairingCode` has saved the Mac, and only Unpair takes it off. The guide tells the person
  to check Paired Macs. Remote's
  sections are This Mac, This Network, Paired Macs and Tokens, a paired Mac's row saying which way it connects and its
  key. Point 7: a paired Mac's question shows in the Agent Question window of the Mac the person is at, "On “Mac
  mini”", listed under Permissions > Waiting for You after this Mac's own, and its notification's click opens that
  window, not a sheet.
- Point 1 is amended by [ADR-0174](0174-remote-view-and-control.md) on 2026-11-10: viewing and driving a paired
  host's machines, `/v1/view`, Take Control, Resume Agent and Sign In from a paired Mac are its decision. The device
  protocol gains the view's binary messages, fuzzed as `view-message`.
- Points 1 and 7 are amended by [ADR-0174](0174-remote-view-and-control.md) on 2026-11-11: the browser at the tailnet
  name is its decision. A passkey is a device beside the paired Macs in `devices.json`, `asDevice` serves it the same
  set, `osmates remote devices` lists it and `unpair` removes it.
- Points 1, 2, 5 and 7 are amended by [ADR-0174](0174-remote-view-and-control.md) on 2026-11-11: the Device listener
  upgrades `/v1/view?machine=<name or id>` too. Its WebSocket carries the host's one text frame, `opened` or
  `refused`, then binary view messages only, and the host reads the worker's only while less than 9 MiB waits to be
  written. `connectRemoteMac` takes the route `view(machine:)`, and the dialing helper hands the app a socket of the
  view messages it parsed. A paired Mac's set through `asDevice` gains `openRemoteView` and `signIn`, and its
  `/v1/events` takes `signIn` and answers `signedIn`.
- Point 7 is amended by [ADR-0174](0174-remote-view-and-control.md) on 2026-11-11: a paired Mac's set gains
  `personControl`, its window's Take Control and Resume Agent, recorded by the Mac. Its `/v1/events` takes `control`
  with the machine and the change and answers `controlled` with what came of it. Remote Macs opens a running or paused
  machine in a window of the other Mac.
- Points 1 and 7 are amended by [ADR-0174](0174-remote-view-and-control.md) on 2026-11-11, as point 1 planned: a
  paired Mac's set through `asDevice` gains End Agent Session (`personControl` with `end`), `undoAgentSession`,
  `startMachine`, `stop` and `suspendMachine`, each recorded by the Mac, and `sessionUndo`, a read the trail leaves
  out. Its Start opens no window on the host, its Shut Down is never a forced stop, a discarded memory or a workspace
  let go, and a passkey asks for none of them. Its `/v1/events` takes `sessionUndo`, `undoAgentSession` and `power`
  and answers `sessionUndo`, `undone` and `powered`.
- Point 7 is amended by [ADR-0174](0174-remote-view-and-control.md) on 2026-11-11: a paired Mac's listing of the
  machines names each one's engine, so the other Mac's Send Keys offers what that engine takes.
- Point 7 is amended by [ADR-0175](0175-accelerated-linux-input-through-the-agent.md) on 2026-11-11: the listing also
  says whether a machine has 3D acceleration, so the other Mac's Send Keys offers such a Linux machine every key.
- Point 7 is amended by [ADR-0174](0174-remote-view-and-control.md) on 2026-11-12: a passkey asks for a paired Mac's
  whole set, recorded by the passkey, through the page's routes at the tailnet name, under the same rules.
- Point 1 is amended on 2026-11-11: OSMates runs no relay, and there is no Remote plan
  ([ADR-0164](0164-free-pro-and-team-editions.md)). Nothing goes through a server of OSMates': no Public listener, no
  bridge port and no `<label>-d` dials. A paired Mac reaches the host on the same network or through the person's own
  VPN, in every edition.
- Point 6 is amended on 2026-11-28, as [ADR-0012](0012-mcp-server.md) point 3 is: when the command's input ends, the
  host gives the running calls 60 seconds, then answers each one still running with JSON-RPC's -32603, and the session
  ends with its leases. Before, a call `osmatesd` never answered kept the session for good.

Tests: `pairing-message`, `device-message`, `PairingModelTests`, `AgentsRemoteWordsTests.aPairedMacSaysWhichWayItConnectsAndItsKey`, `AgentQuestionsTests`, `AgentsRemoteScreenshots`, `RemoteSettingsUITests.testConnectToAMacIsInRemote`, `PairingUITests`, `AgentQuestionUITests.testAPairedMacsQuestionWaitsWhileThePersonChecksActivityAndRevokes`, `PairingTests`, `ListenerPeerTests`, `RemoteDeviceSessionsTests`, `DeviceProtocolTests`, `DeviceMCPSessionsTests`, `RemoteMCPRelayTests`, `RemoteHelperNetworkTests`, `RemoteDeviceAuditTests`, `RemoteMacsModelTests`, `RemoteSettingsModelTests`, `VmnetNetworkProviderTests.everyRequestWaitsForTheCloseOutAndOneThatFailedRunsAgain`, `IfconfigTextTests`, `DeviceKeychainTests`, `RemoteCommandOutputTests`, `RemoteCommandOutputTests.pairedMacsOutputsMeetTheirSchemas`, `UpdateBootstrapTests.everyMessageMatchesTheFixture`, `DaemonRequestAuditTests`, `ReleaseRemoteTests`, `ComponentManifestTests`, `RemoteSettingsUITests.testTurningOnEachPartShowsItsState`, `PairingUITests.testTypedCodePairsTwoAppInstances`, `MenuBarUITests.testAPairedMacsQuestionsLinkWithTheLibraryClosedOpensTheLibrary`, `DeviceListenerTests`, `LineSocketTests.aReaderThatDoesNotTakeLinesStopsTheReading`, `RemoteDeviceAuditTests.aConnectionThatAnUnpairingClosedEndsInTheTrail`, `NearbyMacsModelTests`, `RemoteHelperNetworkTests.aDialOsmatesdStoppedWaitingForIsCancelledAndTheHelperExits`, `ClientRegistrarTests`, `ClaudeSearchTests.anotherMacsEntryIsLeftToIt`, `IntegrationTests.RemotePairing.anAgentOnThePairedSideDrivesALinuxMachineThroughMac`, `IntegrationTests.RemotePairing`, `PairingModelTests.aCloseBeforeTheWindowOpensClosesItOnceItOpens`, `PairingModelTests.aLateOpenLeavesAWindowOpenedAgain`, `PairingModelTests.anOpenAfterACloseWaitsForTheClose`, `PairingModelTests.aCodeAnsweredAfterACloseChangesNothing`, `PairingModelTests.aConfirmationThatIsNotSentSaysSo`, `PairingModelTests.aStatusAnsweredLateChangesNothing`, `PairingUITests.testConnectToAMacShowsTheCodeToTypeThere`, `PairingUITests.testPairAMacTakesTheCodeTheOtherMacShows`, `PairingUITests.testEscapeEndsAPairingThatHasBegun`, `PairingTests.matchingCodesWhenNoOneIsInBetween`, `PairingTests.differentKeysOnEachSideGiveDifferentCodes`, `PairingTests.revealMustMatchTheCommit`, `PairingTests.hostNeedsTheTypedCodeOfTheOtherMac`, `PairingTests.windowClosesAfter5MinutesOr5Tries`, `PairingTests.pairingMessagesAreStrict`, `ListenerPeerTests.machineNetworkPeersAndInterfacesCloseBeforeTLS`, `ListenerPeerTests.aVPNInterfaceIsNotFiltered`, `ListenerPeerTests.thePersonsOwnNetworkInVmnetsRangeStaysOpen`, `RemoteDeviceSessionsTests.aPairedMacsCommandIsAnAgentSessionOfItsClientOnThisMac`, `RemoteDeviceSessionsTests.durationsAreNoLongerThanTheClientsKindAllowsOnTheOtherMac`, `RemoteDeviceSessionsTests.unpairingEndsSessionsLeasesAndGrants`, `RemoteDeviceSessionsTests.survivesAHelperRestartFor2Minutes`, `RemoteDeviceSessionsTests.aCutSessionNotTakenBackEndsWithItsLease`, `RemoteDeviceSessionsTests.drainHandsMCPStateOverAndTheNextHelperResumes`, `RemoteDeviceSessionsTests.thisNetworkOffEndsThePairedMacsSessionsAndNoTokens`, `RemoteDeviceSessionsTests.theHostKeepsAKeyOnlyOnceThePersonTypesItsCode`, `RemoteDeviceSessionsTests.aMacThatLeavesGivesTheWindowBackAndAClosedWindowAnswersItsAsk`, `RemoteDeviceSessionsTests.theOtherMacKeepsTheHostOnceByItsKey`, `RemoteDeviceSessionsTests.aDialHandsTheHelpersSocketToWhoAsked`, `RemoteDeviceSessionsTests.aDialFailsWithWhatTheHostSaid`, `RemoteDeviceSessionsTests.theHelpersHelloRecordsThisMacsKey`, `RemoteDeviceSessionsTests.aHandedSessionOpensInTheNextOsmatesdAsItsClient`, `RemoteDeviceSessionsTests.aKeyThatNeedsThePersonIsAllowedWithTheSameKeyAndPairings`, `RemoteDeviceSessionsTests.aNewKeyDropsEveryPairingAndThePairedMacsSessions`, `RemoteDeviceSessionsTests.aRefusedOrUnansweredAskChangesNothing`, `RemoteDeviceSessionsTests.aHelperThatNeverFollowsFailsTheStart`, `RemoteDeviceSessionsTests.aMacThatOnlyConnectsOutRecoversItsKeyWithThisNetworkOff`, `RemoteDeviceSessionsTests.theProfileThisMacSetsForAPairedMacsClientBoundsItsSessions`, `DeviceProtocolTests.matchingCodesPairBothMacsOnceBothPeopleSaySo`, `DeviceProtocolTests.theOtherMacsNoTakesTheKeyOffTheHost`, `DeviceProtocolTests.aMacThatLeavesBeforeTheCodeEndsItsAsk`, `DeviceProtocolTests.outsideAWindowAndOnAnotherVersionNothingPairs`, `DeviceProtocolTests.aPairingWithAnotherVersionSaysWhichMacToUpdate`, `DeviceProtocolTests.aPairedMacSeesMachinesAndQuestionsAndItsAnswersGoBackByTheMac`, `DeviceProtocolTests.anUnpairedMacGetsNoEvents`, `DeviceProtocolTests.aCommandsLinesReachItsSessionOnTheHostAndItsAnswersComeBack`, `DeviceProtocolTests.aCutConnectionLeavesTheSessionForTheCommandToTakeBack`, `DeviceProtocolTests.aDialingHelperThatGoesLeavesTheHostsSessionForTheCommand`, `DeviceProtocolTests.framesThatAreNotOneLineOfJSONStopAtTheHelper`, `DeviceMCPSessionsTests.eachCommandIsASessionInStdiosModeWithItsOwnProfile`, `DeviceMCPSessionsTests.endsAfter30MinutesWithoutARequest`, `DeviceMCPSessionsTests.aCutSessionKeepsItsAnswersForTheCommandWithin2Minutes`, `DeviceMCPSessionsTests.theCommandsEndLetsItsCallsAnswerThenEndsTheSession`, `MCPSilentDaemonTests.finishAnswersACallOsmatesdNeverAnswers`, `DeviceMCPSessionsTests.drainHandsMCPStateOverAndTheNextHelperResumes`, `DeviceMCPSessionsTests.sessionsOsmatesdNoLongerHasEnd`, `RemoteMCPRelayTests.linesGoBothWaysAndTheInputsEndEndsTheSession`, `RemoteMCPRelayTests.aCutConnectionTakesTheSessionBackAndSendsWhatWaited`, `RemoteMCPRelayTests.aMacThatRefusesTheSessionEndsTheCommandWithWhy`, `RemoteHelperNetworkTests.thisNetworksListenerFollowsTheSettingAndOsmatesdsState`, `RemoteHelperNetworkTests.aHeldPortFailsThisNetworkAloneAndLocalGoesOn`, `RemoteHelperNetworkTests.helperExitsWhenNothingIsOnOrOsmatesdIsSilent`, `RemoteHelperNetworkTests.aKeyThatNeedsThePersonWaitsForAllowWithoutHoldingTheHelper`, `RemoteHelperNetworkTests.aKeyAskWithThisNetworkOffStartsNoListener`, `RemoteDeviceAuditTests.sessionRecordsCarryTransportConnectionAndAddress`, `RemoteDeviceAuditTests.eachConnectionsStartAndEndAreTheMacs`, `RemoteDeviceAuditTests.devicesChangesAreRecordedByDevice`, `RemoteDeviceAuditTests.noTokenNonceCodeCookieOrChallengeInTheTrail`, `PairingModelTests.aRefusalIsExplainedByItsCode`, `PairingModelTests.aConnectionOrFailureThatComesAfterCancelOrAnotherJoinChangesNothing`, `RemoteSettingsModelTests.turningOnEachPartShowsItsState`, `RemoteSettingsModelTests.aKeyThatNeedsThePersonOffersAllowThenANewKey`, `RemoteSettingsModelTests.aKeyThatNeedsThePersonIsOfferedWithThisNetworkOff`, `DeviceKeychainTests.aRefusalWithTheDialogsOffNeedsThePersonAndWithOneShownIsTheirNo`, `DeviceKeychainTests.noReadStartsWhileThePersonsDialogShows`, `DeviceKeychainTests.onlyTheCertificatesAndTheKeyTheHelperMadeAreDeleted`, `DeviceListenerTests.eachRouteUpgradesAndCarriesFramesBothWays`, `DeviceListenerTests.goingAwayCutsTheSessionAndDoneEndsIt`, `DeviceListenerTests.whatIsNoRouteGets404`, `DeviceListenerTests.aPairingConnectionClosesAtItsDeadlineOrTheWindowsEnd`, `DeviceListenerTests.framesRFC6455ForbidsCloseTheConnectionWithAProtocolError`, `DeviceListenerTests.aBacklogPausesReadingUntilTheReaderCatchesUp`, `DeviceMCPSessionsTests.aSupersededConnectionNeitherEndsNorCutsTheSession`, `DeviceMCPSessionsTests.aSessionPastItsKeptAnswersEndsWithoutWaitingForItsCalls`, `DeviceMCPSessionsTests.aCutThatRunsOutEndsTheSessionWithoutWaitingForItsCalls`, `DeviceMCPSessionsTests.drainSettlesCallsAndHandsOnAnswersTheCommandHasNotHad`, `DeviceMCPSessionsTests.aSessionOfAHelperThatWentAtOnceResumesInitialized`, `RemoteDeviceSessionsTests.aNewMachineNetworkWaitsUntilTheRunningHelperClosesItOut`, `RemoteDeviceSessionsTests.aConnectionsEndIsTheMacItBeganAsAfterAnUnpairing`, `DeviceProtocolTests.aSilentHostEndsEachDialInTime`, `DeviceProtocolTests.theSheetsCloseOrACancelEndsAPairingsWait`, `DeviceProtocolTests.aCancelEndsTheWaitForTheHostsFirstMessage`, `DeviceProtocolTests.everyChangeReachesThePairedMacInEventsOfBoundedSize`, `ClientRegistrarTests.aMacsEntryNeverTakesAnotherMacsOrTheLocalServers`, `ClientRegistrarTests.aMacsEntryNeverTakesAServerOSMatesDidNotRegister`, `ClientRegistrarTests.removesAntigravitysCachedTools`, `RemoteMacsModelTests.aNotificationsLinkBringsThatMacsQuestionForward`, `RemoteMacsModelTests.aQuestionTheOtherMacForgotLeavesWhenItsEventsConnectAgain`, `RemoteMacsModelTests.aMacThatIsNoLongerPairedTakesItsNotificationsAlong`, `DeviceProtocolTests.aPairedMacsWindowEndsAndUndoesTheSessionAndChangesThePower`, `RemoteDeviceAuditTests.aDevicesSessionAndPowerAreRecordedByTheDevice`, `PeerRoleTests.aDevicesSetIsItsWindowsAndWhoViewsIsTheApps`, `device`, `RemoteMachineModelTests.powerFollowsTheMachinesStateWaitsForItsAnswerAndStartViewsTheMachineAgain`.
