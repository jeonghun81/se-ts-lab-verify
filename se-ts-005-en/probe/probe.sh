#!/bin/bash
# probe 1 for SE-TS-005: lo addresses, nft SYN drop, tc htb rate limit by source, refused, tools
exec 2>&1
. /etc/os-release; echo "== $PRETTY_NAME $(uname -r)"
if command -v dnf >/dev/null; then dnf -y -q install nftables iproute-tc tcpdump curl python3 nmap-ncat bind-utils >/dev/null; else apt-get -qq update; DEBIAN_FRONTEND=noninteractive apt-get -y -qq install nftables iproute2 tcpdump curl python3 netcat-openbsd dnsutils >/dev/null; fi
nft --version; tc -V; ss -V; tcpdump --version | head -1; curl --version | head -1
echo "firewalld: $(systemctl is-active firewalld 2>&1) nftables.service: $(systemctl is-active nftables 2>&1) ufw: $(systemctl is-active ufw 2>&1)"
nft list tables
for i in 11 12 13; do ip addr add 10.250.5.$i/32 dev lo; done
ip -4 addr show lo
python3 /home/lab/srv.py 10.250.5.11 9105 & python3 /home/lab/srv.py 127.0.0.1 9105 & python3 /home/lab/srv.py 10.250.5.13 9105 &
sleep 2
W='connect=%{time_connect} ttfb=%{time_starttransfer} total=%{time_total} code=%{http_code} size=%{size_download}\n'
t(){ for i in 11 12 13; do echo -n "$1 b$i "; curl -s -o /dev/null --connect-timeout 3 -m 10 -w "$W" http://10.250.5.$i:9105/$2; echo " rc=$?"; done; }
echo "== baseline (b2 listens on 127.0.0.1 only -> refused)"; t base small; t base big
echo "== nft drop SYN to b3"
nft add table inet setslab005; nft add chain inet setslab005 in '{ type filter hook input priority -10; policy accept; }'
nft add rule inet setslab005 in ip daddr 10.250.5.13 tcp dport 9105 tcp flags syn drop comment '"OPS-probe"'
nft -a list table inet setslab005
t drop small &
sleep 1; ss -tan state syn-sent; wait
nft delete table inet setslab005
echo "== tc htb 2mbit on replies from b3"
lsmod | grep -E 'sch_htb|cls_u32|sch_netem|sch_tbf' || true
tc qdisc add dev lo root handle 1: htb default 10 r2q 1000 && tc class add dev lo parent 1: classid 1:10 htb rate 20gbit && tc class add dev lo parent 1: classid 1:20 htb rate 2mbit ceil 2mbit && tc filter add dev lo parent 1: protocol ip prio 1 u32 match ip src 10.250.5.13/32 match ip sport 9105 0xffff flowid 1:20; echo "tc rc=$?"
tc -s qdisc show dev lo; tc class show dev lo; tc filter show dev lo
t htb small; t htb big
tc qdisc del dev lo root
echo "== netem available?"; tc qdisc add dev lo root netem delay 1ms && echo NETEM-OK && tc qdisc del dev lo root || echo NETEM-NO
echo "== cpu quota"; systemd-run --unit probe-cpu -p CPUQuota=5% python3 /home/lab/srv.py 10.250.5.12 9105; sleep 2
for k in 1 2 3; do curl -s -o /dev/null -w "$W" http://10.250.5.12:9105/big; done
systemctl stop probe-cpu
echo "== nc and dig"; nc -vz -w 3 10.250.5.11 9105; nc -vz -w 3 10.250.5.12 9105; getent hosts localhost
kill %1 %2 %3 2>/dev/null; for i in 11 12 13; do ip addr del 10.250.5.$i/32 dev lo; done
echo PROBE-DONE
