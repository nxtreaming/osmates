# Network startup probe

A single-file program that compares Virtualization.framework's NAT with a vmnet network of the process's own while
macOS's network sharing service is in each failure row of `scripts/test/network-matrix.sh --probe` ([ADR-0078](../../../docs/adr/0078-network-start-and-readiness.md)
decision 2). It is evidence, not product code.

Build it with `swiftc -O -o .build/network-start-probe scripts/probes/network-start/vz-network-start.swift` and sign
it with `codesign --force --sign - --entitlements scripts/probes/network-start/ent.plist .build/network-start-probe`;
the script does both.

| Arguments | Prints |
|---|---|
| `<test guest> <work dir> <row>` | per attachment: how the network was made, the framework's start within 30 s or "no answer in 30 s", and the address the test guest's console shows within 20 s |
| `--hold` | keeps a shared network, and so InternetSharing, until it is killed; the `sharing-hung` row stops that service |
| `--check` | exits 0 once vmnet answers the creation of a shared network, with its status and time, and 1 after 10 seconds without an answer; the matrix runs it before the first row and after each |

The guest is `.cache/guest-images/test-guest` (`scripts/test/make-test-guest.sh`). Framework NAT is no better when, in every
row, it starts and gets an address only where the vmnet network does too.
