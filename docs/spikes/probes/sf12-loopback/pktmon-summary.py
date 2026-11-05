# pktmon-summary.py <pktmon.txt> <guest MAC>: what a Windows guest sent, from `pktmon etl2txt`'s text, read as data:
# each destination address with its count, the lines of ICMP errors and of fragments, and which destinations fall in
# SF-12's never set or are IPv6 multicast UDP. Prints Markdown.
import collections, ipaddress, re, sys

text = open(sys.argv[1], encoding="utf-8", errors="replace").read()
guest = sys.argv[2].lower().replace("-", ":")
pattern = re.compile(r"([0-9a-f:.]+?)(?:\.(\d+))? > ([0-9a-f:.]+?)(?:\.(\d+))?: (\w+)", re.IGNORECASE)
destinations = collections.Counter()
errors, fragments, never, multicast_udp = [], [], set(), set()
for line in text.splitlines():
    if guest not in line.lower():
        continue
    head = line.lower().split(guest, 1)[1]
    if not head.lstrip().startswith(">"):
        continue
    match = pattern.search(line)
    if not match:
        continue
    destination = match.group(3)
    try:
        address = ipaddress.ip_address(destination)
    except ValueError:
        continue
    destinations[str(address)] += 1
    lowered = line.lower()
    if "unreachable" in lowered or "time exceeded" in lowered or "parameter problem" in lowered or "too big" in lowered:
        errors.append(line.strip())
    if "frag" in lowered:
        fragments.append(line.strip())
    if address.is_loopback or address.is_unspecified or (address.version == 4 and address.packed[0] in (0, 127)) \
            or (address.version == 6 and (address.ipv4_mapped is not None or (address.is_multicast and address.packed[1] & 0x0F == 1))):
        never.add(str(address))
    if address.version == 6 and address.is_multicast and " udp" in lowered:
        multicast_udp.add(str(address))
print("| Destination | Frames |\n|---|---|")
for address, count in destinations.most_common():
    print(f"| {address} | {count} |")
print(f"\nNever set: {sorted(never) or 'none'}; IPv6 multicast UDP: {sorted(multicast_udp) or 'none'}")
print(f"ICMP errors: {len(errors)}; fragments: {len(fragments)}")
for line in (errors + fragments)[:20]:
    print("    " + line[:200])
