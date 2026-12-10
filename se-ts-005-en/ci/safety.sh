#!/bin/bash
# safety tests: preflight refuses conflicts (no change), cleanup keeps other files and rules, residue check (run as root)
L=/home/lab/lab.sh; U=/etc/systemd/system; D=/etc/systemd/system/se-ts-005-pricing@b1.service.d
snap(){ ls -d /opt/se-ts-lab-005 /etc/se-ts-lab-005 /var/lib/se-ts-lab-005 /var/lib/private/se-ts-005* /var/lib/se-ts-005* /var/log/se-ts-005* /var/log/private/se-ts-005* $U/se-ts-005* 2>/dev/null
  getent passwd se-ts-lab-005; ip -o -4 addr show dev lo | awk '{print $4}' | grep '^10\.250\.5\.'; nft list tables 2>/dev/null | grep se_ts_lab_005; tc qdisc show dev lo | grep -v noqueue; }
clear_conflicts(){ rm -rf "$D" /opt/se-ts-lab-005 /var/lib/private/se-ts-005-load; ip addr del 10.250.5.12/32 dev lo 2>/dev/null; nft delete table inet se_ts_lab_005 2>/dev/null; tc qdisc del dev lo root 2>/dev/null; true; }
case $1 in
preflight)
  if command -v dnf >/dev/null; then dnf -y -q install nftables iproute-tc >/dev/null 2>&1; else DEBIAN_FRONTEND=noninteractive apt-get -y -qq install nftables >/dev/null 2>&1; fi
  for t in dropin dangling statedir address nfttable loqdisc; do
    case $t in
      dropin)    mkdir -p $D; printf '[Service]\n# site sentinel\n' > $D/10-site.conf ;;
      dangling)  ln -s /nonexistent /opt/se-ts-lab-005 ;;
      statedir)  mkdir -p /var/lib/private/se-ts-005-load; touch /var/lib/private/se-ts-005-load/keep ;;
      address)   ip addr add 10.250.5.12/32 dev lo ;;
      nfttable)  nft add table inet se_ts_lab_005 ;;
      loqdisc)   tc qdisc add dev lo root netem delay 0ms ;;
    esac
    before=$(snap | sort; find $D -exec sha256sum {} + 2>/dev/null; ls -la $D 2>/dev/null); bash $L setup > pf.tmp 2>&1; rc=$?
    after=$(snap | sort; find $D -exec sha256sum {} + 2>/dev/null; ls -la $D 2>/dev/null)
    echo "## conflict=$t setup rc=$rc"; tail -4 pf.tmp
    if [[ $rc -ne 0 && "$before" == "$after" ]]; then echo "RESULT safety-preflight-$t OK (stopped, nothing changed)"; else echo "RESULT safety-preflight-$t NG"; diff <(echo "$before") <(echo "$after"); fi
    clear_conflicts
  done ;;
cleanup)
  mkdir -p $U/se-ts-005-api.service.d; printf '[Service]\n# student sentinel\n' > $U/se-ts-005-api.service.d/90-student.conf
  nft add table inet site_sentinel; ip addr add 10.250.6.1/32 dev lo
  bash $L cleanup -y > cl.tmp 2>&1; rc=$?; cat cl.tmp; echo "cleanup rc=$rc"
  [[ $rc -eq 0 ]] && echo "RESULT safety-cleanup-rc OK" || echo "RESULT safety-cleanup-rc NG"
  [[ -f $U/se-ts-005-api.service.d/90-student.conf ]] && echo "RESULT safety-sentinel-dropin OK (kept)" || echo "RESULT safety-sentinel-dropin NG"
  nft list table inet site_sentinel >/dev/null 2>&1 && ip -o addr show dev lo | grep -qw 10.250.6.1 && echo "RESULT safety-sentinel-net OK (kept)" || echo "RESULT safety-sentinel-net NG"
  ls -l /root/se-ts-lab-005-pkgs.changed.*.txt 2>&1
  rm -rf $U/se-ts-005-api.service.d; nft delete table inet site_sentinel; ip addr del 10.250.6.1/32 dev lo; systemctl daemon-reload
  echo "## residue (after removing the sentinels)"; res=$(snap; systemctl list-units 'se-ts-005-*' --all --no-legend)
  echo "${res:-none}"; [[ -z $res ]] && echo "RESULT safety-residue OK" || echo "RESULT safety-residue NG" ;;
esac
