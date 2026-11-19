#!/bin/sh
# throughput.sh <work dir> <interface> [LAN peer]: see README.md.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../.." && pwd)
probe=$repo/.build/bridged-probe/BridgedProbe.app/Contents/MacOS/bridged-probe
iperf=$repo/.cache/test-tools/bench/macos/iperf3
[ $# -ge 2 ] || { echo "usage: throughput.sh <work dir> <interface> [LAN peer]"; exit 2; }
work=$1
interface=$2
peer=${3:-}
peer_ssh=${PEER_SSH:-}
peer_iperf=${PEER_IPERF:-iperf3}
rows=${ROWS:-nat nat-relay bridged}
[ -x "$probe" ] || { echo "build the probe first: sh $here/build.sh <identity>"; exit 2; }
[ -x "$iperf" ] || { echo "build iperf3 first: make .cache/test-tools/bench/macos/iperf3"; exit 2; }
lan=$(ipconfig getifaddr "$interface") || { echo "$interface has no IPv4 address"; exit 2; }
lan_mac=$(ifconfig "$interface" ether | awk '/ether/ { print $2 }')
inbound_from=mac
[ -n "$peer" ] && [ -n "$peer_ssh" ] && inbound_from="mac peer"
mkdir -p "$work"
if [ ! -f "$work/disk.raw" ]; then
    base=https://cloud.debian.org/images/cloud/trixie/latest
    curl -fsSL -o "$work/debian-13-genericcloud-arm64.tar.xz" "$base/debian-13-genericcloud-arm64.tar.xz"
    curl -fsSL -o "$work/SHA512SUMS" "$base/SHA512SUMS"
    (cd "$work" && grep ' debian-13-genericcloud-arm64.tar.xz$' SHA512SUMS | shasum -a 512 -c -)
    tar -xJf "$work/debian-13-genericcloud-arm64.tar.xz" -C "$work" disk.raw
    rm "$work/debian-13-genericcloud-arm64.tar.xz"
fi
"$iperf" -s -p 5201 > "$work/iperf3-server.log" 2>&1 &
server=$!
guest=
trap 'kill "$server" $guest 2> /dev/null || true' EXIT INT TERM
{
    echo "interface $interface ($lan_mac), the Mac's address $lan, peer ${peer:-none}, rows $rows"
    echo "connections into a bridged guest from: $inbound_from"
    [ -n "$peer" ] && [ -z "$peer_ssh" ] && echo "none from the peer: PEER_SSH is not set"
    sw_vers | tr '\n' ' '
    echo
    "$iperf" --version | head -1
} > "$work/run.txt"
echo "row,target,host,direction,run,bits_per_second" > "$work/samples.csv"

octets() {
    tr 'A-F' 'a-f' | awk -F: 'NF == 6 { for (i = 1; i <= NF; i++) printf "%s%s", (i > 1 ? ":" : ""), (length($i) < 2 ? "0" $i : $i); print "" }'
}

listening() {
    tries=0
    while [ "$tries" -lt 1100 ] && kill -0 "$2" 2> /dev/null; do
        line=$(grep "OSMATES-PROBE listening from=$3 " "$1" | tail -1)
        if [ -n "$line" ]; then
            echo "$line"
            return 0
        fi
        tries=$((tries + 1))
        sleep 1
    done
    return 1
}

# The guest listens once for each of $inbound_from in turn, so each connection waits for its line.
inbound() {
    for from in $inbound_from; do
        if ! line=$(listening "$dir/run.log" "$guest" "$from"); then
            echo "inbound from=$from: the guest never listened" >> "$dir/inbound.log"
            return 0
        fi
        address=$(echo "$line" | sed 's/.* address=\([^ ]*\).*/\1/')
        guest_mac=$(echo "$line" | sed 's/.* mac=\([^ ]*\).*/\1/')
        if [ "$from" = mac ]; then
            "$iperf" -c "$address" -p 5201 -t 3 -J > "$dir/inbound-$from.json" 2>&1 || true
        else
            ssh -o BatchMode=yes -o ConnectTimeout=10 "$peer_ssh" "$peer_iperf -c $address -p 5201 -t 3 -J" \
                > "$dir/inbound-$from.json" 2>&1 || true
        fi
        bps=$(plutil -extract end.sum_received.bits_per_second raw -o - "$dir/inbound-$from.json" 2> /dev/null \
            | cut -d. -f1) || bps=
        echo "$row,$from,$address,inbound,1,${bps:-error}" >> "$work/samples.csv"
        echo "inbound from=$from to $address: bits_per_second=${bps:-error}" >> "$dir/inbound.log"
        [ "$from" = peer ] || continue
        seen=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "$peer_ssh" "arp -an" 2> /dev/null \
            | grep -F "($address)" | sed -n 's/.* at \([0-9a-fA-F:]*\).*/\1/p' | head -1 | octets) || seen=
        if [ -z "$seen" ]; then
            verdict="no entry"
        elif [ "$seen" = "$guest_mac" ]; then
            verdict="the guest's MAC"
        elif [ "$seen" = "$lan_mac" ]; then
            verdict="$interface's MAC"
        else
            verdict="another MAC"
        fi
        echo "the peer's ARP entry for $address: ${seen:-none}; the guest's MAC $guest_mac, $interface's $lan_mac: $verdict" \
            >> "$dir/inbound.log"
    done
}

for row in $rows; do
    dir=$work/$row
    rm -rf "$dir"
    mkdir -p "$dir/seed"
    case $row in
        bridged*)
            targets="mac=$lan"
            listeners=$inbound_from
            ;;
        *)
            targets="mac=gateway"
            listeners=
            ;;
    esac
    [ -n "$peer" ] && targets="$targets peer=$peer"
    sed -e "s|__TARGETS__|$targets|" -e "s|__INBOUND__|$listeners|" > "$dir/seed/user-data" <<'USERDATA'
#cloud-config
write_files:
  - path: /usr/local/sbin/bridged-throughput
    permissions: '0755'
    content: |
      #!/bin/sh
      say() { echo "OSMATES-PROBE $*" > /dev/hvc0; }
      gw=$(ip -4 route show default | awk '{print $3; exit}')
      dev=$(ip -4 route show default | awk '{print $5; exit}')
      address=$(ip -4 -o addr show dev "$dev" | awk '{print $4}')
      say "ready address=$address gateway=$gw mtu=$(cat /sys/class/net/$dev/mtu)"
      export DEBIAN_FRONTEND=noninteractive
      start=$(date +%s)
      if apt-get update -qq > /tmp/apt.log 2>&1 && apt-get install -y -qq iperf3 >> /tmp/apt.log 2>&1; then
        say "iperf3 installed in $(( $(date +%s) - start )) s"
      else
        say "iperf3 not installed: $(tail -1 /tmp/apt.log)"
      fi
      for target in __TARGETS__; do
        name=${target%%=*}
        host=${target#*=}
        [ "$host" = gateway ] && host=$gw
        for direction in up down; do
          flag=
          [ "$direction" = down ] && flag=-R
          for run in 1 2 3; do
            iperf3 -c "$host" -t 10 $flag -J > /tmp/iperf3.json 2> /dev/null
            bps=$(python3 -c 'import json; print(int(json.load(open("/tmp/iperf3.json"))["end"]["sum_received"]["bits_per_second"]))' 2> /dev/null)
            say "iperf3 target=$name host=$host direction=$direction run=$run bits_per_second=${bps:-error}"
          done
        done
      done
      for from in __INBOUND__; do
        timeout 120 iperf3 -s -1 -p 5201 > /dev/null 2>&1 &
        server=$!
        sleep 1
        say "listening from=$from address=${address%/*} mac=$(cat /sys/class/net/$dev/address)"
        if wait "$server"; then
          say "inbound from=$from served"
        else
          say "inbound from=$from none within 120 s"
        fi
      done
      say done
runcmd:
  - [sh, -c, '/usr/local/sbin/bridged-throughput']
USERDATA
    printf 'instance-id: bridged-%s-%s\nlocal-hostname: bridged-probe\n' "$row" "$(date +%s)" > "$dir/seed/meta-data"
    hdiutil makehybrid -quiet -iso -joliet -default-volume-name cidata -o "$dir/seed.iso" "$dir/seed"
    cp -c "$work/disk.raw" "$dir/disk.img"
    echo "load $(sysctl -n vm.loadavg)" > "$dir/run.log"
    perl -e 'alarm 1200; exec @ARGV' "$probe" guest "$row" "$dir/disk.img" "$dir/seed.iso" "$dir" "$interface" 900 \
        >> "$dir/run.log" 2>&1 &
    guest=$!
    [ -n "$listeners" ] && inbound
    wait "$guest" || echo "row $row exit $?" >> "$dir/run.log"
    guest=
    echo "load $(sysctl -n vm.loadavg)" >> "$dir/run.log"
    sed -n "s/.*OSMATES-PROBE iperf3 target=\([^ ]*\) host=\([^ ]*\) direction=\([^ ]*\) run=\([^ ]*\) bits_per_second=\([^ ]*\).*/$row,\1,\2,\3,\4,\5/p" \
        "$dir/run.log" >> "$work/samples.csv"
    rm -f "$dir/disk.img"
    echo "row $row: $(grep -c "^$row," "$work/samples.csv") samples"
done
grep -v '^row,' "$work/samples.csv" | grep -v ',error$' | sort -t, -k1,1 -k2,2 -k4,4 -k6,6g | awk -F, '
    function flush() { if (n) printf "%s %s %s: %.2f Gbit/s of %d runs\n", r, t, d, (n % 2 ? v[(n + 1) / 2] : (v[n / 2] + v[n / 2 + 1]) / 2) / 1e9, n }
    $1 != r || $2 != t || $4 != d { flush(); r = $1; t = $2; d = $4; n = 0 }
    { v[++n] = $6 }
    END { flush() }' | tee "$work/summary.txt"
