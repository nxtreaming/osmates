# summarize.py <round folder>...: what reached each of listen.py's services in each round, the connected sockets'
# errors and the TCP listeners' queues (qlen/incqlen/maxqlen), as Markdown. Reads only listen.json, as data.
import json, sys
from collections import defaultdict

for folder in sys.argv[1:]:
    data = json.load(open(folder.rstrip("/") + "/listen.json"))
    reached = defaultdict(set)
    for entry in data["received"]:
        text = entry["text"]
        if text.startswith(data["nonce"]):
            text = text[len(data["nonce"]) + 1:]
        reached[entry["service"]].add(text if entry["transport"] == "udp" else "tcp " + text)
    print(f"### {folder.rstrip('/').split('/')[-1]}\n")
    print("| Service | What reached it |")
    print("|---|---|")
    for service in ["loopback4", "loopback6", "gateway4", "lan4", "any4", "any6", "multicast-loopback6", "multicast-any6",
                    "loopback-pair", "bridge-pair"]:
        print(f"| {service} | {', '.join(sorted(reached.get(service, []))) or 'nothing'} |")
    print(f"\nSO_ERROR: {data['errors']}; queues: "
          + ", ".join(f"{line.split()[1]} {line.split()[0]}" for line in data["netstat"]) + "\n")
