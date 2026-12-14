# ablestack_vm_hangctl

ABLESTACK 호스트(Rocky 9 기반)에서 **가상머신 Hang 상태 모니터링 및 자동 처리**를 수행하기 위한 도구입니다.

## 설치/파일

- CLI
  - `/usr/local/bin/ablestack_vm_hangctl`
- Config
  - `/etc/ablestack/ablestack-vm-hangctl.conf`
- Runtime
  - `/run/ablestack-vm-hangctl/`
- Logs
  - `/var/log/ablestack-vm-hangctl/events.log`

## 판정과 자동 조치

기본 모드는 관측 전용입니다. 자동 조치 허용 범위는 [VM 및 서비스 오퍼링별 정책](recovery-policy-and-worker.md)을 참조하십시오. 기존 설정 파일이 있는 호스트도 자동 복구 허용과 실행 세대에 맞는 정책을 모두 명시해야 합니다. 기존 타이머가 실행 중이어도 두 조건이 없으면 VM 자동 종료는 보류됩니다.

| 관측 | 판정과 처리 |
| --- | --- |
| 관리자 일시정지, 백업, 스냅샷, 이주, FT, 잠금 충돌, 확인 불가 | 보호하거나 판단을 보류하고 정지 이력을 초기화합니다. |
| 호스트·스토리지 공통 지연 또는 I/O 대기 | 공통 장애를 기록하고 VM별 조치를 보류합니다. |
| QMP 정상, 게스트 응답 또는 실행 진행 | 정상, 게스트 응답 불명 또는 제어 경로 지연을 기록합니다. |
| QMP 시간 초과, 불충분한 관측, 유휴 또는 지연 쓰기만 관측 | 종료하지 않습니다. |
| 전체 관련 스레드의 T 상태, QMP 시간 초과, 알려진 게스트 응답 중단 또는 검증된 워커 Lease 중단, 공유 경로 정상, 발신·디스크 진행 없음 | 유효 기간과 서로 다른 최종 확인 표본 3개를 충족해야 정지를 확정합니다. D 상태만으로는 확정하지 않습니다. |
| 실제 조치 | 각 단계에서 작업·정책·활동·실행 세대를 다시 검사합니다. 종료는 도메인 상태 및 원 프로세스 소멸로 확인합니다. 재기동은 외부 관리 시스템이 담당합니다. 새 세대에서 QMP와 게스트 신호가 회복되어야 복구를 기록합니다. |

실제 종료 요청 이후 결과가 불확실하면 해당 사건의 재조치를 차단합니다. 재기동·서비스 확인 전까지는 기록을 수동으로 삭제하지 마십시오. 기본 재조치 제한은 30분입니다. 단일 VM의 모든 스레드가 T 상태인 상황과 QEMU 내부 교착은 다릅니다. 후자는 결정적인 근거가 없으면 관측 상태로 유지됩니다.

## 운영 명령

```bash
ablestack_vm_hangctl --help
ablestack_vm_hangctl scan --dry-run
ablestack_vm_hangctl check --vm example-worker
ablestack_vm_hangctl policy-status --vm example-worker
ablestack_vm_hangctl worker-publish --vm example-worker --context verified-context
ablestack_vm_hangctl replay /var/log/ablestack-vm-hangctl/events.log
```

`check`와 `--dry-run`은 실조치용 이력과 분리됩니다. 워커 공급자는 보호된 Kubernetes 컨텍스트가 준비된 곳에서 별도로 실행합니다. 정책 CLI는 유효 모드·선택 근거·시간·버전을 표시합니다. [이벤트 및 재생 규격](ablestack_vm_hangctl_events.md)과 [기존 워커 부하 시험](worker-lab-baseline.md), [오판 방지와 복구 시험 결과](hangctl-155-validation.md)를 참고하십시오.

## 운영 안전 설계 문서

- VM live migration 보호 설계:
  `docs/hangctl/ablestack_vm_hangctl_migration_protection_design.md`
- HA 환경의 libvirtd 자동 재시작 보호 설계:
  `docs/hangctl/ablestack_vm_hangctl_libvirtd_ha_guard_design.md`

HA/Pacemaker 환경에서는 libvirtd health 실패가 곧바로 host-wide
`systemctl restart libvirtd.service`로 이어지면 CCVM failover, fencing,
`mold-agent.service`와 충돌할 수 있다. 따라서 libvirtd restart 경로는
cluster guard, restart backoff, 명시적 operator opt-in을 전제로 설계한다.
