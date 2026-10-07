# Spike S4 probes

Single-file programs that measured live snapshots for [spike S4](../../2026-10-07-s4-live-snapshots.md). They are
evidence, not product code, and are kept as they were run.

Build one with `swiftc -O -o probe <file>.swift` and sign it with
`codesign --force --sign - --entitlements ent.plist probe`.

| File | Arguments | Checks |
|---|---|---|
| `save-restore-support.swift` | none | `validateSaveRestoreSupport()` for each device OSMates uses |
| `linux-snapshot.swift` | `linux <test guest> <work dir> <memory GiB> <fill MiB> restart\|fsync` | Snapshots a Linux guest that is writing to its disk, takes a running copy, reverts, then checks three disks with e2fsck and the files' SHA-256 in a second VM |
| `macos-snapshot.swift` | `run <bundle> trackpad` | Snapshots and reverts a logged-in macOS guest; needs a bundle from `../s1/macos-input.swift install` |

The Linux guest is `.cache/guest-images/test-guest` (`scripts/make-test-guest.sh`), whose `osmates.disk`,
`osmates.load` and `osmates.fill` options drive the load and the check.
