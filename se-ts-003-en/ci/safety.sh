#!/bin/bash
# safety tests: preflight refuses conflicts (no change), cleanup keeps other files, residue check (run as root)
L=/home/lab/lab.sh; U=/etc/systemd/system; D=/etc/systemd/system/se-ts-003-api.service.d; C=/etc/systemd/system.control/se-ts-003-api.service.d
snap(){ ls -d /opt/se-ts-lab-003 /etc/se-ts-lab-003 /var/lib/se-ts-lab-003 /srv/se-ts-lab-003 /var/lib/private/se-ts-003* /var/lib/se-ts-003* /var/log/se-ts-003* /var/log/private/se-ts-003* $U/se-ts-003* /run/systemd/system.control/se-ts-003* /etc/systemd/system.control/se-ts-003* 2>/dev/null; getent passwd se-ts-lab-003; lsmod | grep -w scsi_debug; swapon --show --noheadings | grep se-ts-lab-003; }
clear_conflicts(){ rm -rf /etc/systemd/system/se-ts-003-api.service.d /opt/se-ts-lab-003 /var/lib/private/se-ts-003-load /srv/se-ts-lab-003; }
case $1 in
preflight)
  for t in dropin dangling statedir unmarked40 link40 volmnt; do
    case $t in
      dropin)     mkdir -p $D; printf '[Service]\n# site sentinel\n' > $D/10-site.conf ;;
      dangling)   ln -s /nonexistent /opt/se-ts-lab-003 ;;
      statedir)   mkdir -p /var/lib/private/se-ts-003-load; touch /var/lib/private/se-ts-003-load/keep ;;
      unmarked40) mkdir -p $D; printf '[Service]\nMemoryMax=9G\n' > $D/40-memory.conf ;;
      link40)     mkdir -p $D; ln -s /nonexistent $D/40-memory.conf ;;
      volmnt)     mkdir -p /srv/se-ts-lab-003; touch /srv/se-ts-lab-003/keep ;;
    esac
    before=$(snap | sort; find $D /srv/se-ts-lab-003 -exec sha256sum {} + 2>/dev/null; ls -la $D 2>/dev/null); bash $L setup > pf.tmp 2>&1; rc=$?
    after=$(snap | sort; find $D /srv/se-ts-lab-003 -exec sha256sum {} + 2>/dev/null; ls -la $D 2>/dev/null)
    echo "## conflict=$t setup rc=$rc"; tail -4 pf.tmp
    if [[ $rc -ne 0 && "$before" == "$after" ]]; then echo "RESULT safety-preflight-$t OK (stopped, nothing changed)"; else echo "RESULT safety-preflight-$t NG"; diff <(echo "$before") <(echo "$after"); fi
    clear_conflicts
  done ;;
cleanup)
  mkdir -p $D $C; printf '[Service]\n# student sentinel\n' > $D/90-student.conf; printf '[Service]\n# other sentinel\n' > $C/60-other.conf
  bash $L cleanup -y > cl.tmp 2>&1; rc=$?; cat cl.tmp; echo "cleanup rc=$rc"
  [[ $rc -eq 0 ]] && echo "RESULT safety-cleanup-rc OK" || echo "RESULT safety-cleanup-rc NG"
  [[ -f $D/90-student.conf ]] && echo "RESULT safety-sentinel-dropin OK (kept)" || echo "RESULT safety-sentinel-dropin NG"
  [[ -f $C/60-other.conf ]] && echo "RESULT safety-sentinel-control OK (kept)" || echo "RESULT safety-sentinel-control NG"
  ls -l /root/se-ts-lab-003-pkgs.changed.*.txt 2>&1
  rm -rf /etc/systemd/system/se-ts-003-api.service.d /etc/systemd/system.control/se-ts-003-api.service.d; rmdir /etc/systemd/system.control 2>/dev/null; systemctl daemon-reload
  echo "## residue (after removing the sentinels)"; res=$(snap; systemctl list-units 'se-ts-003-*' --all --no-legend)
  echo "${res:-none}"; [[ -z $res ]] && echo "RESULT safety-residue OK" || echo "RESULT safety-residue NG" ;;
esac
