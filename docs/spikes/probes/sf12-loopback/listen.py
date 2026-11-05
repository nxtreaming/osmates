# SF-12 probes P1 and P2, the Mac's side (python3, the person's account, no root).
# listen.py <gateway> <folder> <seconds> [base]: binds UDP and TCP on 127.0.0.1, ::1, the network's .1, the Mac's LAN
# address and the wildcard (base to base + 5), a UDP socket on 127.0.0.1 connected to another (base + 7, base + 8), a
# UDP socket on the bridge's IPv6 address connected to an unused address of its /64 (base + 9), and on base + 6 a
# socket bound to [::1] alone beside a wildcard one that joins ff02::1:2 on the bridge. Writes <folder>/plan.json for
# Tests/OSMatesIntegrationTests/Fixtures/raw-frames.py, records for <seconds> what arrives, then writes
# <folder>/listen.json: datagrams by service, accepts, each connected socket's SO_ERROR and `netstat -anL -p tcp` for
# the ports.
import ipaddress, json, os, select, socket, subprocess, sys, time, uuid

gateway, folder, seconds = sys.argv[1], sys.argv[2], float(sys.argv[3])
base = int(sys.argv[4]) if len(sys.argv) > 4 else 34000

def interfaces():
    lines = subprocess.run(["ifconfig"], capture_output=True, text=True).stdout.splitlines()
    found, name = [], None
    for line in lines:
        if line and not line[0].isspace():
            name = line.split(":")[0]
        words = line.split()
        if len(words) > 1 and words[0] in ("inet", "inet6"):
            found.append((name, words[1].split("%")[0]))
    return found

# A host-only network's bridge can take its address after the guest's lease.
for attempt in range(30):
    table = interfaces()
    bridge = next((name for name, address in table if address == gateway), None)
    if bridge: break
    time.sleep(1)
if bridge is None:
    raise SystemExit(f"no interface holds {gateway!r}")
bridge6 = next((a for n, a in table if n == bridge and a.startswith("fd")), None)
lan = next((a for n, a in table if n not in (bridge, "lo0") and "." in a and not n.startswith(("utun", "bridge", "vmenet"))), None)

sockets, tags = [], {}
def bound(address, port, kind, reuse_port=False):
    family = socket.AF_INET6 if ":" in address else socket.AF_INET
    s = socket.socket(family, kind)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    if reuse_port: s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
    if family == socket.AF_INET6: s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
    s.bind((address, port))
    if kind == socket.SOCK_STREAM: s.listen(16)
    s.setblocking(False)
    sockets.append(s)
    return s

services = {"loopback4": "127.0.0.1", "loopback6": "::1", "gateway4": gateway, "lan4": lan, "any4": "0.0.0.0", "any6": "::"}
for offset, (service, address) in enumerate(services.items()):
    if address is None: continue
    for kind, transport in ((socket.SOCK_DGRAM, "udp"), (socket.SOCK_STREAM, "tcp")):
        tags[bound(address, base + offset, kind)] = (service, transport)
alone = bound("::1", base + 6, socket.SOCK_DGRAM, True)
group = bound("::", base + 6, socket.SOCK_DGRAM, True)
group.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_JOIN_GROUP, socket.inet_pton(socket.AF_INET6, "ff02::1:2") + socket.if_nametoindex(bridge).to_bytes(4, sys.byteorder))
tags[alone], tags[group] = ("multicast-loopback6", "udp"), ("multicast-any6", "udp")
pair = bound("127.0.0.1", base + 7, socket.SOCK_DGRAM)
pair.connect(("127.0.0.1", base + 8))
tags[pair] = ("loopback-pair", "udp")
bridge_pair, unused = None, None
if bridge6:
    network = ipaddress.ip_network(bridge6 + "/64", strict=False)
    unused = str(network.network_address + 0x7777)
    try:
        bridge_pair = bound(bridge6, base + 9, socket.SOCK_DGRAM)
        bridge_pair.connect((unused, base + 10))
        tags[bridge_pair] = ("bridge-pair", "udp")
    except OSError as error:
        print("no socket on", bridge6, error, flush=True)
        bridge_pair = None

nonce = "sf12-" + uuid.uuid4().hex[:8]
broadcast = str(ipaddress.ip_network(gateway + "/24", strict=False).broadcast_address)
plan = []
def add(kind, destination, port, mac="auto", **extra):
    source = "ll" if destination.startswith("fe80") else ("v6" if ":" in destination else "v4")
    label = f"{kind} {destination} {port}" + (" mac" if mac == "mac" else "")
    plan.append(dict(kind=kind, src=source, dst=destination, dport=port, data=f"{nonce} {label}", label=label, mac=mac, **extra))
forms = ["127.0.0.1", "127.0.0.2", "0.0.0.0", "::1", "::", "::ffff:127.0.0.1", "ff01::1", "fe80::1", "::7f00:1", gateway] + ([lan] if lan else [])
for destination in forms:
    for offset in range(6):
        add("udp", destination, base + offset, "mac")
        add("syn", destination, base + offset, "mac")
    add("echo", destination, 0, "mac")
for group_address in ("ff02::1", "ff02::fb", "ff02::1:2"):
    add("udp", group_address, base + 6)
    add("udp", group_address, base + 6, "mac")
lan_broadcast = str(ipaddress.ip_network(lan + "/24", strict=False).broadcast_address) if lan else None
for target in [broadcast, "255.255.255.255", "224.0.0.1"] + ([lan_broadcast] if lan_broadcast else []):
    add("udp", target, base + 4, "mac")
    add("udp", target, base + 6, "mac")
add("error", gateway, 0, "mac", quote=dict(src="127.0.0.1", sport=base + 7, dst="127.0.0.1", dport=base + 8))
if bridge6:
    add("error", bridge6, 0, "mac", quote=dict(src="::1", sport=53, dst="::1", dport=5353))
    add("fragerror", bridge6, 0, "mac", quote=dict(src=bridge6, sport=base + 9, dst=unused, dport=base + 10))
plan.append(dict(kind="ra", dst="ff02::2"))
json.dump(plan, open(os.path.join(folder, "plan.json"), "w"))
print(json.dumps(dict(nonce=nonce, base=base, bridge=bridge, bridge6=bridge6, lan=lan, gateway=gateway)), flush=True)

received = []
end = time.time() + seconds
while time.time() < end:
    readable, _, _ = select.select(sockets, [], [], 0.2)
    for s in readable:
        service, transport = tags.get(s, ("other", "udp"))
        try:
            if transport == "tcp":
                connection, peer = s.accept()
                connection.close()
                received.append(dict(service=service, transport="tcp", text=f"accepted from {peer[0]}"))
            else:
                data, peer = s.recvfrom(2048)
                received.append(dict(service=service, transport="udp", text=data.decode(errors="replace"), peer=peer[0]))
        except (BlockingIOError, ConnectionRefusedError, OSError) as error:
            received.append(dict(service=service, transport=transport, text=f"error {error}"))
errors = dict(loopback_pair=pair.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR))
if bridge_pair: errors["bridge_pair"] = bridge_pair.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR)
netstat = [l for l in subprocess.run(["netstat", "-anL", "-p", "tcp"], capture_output=True, text=True).stdout.splitlines() if any(f".{base + o} " in l for o in range(6))]
json.dump(dict(nonce=nonce, base=base, received=received, errors=errors, netstat=netstat), open(os.path.join(folder, "listen.json"), "w"), indent=1)
print(json.dumps(dict(received=len(received), errors=errors)), flush=True)
