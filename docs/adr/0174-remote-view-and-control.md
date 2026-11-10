---
status: proposed
date: 2026-11-10
---

# ADR-0174: A paired Mac views and drives this Mac's machines, with frames from the engine or from inside the guest

- Builds on [ADR-0151](0151-mac-pairing-and-remote-machine-control.md) for the device connection, the `device`
  caller and the helper's descriptor hand-over, [ADR-0108](0108-input-coordinates-reference-display-frames.md) for epochs,
  [ADR-0074](0074-input-lifetime-and-background-windows.md) for held input and
  [ADR-0085](0085-the-agents-pointer-and-taking-control.md) for taking control.

## Context

- ADR-0151 point 1 left viewing, input, Take Control and Resume Agent from a paired Mac to a later decision. The person
  wants them on the same terms: free, direct, over the paired mTLS connection of `osmates-remoted`.
- The engine draws each machine's framebuffer itself, so its frames exist with the Mac locked or its displays asleep,
  the login screen and Windows' secure desktop included.
- Virtualization.framework draws a machine only into its `VZVirtualMachineView`, and macOS stops drawing a window it
  doesn't show, which is when a remote view matters most: the person is at another Mac and this one is locked. The
  owner chose on 2026-11-04 that Linux and macOS machines on Virtualization.framework capture their own screen with
  their platform's public API and send it over the agent's vsock, so a view works however the Mac is.
- A guest's public capture APIs: on macOS ScreenCaptureKit, under Screen & System Audio Recording, which a person
  allows in the guest and macOS asks again about periodically; on Linux the X server's DAMAGE, XFIXES and MIT-SHM
  extensions for Xfce, `/dev/fb0` for a text console, and the ScreenCast portal with PipeWire for GNOME and KDE on
  Wayland, which shows a sharing dialog once.
- The guest is untrusted: what it sends is bounded by the host before anything is kept
  ([ADR-0103](0103-fuzzing-parsers-of-untrusted-data.md)). A paired Mac is the person within ADR-0151 point 7's set.

## Decision

1. **The route.** A paired Mac opens `/v1/view?machine=<id>` on the Device listener, with the device protocol's
   version. `osmatesd` checks the device, that the machine runs and has a display, and that it has fewer than 2 views,
   records the view's start and end by the device, and hands the helper the worker's end of a socket pair under
   ADR-0084 point 10's rule. The helper relays each message as one binary WebSocket message after it parsed it, keeps
   at most 64 KiB of the device's bytes unwritten to the worker, and reads the worker only while its channel is
   writable. The viewing Mac's helper hands its socket to the app through `osmatesd` as pairing hands its others.

2. **View messages.** A type byte, a 4-byte big-endian length and fixed fields (`ViewMessage`, fuzzed as
   `view-message`). Toward the viewer: `stream` (the session's parameter sets and encoded size), `frame` (the view's
   sequence, the display's epoch and pixel size, the guest mode that places it, a key-frame flag and at most 4 MiB of
   H.264), `mark`, `inputDone`, `agentPointer`, `lease`, `held`, `resumed` and `ended`. Toward the worker: `ack`
   (admitted or dropped), `alive`, `keyFrame` and `input`. Sizes are 64 to 8192 a side, points below 8192, a scroll
   within InputAction's notches, text 1 to 32 characters and at most 95 estimated key changes, no control character
   but newline and tab. Anything else ends the view as `malformed`.

3. **Sources by engine.** Engine machines give the engine's framebuffer on its frame ids. Virtualization.framework
   machines give only the guest's own capture: a view never opens, shows or captures the machine's window, and there
   is no host-side source for views, not even while the agent is down. A Virtualization.framework machine without a
   display refuses the view as `noDisplay`. Windows needs no capture of its own.

4. **The capture connection.** While a view of a Virtualization.framework machine is open, the worker opens a second
   connection to the agent's port 1023, says `hello` on protocol 2 and sends `capture/open` with `interval_ms` (16 to
   1000), the formats it takes (`BGRA`, `420v`) and `max_pixels`, the encode cap a scaling source fits into. The
   agent answers it inline, with no other request of the connection in flight, and from its answer the connection
   carries capture messages for the rest of its life ([ADR-0032](0032-agent-protocol-2.md)). An agent without the
   method answers -32601, which the view shows as `agentTooOld`.
   - From the guest: `format` (the size it sends, the guest's mode, the FourCC, the source), `rect` (a rect and its
     pixels, rows packed), `end` (a sequence rising by one, whether the frame is full, the newest full request's token
     read before the image) and `held` (a reason's code). From the worker: `want` (1 or 2 credits) and `full(token)`.
   - Changes mark cells of a 32-pixel grid. A frame goes as runs of dirty cells per grid row while there are at most
     512, past that as one span per grid row, and a full frame as bands of whole rows of at most 4 MiB, so no frame
     passes 512 rects; the worker refuses past 1024. No compression.
   - The guest sends a frame only against a credit, at most one per interval, and only when something changed;
     `format` and `held` need none. The worker holds at most 2 credits out and gives one only when a view has an encode
     reservation free, so the viewer's acknowledgments pace the guest. A credit with `full` pending sends a full frame
     from the source's newest image, changed or not.
   - `CaptureStream` bounds each message: at most 4 MiB and 13 bytes, each side of the size sent and of the mode 64
     to 8192, at most 16,777,216 pixels, the size sent the mode or the mode fitted into `max_pixels` with even sides,
     4:2:0 rects with even edges, exact byte counts, the first frame after a `format` full and its bands covering the
     whole image, sequences and tokens in order, a rect or an end only after a `format` and outside `held`. Anything
     else closes the connection (fuzzed as `capture-frames`). The worker opens a new one 1 second after a close, then
     at most every 2 seconds while views remain, and closes it 5 seconds after the last view ends.

5. **Linux.** The root agent picks the source from seat0, through logind as ADR-0146 reads it:
   - an active local X11 session: `osmates-agent session capture <interval>`, started as the session's user in its
     environment and process group, with the connection as its standard input and output, so frames never pass
     through the root agent. It needs a TrueColor root visual of 32 bits a pixel, red 0xff0000, green 0xff00, blue
     0xff and LSBFirst ('BGRA'), else `held(unsupportedFormat)`; DAMAGE at NonEmpty on the root, `DamageSubtract` into
     an XFixes region at a credit, `ShmGetImage` of each rect into one private System V segment of the screen's size,
     removed once the server attached it; a RandR screen change sends a new `format` and a full frame (x11rb, pure
     Rust, so the agent stays static);
   - a text console, with no graphical session and no display manager: `/dev/fb0` read only in the root agent, its
     visible mode as it is, 32-bit `BGRA` bitfields else `held(unsupportedFormat)`, a row compare against its copy of
     the last frame at each credit, the mode read again before each frame and once a second while no
     credit is out;
   - a locked session `held(locked)`, LightDM's greeter `held(loginScreen)`, nobody yet while a display manager is
     enabled `held(nobodySignedIn)`, never a capture of what is behind them;
   - GNOME and KDE on Wayland through the ScreenCast portal (ScreenCast 4 or later, MONITOR, cursor hidden,
     `persist_mode` 2 with the restore token kept in the user's state folder) and libpipewire in a glibc helper,
     `osmates-agent-pipewire`, whose bytes the worker writes and the root agent renames into place once their SHA-256
     matches the one the agent embeds; the helper keeps an image of its own and gives every buffer back at once.
     The helper comes in a later change. Until then a Wayland session holds the view as `waylandUnsupported`, which
     says to view the machine in its window on its own Mac.
   A change of seat0's session, user or lock closes the connection, and the source's end does too.

6. **macOS.** `osmates-capture`, a Swift executable in OSMates Agent.app, which the session LaunchAgent spawns with the
   connection the daemon passes it over the console user's helper socket. It streams the display with ScreenCaptureKit
   in '420v', fitted into `max_pixels`, with dirty rects and no cursor, and calls `updateConfiguration` at each display
   change. Screen & System Audio Recording is allowed once per machine by a person in the guest, and clones keep it;
   macOS's periodic re-confirmation is the person's to answer. No managed entitlement, MDM, privacy database write or
   click of OSMates' own. With no console user the view holds as `loginWindow`, with the screen locked as `locked`.

7. **Held views.** A view stays open while its source is held, shows the last frame dimmed or a blank under the
   reason, and resumes once the source sent `format` and a full frame, at the same size too. Reasons are codes, never
   the guest's text, worded once as `ServiceError.remoteViewUnavailable(machine:reason:)`. A reason that ends by itself
   or once the person acts in the guest is temporary; no display, or one past 16.7 million pixels, is the wrong machine.

8. **The worker's canvas and spans.** One canvas a machine, an IOSurface-backed pixel buffer of the format, at most
   16,777,216 pixels. The display's size and epoch are the runner's, apart from the capture's: the guest's mode need
   not follow the display, and a console keeps its own after `vm resize`. A frame's image lies in the display at the
   mode's aspect, centred, with real edges (`ViewGeometry.placement`), and fills it at the display's aspect. During a
   resize span the worker applies `format` and drops frames; at every span's end it sends `full(token)`, keeps one
   credit out for it whatever the reservations, encodes nothing before the frame carrying that token, and reconnects
   if it doesn't come within 3 seconds.

9. **Encoding and pacing.** Per view a hardware H.264 low-latency `VTCompressionSession` of at most 5,184,000 pixels,
   fed through `VTPixelTransferSession` from a pool of at most 4 buffers. A key frame at the start, on request, at a
   new epoch, after any `format` and from a new session. At most 2 frames in flight per view, counted from before the
   pool to the viewer's acknowledgment, across sessions (`ViewLedger`): a replaced session's pending frames go, its
   sent ones stay counted; no frame is encoded while the oldest entry is a second old; a pending encode with no output
   for 2 seconds replaces the session. Sequences are given only as output is sent, so an `ack` names the oldest frame
   sent and not yet acknowledged, else the view ends. Presentation times advance one interval per encoded frame.

10. **Bit rate and size.** `ViewRate` starts at 4 Mbit/s within 0.5 to 8 and is evaluated every 500 ms over the last
    second. Over-use is at least 3 samples with both reservations held at least 3/4 of the second and a median queue
    over 50 ms, a sample's queue being its round trip less the smallest base round trip scaled up to its bytes; the
    target becomes 0.85 of the acknowledged rate, never higher than it was, and the next evaluation holds. It holds
    with no sample, no base, a drain running, or a standing queue of 10 ms with the window full; otherwise it rises by
    x1.25 a second while acknowledgments come back promptly and x1.08 else, never past 1.5 times what the encoder makes
    at the full frame rate. Base samples are lone frames that aren't key frames, kept 10 seconds; a view whose window
    stays full drains for one, a frame at a time, when the base is empty or older than a decrease, at most every 5
    seconds. Under 1.5 Mbit/s the stream goes to a 1280-pixel long edge, back after 5 seconds at 2 Mbit/s or more.

11. **Decoding on the viewer.** An `AVSampleBufferDisplayLayer`'s `sampleBufferRenderer` added to an
    `AVSampleBufferRenderSynchronizer`'s receiver, frames stamped at hand-over. A frame is acknowledged only once its
    decoder admitted it, at most 2 wait, and a flush acknowledges the waiting ones as dropped and asks for a key frame.
    `alive` every 5 seconds releases nothing.

12. **Input and control.** The remote window captures with KeyRouter, CaptureState and the release chord. Keys go by
    place, as the window's do; only `text` is typed on the guest's layout. Points are the display's pixels of the
    epoch the frame names, converted on the viewer through the video it shows and the frame's placement
    (`ViewGeometry`), so no capture or encode scale enters them; a press outside the video isn't sent, a move clamps.
    Each view is an input caller of its own, `InputCaller.view`, the person's: its input takes control from a driving
    agent ([ADR-0085](0085-the-agents-pointer-and-taking-control.md)), and everyone's end keeps what only person callers
    hold ([ADR-0074](0074-input-lifetime-and-background-windows.md)).
    - Each item counts an allowance, the longest its delivery takes: 50 ms for the handover between keyboard and
      pointer, 10 ms a key change, 2 seconds more for text's layout (`ViewInputAllowance`). The worker keeps at most
      3,000 ms of allowance, 128 items and 16 KiB of a view's input waiting, one item in flight, moves coalesced at the
      tail, and answers `inputDone` cumulatively; past a bound the view ends as `inputOverflow` (`ViewInputQueue`). The
      viewer keeps at most 3,000 ms and 8 KiB out and as much unsent, and ends the view as `inputStalled` past that or
      when input is 10 seconds old without its answer (`ViewerInput`).
    - The worker writes `mark` every 250 ms; each item names the newest mark the viewer had read, and its deadline is
      the view's opening plus that mark plus 10 seconds on the worker's clock. `ViewInputGate`, one lock over the view's
      open flag, runs each press, move, scroll or character's hand-off to the machine only while the view is open and
      before its deadline, and the view's end takes the same lock, so nothing but a release lands later or after it.
    - A view's end lets go of what only it held, a button where the view last put the pointer; a button-up refused for
      its epoch drops only that view's hold and lifts the button when no other caller holds it.
    - A paired device may also Sign In a macOS or Windows machine, typed from the password the Mac keeps and recorded
      by the device ([ADR-0034](0034-signing-in.md)).

## Consequences

- Once every part is in, the person sees and drives a machine from another Mac as in its own window, with this Mac
  locked or asleep.
- Built so far: the view's and the capture connection's messages and bounds, the Linux agent's X11 and console
  sources, the worker's capture client, encoder, stream and pacing, and the view's input queue, gate and caller.
- Not built yet, so no view runs: osmatesd's open-view request, `/v1/view`, the worker's capture connection and the
  engine's frames for a view, the remote window, `osmates-capture`, the views' input entries and Sign In from a
  device. Until they are in, Take Control and Resume Agent from a paired Mac don't exist.
- A macOS machine needs Screen & System Audio Recording allowed once in the guest, and a GNOME or KDE machine its
  sharing dialog answered once; a view says so and what to do.
- Frames go from the guest to this Mac's worker, and from the worker to the paired Mac only, as H.264 inside TLS.
- The guest's cursor shape isn't shown on Virtualization.framework views; the remote window draws its own arrow.
- A Linux machine's capture costs guest CPU only while a view is open and the screen changes.
- Agents' screenshots and waits keep reading the host's display ([ADR-0071](0071-guest-programs-outlive-a-silent-agent.md));
  reading them through the capture connection while macOS doesn't draw the window is a later decision.
- Changes: ADR-0032, `capture/open`; ADR-0048 points 1, 5 and 6 and ADR-0085 points 2 and 8, a view's input and the
  agent's pointer in viewers; ADR-0071 point 15, guest capture for views only; ADR-0074 points 1, 2 and 4, a view
  as an input caller; ADR-0103 point 7, `capture-frames` and `view-message`; ADR-0130, `remoteViewUnavailable`;
  ADR-0151 point 1, viewing and driving.

## Alternatives

- A host-side capture of the machine's window for views, or as a fallback: it works only while the Mac is awake and
  unlocked, and a view that changes source and look with the host's state is two products.
- The managed persistent-content-capture entitlement, MDM, or OSMates answering macOS's re-confirmation: excluded by the
  public-API rule and by ADR-0081.
- Capturing LightDM's greeter through its private X authority, KMS framebuffer reads as root, or compositors' own
  screen-cast interfaces: they bypass the session's consent or are each desktop's private API.
- Compression in the guest: the link is the Mac's own memory, guest vCPUs are the scarce side, and raw rects keep the
  host's parse to bounds checks.
- A bit rate taken from the acknowledged rate alone: it falls with an idle screen to the floor with nothing to bring it
  back. A base read while the window stays full never shows a standing queue. Frames timed on the wall clock grow as a
  slow link lowers the frame rate.
- A pure-Rust PipeWire client: none handles video yet.

## Amendments

- 2026-11-11, the browser at the tailnet name, free and direct like the rest of this decision. A phone or a computer
  in the person's Tailscale tailnet opens `https://<mac>.<tailnet>.ts.net:7332`, signs in with a passkey, lists the
  machines, answers the person's questions and gets them as Web Push notifications.
  1. **The listener.** `tailnet` in `Remote/settings.json`, off until the person turns it on (Settings > Remote >
     Tailnet Browser, `osmates remote set tailnet on`). Only then does the helper run Tailscale's own commands:
     `tailscale status --json` for the MagicDNS name, the tailnet addresses and whether the tailnet issues HTTPS
     certificates, and `tailscale cert --cert-file - --key-file -` for the chain and key Tailscale got for the name.
     OSMates doesn't install, configure or start Tailscale and makes no certificate of its own. The PEM becomes a TLS
     identity in memory, a PKCS#12 that `SecPKCS12Import` keeps with `kSecImportToMemoryOnly`: no keychain item, no
     dialog. The helper asks again every 12 hours and serves a renewed certificate from a new listener, the pages'
     sessions kept. Port 7332 on every interface; before TLS a connection must reach one of the tailnet addresses
     from 100.64.0.0/10 or fd7a:115c:a1e0::/48 and pass ADR-0151 point 2's machine-network filter, and a machine
     network made meanwhile waits for the helper as for This Network. TLS 1.2 and later, no client certificate.
     `tailscale serve` is not used: tailscaled would end TLS and any local program could reach its loopback port.
  2. **Passkeys.** Add a Passkey… (a QR code and the link) or `osmates remote passkey add` makes
     `https://<name>:7332/passkeys/new#<code>`, 128 random bits after `#`, once within 10 minutes; `osmatesd` keeps
     the code's SHA-256. WebAuthn with the name as relying party, ES256 only, a platform authenticator, user
     verification required, a resident key preferred, attestation `none`. The page sends `getPublicKey()` and
     `getAuthenticatorData()`, so nothing reads CBOR. The helper checks the client data's type, its 32-byte challenge
     (2 minutes, once), the origin, no `crossOrigin` or `topOrigin`, the rpIdHash, UP and UV, the credential id and,
     at sign-in, the signature over the authenticator data and the client data's hash; `osmatesd` checks the code
     and that the counter rose, or stays 0. A passkey is a device, `key-` and 12 digits in `devices.json` beside the
     paired Macs, with its name, site, credential, SPKI and counter; `osmates remote devices` lists it and `unpair`
     removes it. The trail names it by its name and its key's fingerprint, and a sign-in is its session's start.
  3. **Sessions and pages.** A sign-in sets `__Host-osm` (Secure, HttpOnly, SameSite=Strict, Path=/), 256 random
     bits whose SHA-256 alone the helper keeps in memory, for 12 hours and 30 minutes without a request; it ends with
     its passkey, at Sign Out and when the listener goes off. Host must be `<name>:7332` (421); a POST carries this
     origin (403) and JSON (415), at most 64 KiB; requests without a session reach the checks 20 times a second.
     Pages, styles, the service worker and the manifest are static files in the helper, no framework or third-party
     code, under `default-src 'none'` with only this origin's scripts, styles, connections and worker, `frame-ancestors
     'none'`, `base-uri 'none'` and `no-store`; names and guest text are set as text only.
  4. **What a browser may do.** A paired Mac's set through `asDevice` (ADR-0151 point 7): the library, the person's
     questions and their answers. Allow grants what the question asks for one of the times it offers, as the
     app's window does.
  5. **Web Push.** A VAPID key (RFC 8292, P-256) in the login keychain as the device key is kept, labelled
     `OSMates web push` with the helper on its access list, made at the first subscription. Each new question goes to
     every subscription, RFC 8291's aes128gcm, TTL 600 and Urgency high, with a token valid 12 hours for the push
     service's origin. The message names the Mac, the machine and the question, never guest text, and its tap opens
     `/approve/<id>`. A subscription goes only to Apple's, Google's, Mozilla's or Microsoft's push service, at most 8 a
     passkey; a 404 or 410 removes it, and it goes with its passkey. Questions already waiting when the helper starts
     watching aren't sent. On iPhone and iPad a Home Screen web app subscribes, as Safari allows.
  6. **Views.** The page decodes decision 2's messages with WebCodecs and sends input as decision 12's, keys by
     `KeyboardEvent.code` and its place, through a `RemoteViewOpener` the helper has once `osmatesd` hands it a
     view's socket; until then the machine list has no View.
  - Changes: ADR-0151 point 1, the browser at the tailnet name and passkeys as devices; ADR-0150 point 6, the
    `tailnet` switch; ADR-0130, `osmates remote set tailnet`, `osmates remote passkey add --json`, `passkeys` in
    `remote devices` and `tailnet` and `passkeys` in `remote status`; ADR-0098 points 2 and 3, a passkey as `device`;
    ADR-0103 point 7, the fuzz targets `webauthn` and `tailnet-http`.

Tests: `RemoteViewTests`, `CallersHeldInputTests`, `CaptureMessageTests`, `GuestScreenCaptureTests`, `ViewInputGateTests`, `ViewRateTests`, `ViewLedgerTests`, `LowLatencyEncoderTests`, `ViewStreamTests`, `ExplanationTextTests`, `view-message`, `capture-frames`, `capture_wire::tests`, `capture::tests`, `capture::console::tests`, `RemoteWebTests`, `WebAuthnTests`, `RemotePasskeysTests`, `TailnetWebTests`, `WebScriptTests`, `RemoteFuzzTests`, `webauthn`, `tailnet-http`.
