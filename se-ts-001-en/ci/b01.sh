#!/bin/bash
# B01 VM 시험: preflight 충돌 거부, cleanup 후 다른 사람 파일 보존, 잔여물 검사 (root로 실행)
L=/home/lab/lab.sh; D=/etc/systemd/system/se-ts-order-api.service.d; C=/etc/systemd/system.control/se-ts-order-api.service.d
snap(){ ls -d /opt/se-ts* /etc/se-ts* /var/lib/se-ts* /var/lib/private/se-ts* /var/log/se-ts* /var/log/private/se-ts* /etc/systemd/system/se-ts* /run/systemd/system.control/se-ts* /etc/systemd/system.control/se-ts* 2>/dev/null; }
case $1 in
preflight)
  for t in dropin dangling statedir unmarked40 link40; do
    case $t in
      dropin)   mkdir -p $D; printf '[Service]\n# site sentinel\n' > $D/10-site.conf ;;
      dangling) ln -s /nonexistent /opt/se-ts-lab ;;
      statedir) mkdir -p /var/lib/private/se-ts-lab-batch; touch /var/lib/private/se-ts-lab-batch/keep ;;
      unmarked40) mkdir -p $D; printf '[Service]\nCPUQuota=123%%\n' > $D/40-limits.conf ;;
      link40)   mkdir -p $D; ln -s /nonexistent $D/40-limits.conf ;;
    esac
    before=$(snap | sort; find $D -exec sha256sum {} + 2>/dev/null; ls -la $D 2>/dev/null); bash $L setup > pf.tmp 2>&1; rc=$?; after=$(snap | sort; find $D -exec sha256sum {} + 2>/dev/null; ls -la $D 2>/dev/null)
    echo "## conflict=$t setup rc=$rc"; tail -4 pf.tmp
    if [[ $rc -ne 0 && "$before" == "$after" ]]; then echo "RESULT b01-preflight-$t OK (중단, 변경 없음)"; else echo "RESULT b01-preflight-$t NG"; diff <(echo "$before") <(echo "$after"); fi
    rm -rf $D /opt/se-ts-lab /var/lib/private/se-ts-lab-batch
  done ;;
cleanup)
  # 수강생·다른 관리자가 만든 파일(센티널)을 두고 cleanup
  mkdir -p $D $C; printf '[Service]\n# student sentinel\n' > $D/90-student.conf; printf '[Service]\n# other sentinel\n' > $C/60-other.conf
  bash $L cleanup -y > cl.tmp 2>&1; rc=${PIPESTATUS[0]}; cat cl.tmp; echo "cleanup rc=$rc"
  [[ -f $D/90-student.conf ]] && echo "RESULT b01-sentinel-dropin OK (보존)" || echo "RESULT b01-sentinel-dropin NG"
  [[ -f $C/60-other.conf ]] && echo "RESULT b01-sentinel-control OK (보존)" || echo "RESULT b01-sentinel-control NG"
  ls -l /root/se-ts-lab-pkgs.changed.*.txt 2>&1
  rm -rf $D $C; rmdir /etc/systemd/system.control 2>/dev/null; systemctl daemon-reload
  echo "## 잔여물 (센티널 제거 후)"; res=$(snap; systemctl list-units 'se-ts-*' --all --no-legend)
  echo "${res:-없음}"; [[ -z $res ]] && echo "RESULT b01-residue OK" || echo "RESULT b01-residue NG" ;;
esac
