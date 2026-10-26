# Probe DV-01, final check

Why [ADR-0084](../../../adr/0084-port-forwards-through-the-guest-agent.md) tests a listener's close by the process's
descriptors and not by a bind right after it. It is evidence, not product code, and is kept as it was run.

`bind-after-close.swift` listens on 127.0.0.1, closes the socket and binds the same port again at once, 20,000 times,
with the socket close-on-exec as the product sets it. With `spawn`, another thread starts `/usr/bin/true` in a loop
through `posix_spawn`; with `spawn process`, through `Process`. It prints how many binds right after the close failed.

```sh
swiftc -O -o bind-after-close bind-after-close.swift
./bind-after-close                  # 0 failures
./bind-after-close spawn            # some fail as in use
./bind-after-close spawn process    # some fail as in use
```

On macOS 27.0.1 on 2026-10-26, four runs with a spawning thread failed 45 to 111 binds each, and none failed without:
a process being spawned holds every descriptor of its parent until its exec, close-on-exec or not.
