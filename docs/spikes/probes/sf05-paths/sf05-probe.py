#!/usr/bin/python3
# Probe for SF-05 P1 (c), (d), (g), in a Linux guest: a UDP datagram to the Mac every 10 ms, a TCP connect to
# 1.1.1.1:443 every 100 ms, and the link's carrier and IPv4 address, logged on each change and once a second.
#   sf05-probe.py <gateway> <interface> <seconds> <label>   logs to /var/log/sf05-probe-<label>.log
import errno
import fcntl
import select
import socket
import struct
import sys
import time

gateway, interface, seconds, label = sys.argv[1], sys.argv[2], float(sys.argv[3]), sys.argv[4]
out = open(f"/var/log/sf05-probe-{label}.log", "a", buffering=1)


def realtime():
    return time.clock_gettime(time.CLOCK_REALTIME)


def monotonic():
    return time.clock_gettime(time.CLOCK_MONOTONIC)


def log(text):
    out.write(f"{realtime():.3f} {monotonic():.3f} {text}\n")


def read(name):
    try:
        with open(f"/sys/class/net/{interface}/{name}") as f:
            return f.read().strip()
    except OSError as e:
        return f"E{e.errno}"


probe = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)


def address():
    try:
        packed = fcntl.ioctl(probe.fileno(), 0x8915, struct.pack("256s", interface.encode()[:15]))
        return socket.inet_ntoa(packed[20:24])
    except OSError:
        return "none"


state = {}


def change(key, value):
    if state.get(key) != value:
        log(f"{key} {state.get(key)} -> {value}")
        state[key] = value


counts = {}


def count(key):
    counts[key] = counts.get(key, 0) + 1


udp = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
udp.setblocking(False)
sequence = 0
tcp = None
tcp_started = 0.0
start = monotonic()
end = start + seconds
tick = start
next_tcp = start
next_report = start + 1
previous = (monotonic(), realtime())
log(f"start {label} gateway {gateway} interface {interface} for {seconds} s")
while monotonic() < end:
    now = monotonic()
    wall = realtime()
    if now - previous[0] > 0.5 or wall - previous[1] > 0.5:
        log(f"gap monotonic {now - previous[0]:.3f} s realtime {wall - previous[1]:.3f} s")
    previous = (now, wall)
    change("carrier", read("carrier"))
    change("operstate", read("operstate"))
    change("address", address())
    sequence += 1
    try:
        udp.sendto(f"{label} {sequence} {wall:.6f} {now:.6f}".encode(), (gateway, 47910))
        count("udp-ok")
        change("udp", "ok")
    except OSError as e:
        name = errno.errorcode.get(e.errno, str(e.errno))
        count(f"udp-{name}")
        change("udp", name)
    if tcp is not None:
        _, writable, _ = select.select([], [tcp], [], 0)
        result = None
        if writable:
            code = tcp.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR)
            result = "ok" if code == 0 else errno.errorcode.get(code, str(code))
        elif now - tcp_started > 0.09:
            result = "timeout"
        if result is not None:
            count(f"tcp-{result}")
            change("tcp", result)
            tcp.close()
            tcp = None
    if tcp is None and now >= next_tcp:
        next_tcp += 0.1
        tcp = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        tcp.setblocking(False)
        tcp_started = now
        code = tcp.connect_ex(("1.1.1.1", 443))
        if code not in (0, errno.EINPROGRESS):
            name = errno.errorcode.get(code, str(code))
            count(f"tcp-{name}")
            change("tcp", name)
            tcp.close()
            tcp = None
    if now >= next_report:
        log("second " + " ".join(f"{k}={v}" for k, v in sorted(counts.items())))
        counts = {}
        next_report += 1
        if next_report < now:
            next_report = now + 1
    tick += 0.01
    if tick < now - 0.1:
        tick = now
        next_tcp = now
    time.sleep(max(0.0, tick - monotonic()))
log("end")
