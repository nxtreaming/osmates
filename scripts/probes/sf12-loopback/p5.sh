#!/bin/sh
# Windows loopback probe: what a Windows guest sends on its own. CLI=<osmates> OUT=<folder> BASE=<Windows base> sh p5.sh
# A fresh clone of the base, open on the engine: pktmon (built in) captures the NIC from the agent's first answer for 3
# minutes, through NCSI, a Windows Update scan and a TcpClient to the Mac's .1 and LAN address on listen.py's ports;
# then the capture as text, the IPv6 addresses' origins, and the clone is deleted. Never starts or changes the base.
set -u
HERE=${HERE:-$(cd "$(dirname "$0")" && pwd)}
NAME=sf12-p5-$(date +%s | tail -c 6)
mkdir -p "$OUT"
echo "$NAME" > "$OUT/machine.txt"
ps() { "$CLI" vm exec "$NAME" -- powershell.exe -NoProfile -Command "$1"; }

"$CLI" vm clone "$BASE" "$NAME"
"$CLI" vm start "$NAME" --wait agent
# The NIC alone and 128 bytes a packet, in a file that does not wrap within the 3 minutes: a circular 512 MB log of
# whole packets at every component kept only an update download's last 6 seconds.
"$CLI" vm exec "$NAME" -- pktmon start --capture --comp nics --pkt-size 128 --file-size 4096 --file-name 'C:\sf12.etl' > "$OUT/pktmon-start.txt" 2>&1
gw=$(ps "(Get-NetRoute -DestinationPrefix '0.0.0.0/0' | Select-Object -First 1).NextHop" | tr -d '\r')
python3 -I "$HERE/listen.py" "$gw" "$OUT" 200 > "$OUT/listen.out" 2>&1 &
listening=$!
waited=0
until [ -f "$OUT/plan.json" ] || [ $waited -ge 100 ]; do sleep 0.1; waited=$((waited + 1)); done
base=$(sed -n 's/.*"base": \([0-9]*\).*/\1/p' "$OUT/listen.out" | head -1)
lan=$(sed -n 's/.*"lan": "\([^"]*\)".*/\1/p' "$OUT/listen.out" | head -1)
ps "try { (Invoke-WebRequest http://www.msftconnecttest.com/connecttest.txt -UseBasicParsing -TimeoutSec 10).StatusCode } catch { \$_.Exception.Message }" > "$OUT/ncsi.txt" 2>&1
"$CLI" vm exec "$NAME" -- UsoClient.exe StartScan > "$OUT/uso.txt" 2>&1
for target in "$gw $((base + 2))" "$lan $((base + 3))"; do
  set -- $target
  ps "\$c = [System.Net.Sockets.TcpClient]::new(); try { if (\$c.ConnectAsync('$1', $2).Wait(5000)) { 'connected' } else { 'timeout' } } catch { 'refused' } finally { \$c.Dispose() }" >> "$OUT/tcpclient.txt" 2>&1
done
wait $listening
"$CLI" vm exec "$NAME" -- pktmon stop > "$OUT/pktmon-stop.txt" 2>&1
"$CLI" vm exec "$NAME" -- pktmon etl2txt 'C:\sf12.etl' --out 'C:\sf12.txt' > "$OUT/pktmon-format.txt" 2>&1
"$CLI" vm copy "$NAME:C:/sf12.txt" "$OUT/pktmon.txt"
ps "Get-NetIPAddress -AddressFamily IPv6 | Format-Table IPAddress,PrefixOrigin,SuffixOrigin -AutoSize | Out-String -Width 200" > "$OUT/ipv6.txt" 2>&1
"$CLI" vm info "$NAME" > "$OUT/info.txt" 2>&1
"$CLI" vm stop --force "$NAME"
"$CLI" vm delete "$NAME"
echo PROBE-END
