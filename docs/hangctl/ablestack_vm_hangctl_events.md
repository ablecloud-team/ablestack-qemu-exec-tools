# hangctl 사건 로그와 Mold 연동

`ablestack_vm_hangctl`은 기본적으로 `/var/log/ablestack-vm-hangctl/events.log`에 한 줄에 한 개의 JSON 객체를 기록합니다. 경로는 `HANGCTL_EVENTS_LOG`로 선택합니다. 저장된 로그의 판정을 재생할 때는 회전 파일과 현재 파일을 함께 전달합니다.

```bash
ablestack_vm_hangctl replay /var/log/ablestack-vm-hangctl/events.log.1 /var/log/ablestack-vm-hangctl/events.log
```

## 이벤트 필드

v2는 기존 필드를 보존합니다. `schema_version`이 없는 줄은 v1입니다. 수집기가 기존 필드를 사용할 때는 새 필드를 건너뛸 수 있습니다.

| 필드 | 자료형 | 의미 |
| --- | --- | --- |
| `ts`, `scan_id` | 문자열 | 시간대가 포함된 ISO 8601 시각과 스캔 식별자 |
| `stage`, `event`, `result` | 문자열 | 처리 단계, 이벤트명, 해당 단계의 실행 결과 |
| `vm`, `incident_id` | 선택 문자열 | 대상 VM 이름과 사건 식별자 |
| `rc`, `elapsed_ms` | 선택 숫자 | 명령 반환 코드와 관측된 QMP 지연 시간(ms) |
| `details` | 선택 객체 | 신호 및 판정 근거. 값은 문자열이며 수집 실패와 실제 0을 구분합니다. |
| `schema_version`, `event_id` | 숫자, 문자열 | 2, 전송 재시도에도 보존할 이벤트 식별자 |
| `boot_id`, `boottime_ms`, `seq` | 문자열, 숫자, 숫자 | 호스트 부팅 식별자와 부팅 후 경과 시간(ms), 기록 프로세스 내부 순번 |
| `vm_uuid`, `generation` | 선택 문자열 | 도메인 UUID와 `UUID:PID:시작틱`. 실행 세대 비교에는 `boot_id`도 포함합니다. |
| `state` | 선택 문자열 | 해당 관측의 VM 상태. 판정 이벤트에서는 `details.final`을 우선합니다. |
| `policy_version`, `mode`, `dry_run` | 문자열 | 적용 정책 버전, 유효 모드, 모의 실행 여부. 정보가 없으면 `unknown`입니다. |

`scan.start`, `act.start`, `check.start`, `health.start`의 `dry_run_source`는 설정 출처입니다. `libvirtd.health`와 `libvirtd.restart.skip`은 호스트 단위로 처리합니다. 스캔 완료와 VM 서비스 회복은 별개의 이벤트입니다.

## 판정과 조치

- `vm.operation_guard`에 작업 보호 사유와 관리자 확인 필요 여부가 기록됩니다. `probe.qmp`와 `vm.activity`는 제어 경로 및 장치 관측값입니다.
- `vm.decision`의 `previous`, `final`, `reason`, `verdict`에 이전 상태, 현재 상태, 판단 근거, 조치 허용 여부를 기록합니다. `qmp_rc`, `qmp_ms`, `failures`, `qmp_age`, `stopped_age`, `window`, `confirmations`는 QMP 지연과 실제 실행 정지를 판단한 시간 및 횟수입니다. `qga`, `cpu`, `net_state`, `disk_state`, `shared`, `worker`와 해당 신호의 사유·증분을 함께 확인합니다.
- `diagnostic.sample`은 진단 수집 단계와 실패 여부를 표시합니다. `diag_phase`에 `before_delay`, `first_delay`, `delayed`, `after_action`, `recovered`를 사용합니다. `diag_missing`은 누락 항목이고 `diag_evicted`는 보관 개수를 초과해 제외된 관측 건수입니다.
- `incident.start`는 조치 진입, `action.gate`는 단계별 허용 또는 보류입니다. `action.destroy`, `action.kill.term`, `action.kill.k9`는 개별 명령 결과입니다. 단계의 `result=ok`만으로 종료를 판정하지 않습니다.
- `verify.domstate`와 `incident.end`의 `details.result`에서 `stopped`, `stop_unconfirmed`, `deferred`, `dry_run`을 구분합니다. 종료 확인 뒤에도 새 실행 세대 및 서비스 회복을 별도로 평가합니다. `RECOVERING` 동안 같은 사건의 복구 작업을 중복 요청하지 않습니다.

## Mold 수집과 재생

1. 수집기는 호스트 식별자, 원본 `event_id`와 스키마를 보존하고 같은 이벤트를 다시 받으면 한 번만 반영합니다. v1에는 원본 줄의 해시를 사용합니다. 서로 다른 호스트의 입력은 호스트별로 재생합니다.
2. 사건 키에는 호스트, VM, 사건 식별자, 모의 실행 여부를 사용합니다. UUID와 부팅 세대가 바뀔 때에는 최근 실행 시도와 원래 종료 대상의 식별자를 각각 유지합니다. 사건 식별자가 없는 VM 이벤트는 `unassigned`로 묶어 참고용으로만 사용합니다.
3. 재생기는 동일 부팅 세대의 `boottime_ms`를 우선하고 같은 시각에는 `ts`, `seq`, `event_id`로 정렬합니다. 각 사건의 최근 판정, 보호, 조치, 검증을 `observations`에 보존합니다. 반복되거나 순서가 역전된 입력에서도 결과가 같도록 각 범주에서 마지막 기록만 사용합니다. 잘린 줄과 미지원 버전은 제외하고 집계 건수를 표준 오류에 알립니다.
4. 재생 결과는 한 사건당 한 줄입니다. `state`는 기록된 판정, `action_result`는 조치 직후의 결과입니다. 지연 종료가 확인되어도 당시의 `stop_unconfirmed`를 보존합니다. `stop_verified`는 마지막 종료 검증이 성공했고 `stopped`가 명시되었음을, `recovery_verified`는 별도 `RECOVERED` 판정이 기록되었음을 뜻합니다. 모의 실행에서 두 필드는 모두 거짓입니다. `observations.decision.details`에서 각 근거와 판단 사유를 확인합니다. `stopped`만으로 `RECOVERED`를 생성하지 않습니다. v1의 `confirmed` 등 구버전 표현은 원래 의미로 표시합니다. 기록되지 않은 신호를 추정하거나 실시간 제어 명령을 다시 실행하지 않습니다.
5. Mold에는 판정·사유, 요약 신호 및 불투명한 사건 식별자를 전달합니다. 명령 원문, 오류 본문, 환경 변수, XML, 인증정보, 메모리 덤프 및 원본 증거 파일 경로를 전달하지 않습니다. 기존 로그의 원문은 재생기가 선별한 필드만 사용합니다.

## 익명화한 예시

```json
{"ts":"2026-01-02T03:04:05+09:00","scan_id":"scan-a","stage":"detect","event":"vm.decision","vm":"worker-a","result":"ok","details":{"final":"confirmed","reason":"qmp_no_response"}}
{"schema_version":2,"event_id":"00000000-0000-4000-8000-000000000001","seq":3,"ts":"2026-01-02T03:06:05.000000000+09:00","boot_id":"00000000-0000-4000-8000-000000000010","boottime_ms":120000,"scan_id":"scan-b","vm":"worker-a","vm_uuid":"00000000-0000-4000-8000-000000000020","generation":"00000000-0000-4000-8000-000000000020:2345:500","incident_id":"incident-b","stage":"detect","event":"vm.decision","result":"warn","policy_version":"v3","mode":"observe","dry_run":"1","state":"QMP_DEGRADED","rc":143,"elapsed_ms":5000,"details":{"previous":"HEALTHY","final":"QMP_DEGRADED","reason":"guest_activity","verdict":"DEFER","qmp_ms":"5000","qmp_rc":"143","net_state":"PROGRESS","net_rx_packets":"210","disk_state":"UNKNOWN","failures":"1","qmp_age":"0","stopped_age":"0","window":"120","confirmations":"0"}}
```

## 진단 보존

평시에는 `HANGCTL_STATE_DIR/diagnostics/<vm>.json`에 최근 24개 표본을 보존합니다. 첫 이상 시 직전 정상 표본 최대 6개와 첫 지연 표본을 따로 보존합니다. 증거 수집이 활성화된 실제 실행에서는 `HANGCTL_EVIDENCE_DIR/diagnostics/<vm>.json`에 해당 VM의 최근 사건 한 개를 갱신합니다. 다음 사건이 발생하면 이전 파일을 교체합니다. 파일당 최대 128 KiB, 접근 권한은 0600입니다. 모의 실행은 분리된 상태 디렉터리에만 진단 표본을 저장합니다.

첫 지연의 스레드 요약은 QEMU 주 스레드, vCPU, I/O, vhost, khugepaged의 상태와 커널 대기 지점을 제한된 시간 안에 읽습니다. 접근 불가, 시간 제한, 디스크 공간 부족은 관측 실패로 기록합니다. 기존 커널 추적 설정은 사용하거나 변경하지 않습니다.
