# Run a hypervisor inside a machine

Run WSL2 in Windows, or KVM and the containers that use it in Linux. You need a Mac with an M3 chip or later.

## Before you start

- The machine runs Windows or Linux. Apple offers no nested virtualization for macOS machines.
- A nested guest's CPUs and memory come out of the machine's. Give the machine enough memory for both.

## Turn on nested virtualization

1. Shut the machine down.
2. Open **Machine Settings… > Hardware**.
3. Turn on **Nested Virtualization**.
4. Start the machine.

In Terminal:

```sh
osmates vm stop dev
osmates vm set dev --nested-virtualization
osmates vm start dev
```

It's off on new machines. To turn it off, shut the machine down and run `osmates vm set dev --no-nested-virtualization`.

A snapshot with memory keeps the setting it was taken with. Reverting to it puts that setting back.

## Run KVM in Linux

With the setting on, Linux has `/dev/kvm`. Check it:

```sh
osmates vm exec dev -- ls -l /dev/kvm
```

Programs that use KVM now run in the machine. QEMU starts Arm64 guests with `-accel kvm`. A container gets the device with `docker run --device /dev/kvm`.

## Install WSL2 in Windows

1. In the machine, open PowerShell as an administrator.
2. Run `wsl --install`.
3. Restart Windows when it asks.

## Limits

- Programs in a nested guest run slower than programs in the machine itself.
- A machine with the setting on doesn't start on a Mac without an M3 chip or later. Turn the setting off to start it there.
