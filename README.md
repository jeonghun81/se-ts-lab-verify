# se-ts-lab-verify
SE-TS-001 실습 lab.sh를 Rocky Linux 10 / Ubuntu 26.04 VM(KVM)에서 끝까지 실행해 보는 검증용 비공개 저장소입니다. 결과는 Actions 실행의 raw-* 아티팩트에 남습니다.

## SE-TS-002 (메모리·OOM)
`se-ts-002/` 아래에 lab.sh·단위 시험·VM 인수시험 스크립트가 있습니다. 워크플로 `verify-se-ts-002`(수동 실행)가 단위 시험 → Rocky/Ubuntu VM 실행 → `ci/gate.sh` 판정(기대 항목 수·중복·NG 하나라도 있으면 job 실패) 순서로 돌고, 원시 결과는 `results-se-ts-002-v01-*` 브랜치에 남깁니다. SE-TS-001 파일(`lab/`, `ci/`, `verify.yml`)은 바꾸지 않습니다.

## SE-TS-001 English edition (en-0.1)
`se-ts-001-en/` holds the English lab.sh (lab 1 input changed to `LeaveAtReceptionIfNoAnswer#B1029`, regex without Hangul), restore.sh, unit tests and the VM driver. Workflow `verify-se-ts-001-en` (manual): unit tests → Rocky/Ubuntu VM → `ci/gate.sh` (31 RESULT lines, no NG, all-done banner). Raw results go to `results-se-ts-001-en-*` branches. The Korean `lab/`, `ci/` and `verify.yml` are not changed.
