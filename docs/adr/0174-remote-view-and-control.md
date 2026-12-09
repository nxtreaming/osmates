---
status: accepted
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
  doesn't show, which is when a remote view matters most: the person is at another Mac and this one is locked. So
  Linux and macOS machines on Virtualization.framework capture their own screen with their platform's public API and
  send it over the agent's vsock, and a view works however the Mac is.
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
   - As built: the host's helper answers the upgrade with one text frame, `DeviceViewControl`, `opened` with its name
     or `refused` with a ServiceError's code, a view's refusal carrying its reason, then binary view messages both
     ways. `osmatesd` takes the machine by name or id from the query alone, counts its views from before it asks the
     worker, so two opens at once never make a third, and refuses a third as `tooManyViews`. The open is the device's
     call in the trail, and the view's start and end are its session records with the route `/v1/view`, the view's id
     and the machine; a stop ends every view of the machine in the trail once, and a view the worker hadn't opened
     yet leaves neither. An unpairing stops reading the Mac's views at once and sends `ended(notAllowed)` before it
     closes them. The viewing Mac asks `connectRemoteMac`
     for the route `view(machine:)`; its helper parses each message both ways, writes it again to the app's socket and
     reads the next only once the last went, so a reader that stops makes the other side wait.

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
   - As built: both sources serve Application's `ViewSource` port and live in `OSMatesVideo`, one canvas a machine:
     `EngineViewSource` draws the engine's image into the canvas on each new frame id, since the engine's frames are
     images and not pixel buffers, and `GuestScreenSource` reads the guest's capture connection through the
     `CaptureChannel` port that `GuestScreenCapture` serves. The worker's composition root gives each engine its maker,
     so no engine imports `OSMatesVideo` and `OSMatesVideo` imports no other adapter.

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
     from the source's newest image, changed or not. As built, a credit whose frame the worker has yet to take counts
     against the reservations too, so a frame on its way is never paid for twice.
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
   if it doesn't come within 3 seconds. As built, the spans come from the display's state, which the source reads
   every 50 ms while a view is open: a span is the display between two sizes, and a new epoch seen between two reads
   ends one too. A frame's rects go into the canvas together at its end, in one step on the canvas's queue.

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
    - As built: the worker's runner keeps each view's `ViewInputQueue` and hands one item at a time to the machine. A
      point of another epoch, or one made during a resize, goes nowhere and is done, and a point outside its epoch's
      display closes the view as `malformed`. A press, a key down, a button down, a scroll or text, is the person's use
      of the machine, which takes it from a driving agent as the window's does. Only `text` is asked of the guest's
      layout and mapped. Each item reaches the machine through `RunningMachine.performViewInput` with its
      `InputDeadline`: on Virtualization.framework through `InputSynthesizer`, the framework view's own methods agents'
      input already uses, each key down inside `InputState`'s turn and the gate and each pointer step but an up inside
      the gate; on the engine through `USBInput`'s device turns, the held change and the report's send inside the gate.
      `PersonInput` stays the window's: it carries the person's own key events, which a view has none of. A view's holds
      are booked in the runner's `heldByCallers` under `InputCaller.view`. The view's end closes its gate at once, tells
      `osmatesd`, then lets go of what only it held where it last put the pointer, in the next input turn. Each view gets
      the lease at its start and at each change. A paired Mac's Sign In goes on `/v1/events` as `signIn` and comes back
      as `signedIn`.

## Consequences

- Once every part is in, the person sees and drives a machine from another Mac as in its own window, with this Mac
  locked or asleep.
- Built so far: the view's and the capture connection's messages and bounds, the Linux agent's X11 and console
  sources, the worker's capture client, encoder, stream and pacing, the view's input queue, gate and caller, osmatesd's
  open-view request with its count and trail, `/v1/view` and its relay on both Macs, the worker's view with its socket,
  marks and input through the gate on both engines, the guest's capture connection and the engine's frames as sources,
  the viewing Mac's hand-off of the view to the app, Sign In from a device, the browser's view at the tailnet
  name, the remote window with Take Control, Resume Agent and Sign In, `osmates-capture` in macOS guests, a paired
  Mac's End and Undo Agent Session, Start, Shut Down and Suspend on the host and the wire, the agent's pointer sent to
  every view, the agent's pointer and who drives in the browser's view, "Viewed from" in the machine window's
  accessory and the menu bar extra's mark, and the remote window's End and Undo Agent Session, Start, Shut Down,
  Suspend, Send Keys and agent's pointer, and the browser's Take Control, Resume Agent, End and Undo Agent Session,
  Sign In, Start, Shut Down, Suspend and Send Keys, with keys through the page's copy of the machine window's router.
- A Debug build's `osmates remote view-driver <Mac> <machine>` plays a view without the remote window, for guest checks;
  Release builds don't have it.
- Not built yet: the ScreenCast portal's capture for GNOME and KDE on Wayland, `osmates-agent-pipewire`.
- A macOS machine needs Screen & System Audio Recording allowed once in the guest; a view says so and what to do. A
  GNOME or KDE machine on Wayland holds its view as `waylandUnsupported` until the portal's capture is built.
- Frames go from the guest to this Mac's worker, and from the worker to the paired Mac or the signed-in browser only,
  as H.264 inside TLS.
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
- 2026-11-11, the view wired on the host and the viewing Mac, as each point's "As built" says: decision 1's opening
  frame and count, decision 3's sources behind `ViewSource` in `OSMatesVideo`, decision 4's committed credits, decision
  8's spans read from the display's state, and decision 12's input through `performViewInput` and `InputSynthesizer`
  rather than a view entry of `PersonInput`. A machine's third view is refused as `tooManyViews`.
  - Changes: ADR-0151 points 1, 2, 5 and 7, the `/v1/view` route with its opening frame, the `view` dial and Sign In
    in a paired Mac's set; ADR-0084 point 10, a view's socket from the worker; ADR-0034, Sign In from a paired Mac;
    ADR-0098 points 2 and 3, a view's start and end by the device; ADR-0108 point 7, a view's points by epoch;
    ADR-0103 point 7, `device-message` reads the view's opening and Sign In; ADR-0130, `tooManyViews`.
- 2026-11-11, the browser's view at the tailnet name, which the tailnet amendment's point 6 left for later:
  1. **The route.** `wss://<name>:7332/v1/web/view?machine=<id>` on the Tailnet listener. The upgrade is taken only
     for the name, this origin in `Origin`, a live session's cookie and one `machine` of 1 to 256 bytes. Any other is
     answered as the request it is (401, 403, 400, or 426 for a GET without the upgrade), and nothing reaches
     `osmatesd` before the socket is up. Then `osmatesd` opens the view as the session's passkey through
     `asDevice(openRemoteView)`, so it counts among the machine's 2 views and the trail records it by the passkey.
     The helper sends one text frame, `{"opened":true}` or `{"error":...}` worded as the API's answers, then relays
     decision 2's binary messages through `/v1/view`'s `ViewRelay`: each message parsed, at most 64 KiB of the
     browser's bytes unwritten to the worker, the worker read only below the view's 9 MiB water mark. A message from the
     browser is at most 64 KiB, fragments and all; a text frame after the opening closes the view.
  2. **Sessions.** An open view keeps its session in use, so 30 minutes without a request don't end it. The session's
     end, at Sign Out, with its passkey, after its 12 hours or with the listener, sends `ended(notAllowed)` and closes
     the view. The listener a renewed certificate replaces closes its views too; the page opens a view again.
  3. **The page.** The machine list offers View for a running or paused machine while the helper serves views. The
     page keeps decision 12's viewer bounds as `ViewerInput` has them and ends the view as `inputStalled` past them.
     Typed text goes in `RemoteInput.pieces`, one piece once the input before it is done. A click or a key is the
     view's input, so it takes the machine from a driving agent as the remote window's does.
  - Changes: the tailnet amendment's points 3, 4 and 6; ADR-0103 point 7, `tailnet-http` reads a view's upgrade.
- 2026-11-11, the remote window on the viewing Mac, as decisions 11 and 12 have it:
  1. **The window.** Open on a running or paused machine under Remote Macs, Return or a double-click opens it, a
     window a machine, never at launch. The scene is SwiftUI; the video is an `AVSampleBufferDisplayLayer` in an
     AppKit view, which SwiftUI has no view for. Opening says it connects. A held view shows the last frame dimmed
     under the reason's words, with Sign In for `loginWindow` and `locked`; an ended or refused view says why and
     offers Open Again.
  2. **Decoding.** `ViewReceiver` hands each frame to the `FrameDecoding` port in order, one at a time, under the
     `stream` in force when it came. It acknowledges a frame only once the decoder admitted it, refuses a third
     unacknowledged one, and after a flush acknowledges what it took as dropped, asks for a key frame and drops frames
     until one. `RendererFrames` serves the port with the layer's renderer as a render synchronizer's receiver at
     rate 1, a sample buffer a frame from its `stream`'s avcC, stamped with the synchronizer's time. One decoder
     serves a window's views in turn.
  3. **Input.** `RemoteMachineModel` keeps `ViewerInput`'s bounds, stamps each item with the newest mark, makes points
     on the newest admitted frame through `ViewGeometry` and the layer's rect, and sends a trackpad's scroll events of
     each 50 ms as one item. The window captures as the machine window does: a click into the video captures the
     keyboard, Control-Option releases it, keys go by place through `KeyRouter` and `CaptureState`, and the
     capture's end lets go of what the guest holds of the person's. A key no `Key` names isn't sent. Windows and Linux
     machines get Mac Style, since the paired Mac doesn't send the machine's own choice. Input past the viewer's
     bounds ends the view as `inputStalled` and releases the keyboard.
  4. **Take Control, Resume Agent and Sign In.** The toolbar's Take Control and Resume Agent follow the lease the
     worker sends; Sign In shows for macOS and Windows machines. Each goes on the Mac's `/v1/events` connection,
     `control` answered by `controlled` and `signIn` by `signedIn`, and waits for its machine's answer. The host's
     helper runs each beside the connection's other requests, one at a time for a machine and kind and 16 at most,
     and asks `osmatesd` with `asDevice(personControl)` or `asDevice(signIn)`, which records it by the Mac. A
     `control` that ends the agent's session is refused on the wire and in `osmatesd`.
  - Not built: the agent's pointer in the window, End Agent Session, Undo Agent Session, Start, Shut Down and Send
    Keys from it. The host's side and the wire of all but Send Keys, a view's keys, came in a later amendment, and
    the window's own in the one after it.
  - Changes: ADR-0151 point 7, `personControl` in a paired Mac's set and `control` on `/v1/events`; ADR-0085, Take
    Control and Resume Agent from a paired Mac's window; ADR-0103 point 7, `device-message` reads `control` and
    `controlled`.
- 2026-11-11, a paired Mac's control of a session and of a machine's power, the agent's pointer in views and the host's
  marks, as ADR-0151 point 1 planned and the remote window amendment left unbuilt:
  1. **The set.** `asDevice` serves a paired Mac `personControl` with `end` too, `undoAgentSession`, `startMachine`,
     `stop` and `suspendMachine`, each recorded by the Mac, and `sessionUndo`, a read of what Undo Agent Session
     returns the machine to (the snapshot's id and time, its agent and what the revert saves first, from the rule
     ADR-0079 gives every surface), which only a device asks for and the trail leaves out. The machine window's rules
     hold: Undo reverts only to the snapshot the person confirmed, and a newer one comes back as
     `sessionSnapshotChanged` for the window to ask about; End Agent Session, Start, Shut Down and Suspend ask
     nothing. `osmatesd` serves Start with no window on this Mac, since a view never needs one, refuses a `stop` that
     forces, discards the memory or leaves the workspace, and refuses a passkey every one of these and Take Control,
     which no page offers yet: a browser views, types, clicks and signs in. The refusal of `end` on the wire and in
     `osmatesd` is gone.
  2. **The wire.** `/v1/events` takes `control` with `end`, `sessionUndo`, `undoAgentSession` with the snapshot
     expected, and `power` with `start`, `shutDown` or `suspend`, and answers `controlled`, `sessionUndo`, `undone`,
     whose refusal keeps its code, and `powered`, each bounded as the other frames are. The host's helper runs each
     beside the connection's other requests, one at a time for a machine and kind. The viewing Mac's `RemoteMacsModel`
     waits 15 seconds for a read, 5 minutes for a power change and 10 minutes for an undo, which saves the machine
     first.
  3. **The agent's pointer.** The worker sends `agentPointer` to every view from the cues the machine window's pointer
     takes (ADR-0085), with or without a window: a cue's point in the display's pixels of the epoch its action was
     checked against, a drag's end once it went, and none once the agent no longer drives. A view that opens while
     the agent drives starts with it. The same point is not sent again, and a newer one replaces one the socket has
     yet to take, as `mark`'s and `lease`'s do (`ViewOutput`).
  4. **The host's marks.** The worker reports each open view's device in the machine's report, and the window shows
     "Viewed from" and the devices' names under the toolbar, with the `eye` symbol, while a view is open.
     `osmatesd` answers the app's `remoteViewers`, a wait of up to 30 seconds for a change, with each machine's
     devices in the order their views opened, counting only views the worker opened. Only the app may ask: no
     listing, tool or schema of an agent's says who views a machine. The menu bar extra lists the devices in the
     machine's submenu and puts the `eye` over the machine's symbol.
  - Changes: ADR-0151 points 1 and 7, the set and the frames; ADR-0085 point 8, the agent's pointer in viewers;
    ADR-0048, "Viewed from" in the window; ADR-0111, the menu bar extra's mark; ADR-0103 point 7, `device-message`
    reads the new frames.
- 2026-11-11, the remote window's own commands and the agent's pointer in it, which the remote window amendment left
  unbuilt:
  1. **The toolbar and the Machine menu.** The toolbar has Start, or Resume for a suspended machine, while the machine
     is off and Shut Down while it runs, as the library toolbar's one lifecycle button; Keys, the machine window's
     Send Keys menu; Take Control, or Resume Agent, End Agent Session and Undo Agent Session… while the person has the
     machine, as the machine window's control row offers them; and Sign In. While the window is in front, the app's
     Machine menu has Start or Resume (⌘R), Suspend and Shut Down (⇧⌘R), then Take Control, Resume Agent, End Agent
     Session and Undo Agent Session…, then Sign In and Send Keys, since the window has no I/O menu. Each command goes
     on the Mac's `/v1/events` through `RemoteMacsModel`, waits for its answer and shows a refusal's words in an
     alert. Power changes go one at a time. What is on follows the machine's state in Remote Macs and the lease the
     view gets; the host decides each request.
  2. **Start and Undo.** A start the host answered opens the view again, unless the window closed or opened it again
     meanwhile, and a stopped view's page offers Start beside Open Again. Undo Agent Session… reads `sessionUndo`
     first, says when there is no session snapshot, and asks the machine window's question with no default button,
     the copies named as the host's ("Copies on “Studio” stay as they are."); a newer snapshot asks again.
  3. **Send Keys.** The machine window's entries for the machine's system and engine, from `SendKeysWords`, which the
     machine window now reads too. A paired Mac's machine listing carries the machine's engine; one started from a
     spec file has none and gets the keys both engines take, Windows the engine's. An entry goes as the view's key
     changes, the modifiers down in order, the key, then up the other way, so it takes the machine from a driving
     agent as the window's Send Keys does. It needs the view's first mark and a running machine.
  4. **The agent's pointer.** The window draws `agentPointer` with the machine window's own pointer view, the arrow in
     the accent color with the agent's short name, where `ViewGeometry.videoPoint` puts the point, on frames of its
     epoch only, while the lease says the agent drives and the view isn't held. A new point glides, fades with Reduce
     Motion, or jumps while the window isn't on screen, then dims at rest; a new size or place of the video moves it
     at once. It is a view over the video, not a child window, since agents' screenshots read the host's display, and
     clicks pass through it. There is no target ring or element box: the message carries a point alone.
  - Changes: ADR-0048, the remote window's commands and Send Keys; ADR-0085 point 8, the pointer drawn in the remote
    window; ADR-0151 point 7, a machine's engine in a paired Mac's listing.
- 2026-11-11, the agent's pointer and who drives in the browser's view, from the messages the view already gets:
  1. **The pointer.** The page reads `agentPointer` and draws the machine window's arrow, in the accent colour with a
     white outline, with the agent's short name beside it, where `ViewGeometry.videoPoint` puts the point in the video
     it shows, on frames of the point's epoch only. It shows while the lease says the agent drives; a pause, the
     lease's end, `none`, another epoch or the view's end hides it until the next point. It glides, fades and dims as
     ADR-0085 points 8 and 9 have it, Reduce Motion included, and only a new point moves it: a new size or frame
     places it at once. There is no target ring or element box, since the message carries a point alone. The page
     moves it through the CSSOM, which the policy allows where it refuses a style attribute.
  2. **Who drives.** A line under the toolbar names the agent from `lease` while it drives, with how to take control,
     and says it's paused once the person's click or key, or Take Control elsewhere, paused it, in the remote window's
     words. The note over the video keeps the opening, held and ended words. The page still offers no Take Control,
     Resume Agent or End: a browser views, types, clicks and signs in.
  - Changes: the browser's view amendment's point 3.
- 2026-11-11, `osmates-capture` in macOS guests, as decision 6 has it:
  1. **The program.** A Swift executable beside `osmates-agent` in OSMates Agent.app's `Contents/MacOS`, from the
     package `osmates-agent/macos/capture`. `package-mac-agent.sh` builds it with SwiftPM in release without debug
     information, and signs it before the bundle, with the bundle's identity and the hardened runtime. The bundle's
     signature seals it, so the agent's build, the SHA-256 of its signed executable, changes with it, and a guest's
     agent takes a new capture as any update ([ADR-0040](0040-guest-agent-updates-itself.md)); nothing of it is
     embedded in the agent.
  2. **Who starts it.** The root agent takes `capture/open` as on Linux. With nobody at the console it holds as
     `loginWindow` until someone signs in. Else it sends the connection's descriptor with `capture` to the console
     user's helper, which starts the program with the connection as its standard input and output, standard error
     to `/dev/null` and nothing else, in the helper's session and process group, so OSMates Agent is its responsible
     code. The root agent follows and reaps it through the helper as a desktop program, and another user at the
     console shuts the connection, which ends it.
  3. **Permission.** The program reads `CGPreflightScreenCaptureAccess` first. Without the grant it exits 77, having
     read and written nothing, and the helper calls `CGRequestScreenCaptureAccess` once in its life, never at login,
     so macOS's own request shows in the guest. The root agent then holds the view as `screenRecordingNotAllowed` on
     the same connection and starts the program again every 2 seconds, since only a new process reads a new grant,
     passing the credits and the newest full request it read meanwhile. So the person's grant shows in the view
     without a new connection. A grant taken back while capturing stops the stream with `SCStreamErrorUserDeclined`,
     which holds as `screenRecordingNotAllowed` and ends the program.
  4. **The stream.** The guest's one display without excluded windows, '420v' with the ITU-R 709 matrix and sRGB, a
     queue of 3, no cursor, at most one frame an `interval_ms`. Its size is the mode's pixels when they are within
     `max_pixels` with even sides, else the mode scaled into `max_pixels` with even sides smaller than the mode's;
     `format` names the mode beside it. Complete adds its dirty rects to the 32-pixel grid and is kept until a newer
     one; Started marks every cell; Idle adds nothing; Blank holds as `displayAsleep` and Suspended as
     `captureSuspended`, both as `locked` while a `loginwindow` window at the shielding level covers the display
     ([ADR-0081](0081-macos-accessibility-tree.md) point 8's rule); Stopped, or the stream's stop, holds as
     `captureFailed` and ends the program, and the worker's next connection starts a new one. The first Complete or
     Started sample after any held reason sends `format` at the same size and a full frame.
  5. **Resizes.** `CGDisplayRegisterReconfigurationCallback` on the main run loop. A reconfiguration's start stops
     the frames and drops what was pending; its end fits the new mode and calls `updateConfiguration`, then sends
     `format` at once and a full frame; a failed update stops the stream and starts it at the new size, and a failed
     start holds as `captureFailed` and ends the program. A mode no fit admits holds as `unsupportedFormat` until the
     next reconfiguration. A sample of another size, or whose content rect doesn't cover it, is retired, and starts a
     resize when the display's mode changed with no reconfiguration said.
  6. **Dirty rects.** The header gives them in pixels without saying whether the display's or the surface's, which
     differ only while the stream is fitted. A fitted stream marks each rect both as given and scaled into the
     stream, so neither reading misses a change; the guest check decides which one stays.
  - The program reads only the worker's `want` and `full`, the host's bytes, so it takes no fuzz target; the worker
    reads what it sends through `CaptureMessage` and `CaptureStream`, which `CaptureMessageTests` checks against the
    program's own output for a small display (`osmates-agent/macos/capture/Fixtures/frames.bin`).
  - Not built: a capture of the login window from a pre-login instance, and `screenRecordingToConfirm` for macOS's
    periodic re-confirmation, whose frames while its alert shows are unmeasured.
  - Changes: ADR-0032, the macOS agent answers `capture/open`; [ADR-0081](0081-macos-accessibility-tree.md) points 3,
    4 and 7, the bundle's second executable and the helper's `capture`.
- Point 12 is amended by [ADR-0175](0175-accelerated-linux-input-through-the-agent.md) on 2026-11-11: on a Linux
  machine with 3D acceleration a view's input goes to the guest agent's keyboard and tablet through
  `GuestInputDevices`, each press, move, scroll and key down inside the gate, releases outside it. The remote window
  amendment's point 3 is amended too: a paired Mac's listing also says whether a machine has 3D acceleration, and
  Send Keys offers such a machine every key, as on the engine.
- 2026-11-12, control from the browser at the tailnet name, which the paired Mac's control amendment left to no page:
  1. **The set.** `asDevice` serves a passkey the paired Mac's set: `personControl` with `pause`, `resume` and `end`,
     `sessionUndo`, `undoAgentSession`, `startMachine`, `stop` and `suspendMachine`, each recorded by the passkey,
     under the same rules. Start opens no window here, a stop that forces, discards the memory or leaves the workspace
     is refused as a browser's, and Undo reverts only to the snapshot the person confirmed. That amendment's refusal
     of every one of these to a passkey is gone.
  2. **The routes.** `POST /v1/web/control` (`machine`, `change`), `/v1/web/sign-in` (`machine`, `assumingLocked`),
     `/v1/web/session-undo` (`machine`), `/v1/web/undo` (`machine`, `snapshot`) and `/v1/web/power` (`machine`,
     `action`: `start`, `shutDown` or `suspend`), behind the tailnet amendment's checks: the name, this origin, JSON of
     at most 64 KiB and a live session. Each body becomes the `DeviceEventRequest` a paired Mac's `/v1/events`
     carries and is held to its bounds, else 400. A passkey's requests run one at a time for a machine and kind, 16 at
     most, through the paired Mac's `EventRequestsUnderWay`, else 409. osmatesd's refusal is 409 with its words and
     its code, which tells the page a newer snapshot came. An answer slower than 10 seconds goes as a stream: 200, a
     space every 15 seconds, then the same JSON, a refusal's `error` included, so a shutdown or an undo outlasts the
     browser's own wait. The request goes on if the page goes, as the person asked for it.
  3. **The listing.** Each machine of `/v1/web/machines` carries its Send Keys groups and the keys a Mac keyboard
     lacks, as `SendKeys` gives them for the keyboard of its engine, with the app's titles and the keys in the order
     they go down, and the keys that keyboard doesn't take (`SendKeys.Keyboard.takes`).
  4. **Keys and the pointer.** Pointer Events and `KeyboardEvent.code`, by place as before. The page routes keys
     through its copy of the machine window's `KeyRouter`: Mac Style for a Windows or Linux machine from an Apple
     keyboard, by `navigator.platform`, as the remote window gives it, PC Style from another keyboard, whose Windows
     key is the guest's, and Command as it is for macOS. Command waits for the next key, click or scroll; a key pressed
     with Command goes up with it, since a Mac's browsers give no release for one; a lone Control-click is the
     secondary click; the browser's modifier flags, which have no side, stand for both sides. A key the machine's
     keyboard doesn't take isn't sent. The view's focus leaving lets go of what the guest holds of the page's. There
     is no release chord, since the page holds nothing the person has to release.
  5. **The page.** The view's toolbar has Take Control or Resume Agent while an agent has the machine; Machine, with
     Start or Resume, Suspend, Shut Down, Take Control, Resume Agent, End Agent Session, Undo Agent Session… and, for
     macOS and Windows, Sign In, in the remote window's order and on its rules; and Keys, the Send Keys entries, while
     the view has its first mark and the machine runs. Both menus are native `select` elements. Undo Agent Session…
     reads `session-undo`, asks the machine window's question in a `dialog` with no default button, the copies named
     as the host's, and asks again about a newer snapshot. A held login window or lock offers Sign In. An ended view
     offers Open Again, and Start once the machine is off, which views it again. A refusal shows in the remote
     window's words. The list offers Start or Resume for a machine that is off. The page reads the machine's state
     every 5 seconds while it shows.
  6. **Bounds.** The view's input is still view messages, parsed and bounded by the helper and the worker
     (`view-message`). `tailnet-http` reads the new bodies and checks that a machine's control reaches osmatesd only
     from its route, as the session's passkey, naming a machine within the device protocol's bounds.
  - Changes: the tailnet amendment's point 4 and the browser's view amendment's point 3, a browser's full set; the
    paired Mac's control amendment's point 1, no refusal of a passkey; the pointer and who drives amendment's point 2,
    the page's Take Control and Resume Agent; ADR-0151 point 7; ADR-0103 point 7, `tailnet-http` reads the control
    bodies.
- 2026-11-12, a screen that can't be sent, said as the app says it:
  1. **The page.** The browser's view holds as decision 7 has it: the last frame dimmed, the reason's problem and what
     to do in `ServiceError.remoteViewUnavailable`'s words, which `/app.js` carries for every reason with the page
     filling in the machine's name, and Sign In for a held login window or lock of a macOS or Windows machine. A reason
     code the page doesn't know ends the view, as the host's reader refuses it.
  2. **Why.** `waylandUnsupported` says OSMates can't capture a Wayland screen yet, and `loginWindow` that OSMates
     Agent sends a macOS screen once someone signs in.
  3. **Still not built.** The ScreenCast portal's capture waits for a guest check on GNOME and KDE: the portal's
     version, its dialog answered by the person, the restore token of `persist_mode` 2 across a restart and on a
     clone, and frames through PipeWire. A macOS capture before anyone signs in waits for one too: ScreenCaptureKit in
     a LaunchAgent limited to the `LoginWindow` session, the context Apple documents for a process before sign-in.
     Until a check shows the way works, neither is built and their views hold as point 2 says.
  - Changes: decision 7 and the browser's view amendment's point 3, the page's held words.
- 2026-11-11, no relay: OSMates runs no relay, and the Remote and Team + Remote plans are dropped
  ([ADR-0164](0164-free-pro-and-team-editions.md)). Every path of this decision stays direct and in every edition: a
  paired Mac on the same network or the person's own VPN, and the browser at the tailnet name from inside the person's
  tailnet. Funnel is not used for the browser. MCP from cloud clients through the person's own Tailscale Funnel, with
  OAuth on the Mac, comes after 1.0 in its own decision, and nothing of it is built.
  - Changes: ADR-0150 points 1 and 7, ADR-0151 point 1 and ADR-0164 point 2, which say so.
- The no-relay amendment's last sentence and the tailnet amendment's points 1 and 3 are amended by
  [ADR-0194](0194-cloud-clients-through-tailscale-funnel.md) on 2026-11-12: MCP from cloud clients comes through the
  person's Funnel as ADR-0194 decides, not after 1.0. The tailnet page serves its authorization endpoint at
  `/oauth/authorize` for a signed-in passkey, and Cloud Clients serve only while the page does, under its certificate.
  The browser itself still uses no Funnel and no `tailscale serve`.
- 2026-12-01, what no source sends and nobody reads leaves the capture connection:
  1. **Held reasons.** `held` keeps the codes a source sends: 1 to 3, 5 to 8 and 17 to 21. `screenRecordingToConfirm`
     (4), `sessionInactive` (9) and the portal's `noPortal`, `portalTooOld`, `noPipeWire`, `consent`,
     `consentRefused`, `installingHelper` and `helperInstallFailed` (10 to 16) go with their words; a guest that sends
     one breaks the protocol. The portal's capture brings back the codes it needs when it is built.
  2. **Formats.** The agent ignores `capture/open`'s `formats`, as each source picks its own format and the worker's
     stream checks the FourCC it gets. The worker still sends them, since a 0.1.0 agent refuses `capture/open`
     without them.
  3. **Sources.** `format` keeps the sources that send: 1 (X11), 3 (macOS) and 4 (console). Source 2 (Wayland) goes,
     and a guest that sends it breaks the protocol.
  - Changes: decisions 4, 5 and 7; the `osmates-capture` amendment's `screenRecordingToConfirm`.
- Point 11 is amended by [ADR-0221](0221-current-and-previous-macos.md) (2026-12-03): before macOS 27 the viewing Mac
  decodes through `AVSampleBufferVideoRenderer.enqueue`, its readiness and its notifications, on the same synchronizer;
  `CMReadySampleBuffer` stays on macOS 27's path.
- Point 5's Wayland source and the 2026-12-01 amendment's points 1 and 3 are amended by
  [ADR-0246](0246-wayland-screens-through-the-screencast-portal.md) (2026-12-09): a Wayland session's view comes
  through the ScreenCast portal, the person's grant kept by its restore token, and `osmates-agent-pipewire`, which the
  Linux agent carries instead of the worker writing it. `consent` (13), `consentRefused` (14) and source 2 (Wayland)
  come back, and `waylandUnsupported` now means a Wayland desktop without a portal that shares a monitor so.
- 2026-12-09, a macOS screen before anyone signs in, which the 2026-11-12 amendment's point 3 left to a guest check:
  1. **What macOS allows.** Apple's developer technical support says ScreenCaptureKit works in the pre-login context
     from macOS 14.4 on (r. 121253782), from a LaunchAgent whose `LimitLoadToSessionType` includes `LoginWindow`
     (Apple Developer Forums thread 814152, January 2026). No API page says so, and nothing Apple publishes says which
     Screen & System Audio Recording grant covers that process or whether macOS asks at the login window. The older
     `CGDisplayStream` and `CGDisplayCreateImage` are obsoleted in macOS 15, the `persistent-content-capture`
     entitlement is Apple's to grant and still asks the person, and a profile can deny screen capture but not grant it.
  2. **What the host shows.** Nothing of it: Virtualization.framework has no framebuffer interface
     (`VZGraphicsDisplay` gives a size and reconfigures, `VZVirtualMachineView` draws), and the worker's own window,
     which ScreenCaptureKit reads for screenshots, gives frames only while it is on screen and the Mac unlocked, which
     decision 3 rules out as a view's source. The engine runs no macOS guest.
  3. **Not built.** The way is public API, but the grant it needs is unknown, and the words a view says depend on it.
     It is built once probe P2 shows, in a macOS guest, that a `LoginWindow` agent of OSMates Agent gets complete
     frames of the login window with `CGPreflightScreenCaptureAccess` true, and which grant that takes. Until then
     views hold as `loginWindow`.
- 2026-12-09, a view's encoder session, which decision 9's stream made on its own actor: with low-latency rate control
  VideoToolbox's first session lists the Mac's cameras through CoreMediaIO, which on a hosted runner never answered, and
  the wait held a thread of Swift's cooperative pool for good, every one of them once three views waited.
  `ViewStream` makes each session on a thread of its own, one at a time for a view. One that doesn't come within 5
  seconds, or that VideoToolbox refuses, holds the view as `encoderUnavailable` (68), the worker's own reason, which
  isn't temporary; a refused one is tried again at the next tick, and a session that comes, however late, resumes the
  view unless its source holds it. A session that comes after its view ended, or for a size or a session replaced
  meanwhile, is invalidated at once. The worker's view sources take the encoder's factory, so tests give them one that
  answers each frame.
