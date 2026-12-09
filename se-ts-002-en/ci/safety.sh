#!/bin/bash
# safety tests: preflight refuses conflicts (no change), cleanup keeps other files, residue check (run as root)
L=/home/lab/lab.sh; U=/etc/systemd/system; D=$U/se-ts-002-api.service.d; C=/etc/systemd/system.control/se-ts-002-api.service.d
snap(){ ls -d /opt/se-ts-lab-002 /etc/se-ts-lab-002 /var/lib/se-ts-lab-002 /var/lib/private/se-ts-002* /var/lib/se-ts-002* /var/log/se-ts-002* /var/log/private/se-ts-002* $U/se-ts-002* $U/se_ts_002* /run/systemd/system.control/se-ts-002* /etc/systemd/system.control/se-ts-002* /run/systemd/system.control/se_ts_002* /etc/systemd/system.control/se_ts_002* 2>/dev/null; }
case $1 in
preflight)
  for t in dropin dangling statedir unmarked40 link40 slice; do
    case $t in
      dropin)     mkdir -p $D; printf '[Service]\n# site sentinel\n' > $D/10-site.conf ;;
      dangling)   ln -s /nonexistent /opt/se-ts-lab-002 ;;
      statedir)   mkdir -p /var/lib/private/se-ts-002-backup; touch /var/lib/private/se-ts-002-backup/keep ;;
      unmarked40) mkdir -p $D; printf '[Service]\nMemoryMax=9G\n' > $D/40-memory.conf ;;
      link40)     mkdir -p $D; ln -s /nonexistent $D/40-memory.conf ;;
      slice)      printf '[Slice]\nMemoryMax=3G\n' > $U/se_ts_002.slice ;;
    esac
    before=$(snap | sort; find $D $U/se_ts_002.slice -exec sha256sum {} + 2>/dev/null; ls -la $D 2>/dev/null); bash $L setup > pf.tmp 2>&1; rc=$?
    after=$(snap | sort; find $D $U/se_ts_002.slice -exec sha256sum {} + 2>/dev/null; ls -la $D 2>/dev/null)
    echo "## conflict=$t setup rc=$rc"; tail -4 pf.tmp
    if [[ $rc -ne 0 && "$before" == "$after" ]]; then echo "RESULT safety-preflight-$t OK (stopped, nothing changed)"; else echo "RESULT safety-preflight-$t NG"; diff <(echo "$before") <(echo "$after"); fi
    rm -rf $D /opt/se-ts-lab-002 /var/lib/private/se-ts-002-backup $U/se_ts_002.slice
  done ;;
cleanup)
  mkdir -p $D $C; printf '[Service]\n# student sentinel\n' > $D/90-student.conf; printf '[Service]\n# other sentinel\n' > $C/60-other.conf
  bash $L cleanup -y > cl.tmp 2>&1; rc=$?; cat cl.tmp; echo "cleanup rc=$rc"
  [[ $rc -eq 0 ]] && echo "RESULT safety-cleanup-rc OK" || echo "RESULT safety-cleanup-rc NG"
  [[ -f $D/90-student.conf ]] && echo "RESULT safety-sentinel-dropin OK (kept)" || echo "RESULT safety-sentinel-dropin NG"
  [[ -f $C/60-other.conf ]] && echo "RESULT safety-sentinel-control OK (kept)" || echo "RESULT safety-sentinel-control NG"
  ls -l /root/se-ts-lab-002-pkgs.changed.*.txt 2>&1
  rm -rf $D $C; rmdir /etc/systemd/system.control 2>/dev/null; systemctl daemon-reload
  echo "## residue (after removing the sentinels)"; res=$(snap; systemctl list-units 'se-ts-002-*' 'se_ts_002*' --all --no-legend)
  echo "${res:-none}"; [[ -z $res ]] && echo "RESULT safety-residue OK" || echo "RESULT safety-residue NG" ;;
esac
