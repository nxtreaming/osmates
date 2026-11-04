# Probe remote-helper-sandbox, the parts without launchd

Whether `osmates-remoted` can run in App Sandbox, as
[ADR-0150](../../../adr/0150-mcp-clients-on-this-mac-reach-osmates-over-http-through-osmates-remoted.md) point 2
asks before it chooses. It is evidence, not product code, and is kept as it was run. It never talks to launchd or
`osmatesd`: the run launchd starts is a check of the next group run.

`helper-probe.swift` is a bare executable with its Info.plist embedded in `__TEXT,__info_plist`, as the helper is. Signed
ad hoc with `exception.entitlements` (App Sandbox, network client and server, and the mach-lookup exception for
`com.osmates.OSMates.Daemon.remote` and a test name) it:

- says whether it runs sandboxed (`APP_SANDBOX_CONTAINER_ID`);
- listens on 127.0.0.1 on a port the system picks, through Network.framework as SwiftNIO on Network.framework does,
  and answers one HTTP request;
- looks up Mach services by name with `bootstrap_look_up`. `com.apple.ScreenTimeAgent` stands for osmatesd's service:
  App Sandbox refuses it by default, and only the exception lets it through;
- reads an app's signature with `SecStaticCodeCreateWithPath`, as the helper reads the build of the OSMates.app it runs
  from (ADR-0093 point 1).

```sh
sh docs/spikes/probes/rl18-local/probe.sh <work dir>
```

On macOS 27.0.1 (26A434) on 2026-11-04:

| Check | Plain | Sandboxed, no exception | Sandboxed, with the exception |
|---|---|---|---|
| `bootstrap_look_up` of the test name | found | 1100, not privileged | found |
| `bootstrap_look_up` of a name the exception does not list | found | 1100 | 1100 |
| 127.0.0.1 listener, one request from curl | | | answered |
| Signature of its own app, outside /Applications | identifier and cdhash | | -67028, bundle format unrecognized |
| Signature of /System/Applications/Calculator.app | | | identifier and cdhash |

The sandbox lets the helper listen on loopback and reach osmatesd's service, but not read the app it runs from unless
that app is somewhere every sandboxed process may read. A development build, the integration tests' build and a copy
outside /Applications are not, and without its app's build the helper cannot speak to osmatesd at all. So
`osmates-remoted` ships with the hardened runtime and without App Sandbox, as `osmates` does, which was the design's
fallback; the threat model says what a fault in it costs.
