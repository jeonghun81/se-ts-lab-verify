#!/usr/bin/env bash
# SE-TS-002 실습 정리: lab.sh가 만든 파일·서비스만 지웁니다 (패키지는 지우지 않음).
# VM을 실습 전 상태로 완전히 되돌리려면 정리 후 VM 스냅샷을 복원하세요.
#   sudo bash cleanup.sh        # 지울 목록을 보여 주고 확인 후 진행
#   sudo bash cleanup.sh -y     # 묻지 않고 진행
exec bash "$(dirname "$(readlink -f "$0")")/lab.sh" cleanup "${1:-}"
