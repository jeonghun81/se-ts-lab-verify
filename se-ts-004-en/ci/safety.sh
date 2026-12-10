#!/bin/bash
# safety tests: preflight refuses conflicts (no change), cleanup keeps other files, residue check (run as root)
L=/home/lab/lab.sh; U=/etc/systemd/system; D=/etc/systemd/system/se-ts-004-api.service.d; LR=/etc/logrotate.d/se-ts-004-api
snap(){ ls -d /opt/se-ts-lab-004 /etc/se-ts-lab-004 /var/lib/se-ts-lab-004 /srv/se-ts-lab-004 /var/lib/private/se-ts-004* /var/lib/se-ts-004* /var/log/se-ts-004* /var/log/private/se-ts-004* $U/se-ts-004* $LR 2>/dev/null; getent passwd se-ts-lab-004; losetup -l | grep se-ts-lab-004; findmnt -rn /srv/se-ts-lab-004; }
clear_conflicts(){ rm -rf "$D" /opt/se-ts-lab-004 /var/lib/private/se-ts-004-load /srv/se-ts-lab-004 "$LR"; }
case $1 in
preflight)
  for t in dropin dangling statedir volmnt logrotate; do
    case $t in
      dropin)    mkdir -p $D; printf '[Service]\n# site sentinel\n' > $D/10-site.conf ;;
      dangling)  ln -s /nonexistent /opt/se-ts-lab-004 ;;
      statedir)  mkdir -p /var/lib/private/se-ts-004-load; touch /var/lib/private/se-ts-004-load/keep ;;
      volmnt)    mkdir -p /srv/se-ts-lab-004; touch /srv/se-ts-lab-004/keep ;;
      logrotate) printf '/srv/se-ts-lab-004/logs/api.log {\n    weekly\n}\n' > $LR ;;
    esac
    before=$(snap | sort; find $D /srv/se-ts-lab-004 $LR -exec sha256sum {} + 2>/dev/null; ls -la $D 2>/dev/null); bash $L setup > pf.tmp 2>&1; rc=$?
    after=$(snap | sort; find $D /srv/se-ts-lab-004 $LR -exec sha256sum {} + 2>/dev/null; ls -la $D 2>/dev/null)
    echo "## conflict=$t setup rc=$rc"; tail -4 pf.tmp
    if [[ $rc -ne 0 && "$before" == "$after" ]]; then echo "RESULT safety-preflight-$t OK (stopped, nothing changed)"; else echo "RESULT safety-preflight-$t NG"; diff <(echo "$before") <(echo "$after"); fi
    clear_conflicts
  done ;;
cleanup)
  mkdir -p $D; printf '[Service]\n# student sentinel\n' > $D/90-student.conf; printf '/var/log/site.log {\n    weekly\n}\n' > /etc/logrotate.d/zz-site-sentinel
  bash $L cleanup -y > cl.tmp 2>&1; rc=$?; cat cl.tmp; echo "cleanup rc=$rc"
  [[ $rc -eq 0 ]] && echo "RESULT safety-cleanup-rc OK" || echo "RESULT safety-cleanup-rc NG"
  [[ -f $D/90-student.conf ]] && echo "RESULT safety-sentinel-dropin OK (kept)" || echo "RESULT safety-sentinel-dropin NG"
  [[ -f /etc/logrotate.d/zz-site-sentinel ]] && echo "RESULT safety-sentinel-logrotate OK (kept)" || echo "RESULT safety-sentinel-logrotate NG"
  ls -l /root/se-ts-lab-004-pkgs.changed.*.txt 2>&1
  rm -rf "$D" /etc/logrotate.d/zz-site-sentinel; systemctl daemon-reload
  echo "## residue (after removing the sentinels)"; res=$(snap; systemctl list-units 'se-ts-004-*' --all --no-legend)
  echo "${res:-none}"; [[ -z $res ]] && echo "RESULT safety-residue OK" || echo "RESULT safety-residue NG" ;;
esac
