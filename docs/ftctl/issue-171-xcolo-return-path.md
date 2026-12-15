# FT X-COLO의 QEMU return-path 호환 개선 계획

[이슈 #171](https://github.com/ablecloud-team/ablestack-qemu-exec-tools/issues/171) · 분석 기준 [main 3e43f95](https://github.com/ablecloud-team/ablestack-qemu-exec-tools/tree/3e43f95401bd78fef4a9fbfa23ae70849e6fe0cd) · 2026-12-15

원본과 보조 QEMU에 같은 COLO 설정을 적용하고 양쪽에서 확인한 뒤에 초기 상태 전송을 시작한다. 이 문서는 구현 전의 분석과 계획이다. 실제 변경과 버전별 시험 결과는 [검증 기록](issue-171-xcolo-return-path-validation.md)에 정리했다.

> 검증 중 확정한 제품 FT 판정 기준은 10.1.5와 11.1.4다. 10.1.5 미만은 미지원이다. 아래 계획의 9.2.4 항목은 참고 시험으로 분리했다.

## 확인한 원인

- [FTCTL 0.10.0 소스](https://github.com/ablecloud-team/ablestack-qemu-exec-tools/blob/6fc68b0c673f9eeb251bd46dc44ebcf22b0f6f2d/lib/ftctl/xcolo.sh#L638-L665)와 [0.11.0](https://github.com/ablecloud-team/ablestack-qemu-exec-tools/blob/v0.11.0/lib/ftctl/xcolo.sh#L638-L672)의 공통 함수는 양쪽에 `x-colo=true, return-path=false`를 요청한다. 설정이 거부되면 조회 전에 종료하고, 설정에 성공해도 `return-path=yes`를 오류로 판정한다. 분석 시점의 main과 0.11.0은 [xcolo.sh](../../lib/ftctl/xcolo.sh) 내용이 같다.
- [QEMU 11.1.4의 기능 검증](https://github.com/qemu/qemu/blob/v11.1.4/migration/options.c#L594-L614)은 복제 기능이 있는 빌드에서 `x-colo`를 켜려면 `return-path`도 요구한다. [초기 복제 절차](https://github.com/qemu/qemu/blob/v11.1.4/docs/system/qemu-colo.rst#L226-L249)도 양쪽에서 두 기능을 함께 켠다. 이슈에 기록된 격리 KVM 시험은 이 조합으로 체크포인트 5회를 확인했다.
- [9.2.4 장애 분석](362-ft-xcolo-qemu-924-return-path-capability-conflict-design-20260605.md)은 일반 마이그레이션과 COLO가 같은 응답을 읽으면서 발생할 수 있는 `Received invalid message 0x0000`을 다룬다. 이 계열은 비활성 설정을 유지한다. [기존 Mold 검증 기준](issue-117-mold-ft-validation.md)인 10.1.5도 회귀 대상이다.
- [QMP 조회](https://github.com/qemu/qemu/blob/v11.1.4/migration/options.c#L757-L798)는 현재 설정값을 반환한다. 목록에 두 이름이 있다는 사실만으로 두 기능의 의존 관계를 알 수 없다.

### 현재 함수에 모의 응답을 주입한 결과

`ftctl_xcolo_set_and_verify_migrate_capabilities`를 보조 역할로 호출했다. QMP 전송과 상태·이벤트 저장을 대체하고 실제 요청 생성, 응답 파싱, 판정 및 이력 상세 변환을 실행했다. 아래는 변경 전 관찰값이다.

| 모의 응답 | 현재 결과 | 개선 후 기대값 |
| --- | --- | --- |
| 설정 시 `x-colo`가 `return-path`를 요구한다는 QMP 오류 | 조회 없이 실패 | 양쪽 요구가 일치하면 두 기능을 함께 설정하고 확인 |
| 조회에서 `x-colo=yes, return-path=no` | 성공 | 기존 방식에서 성공 |
| 조회에서 두 기능 모두 `yes` | 실패 | 활성화가 합의된 경우에만 성공 |
| 정상 목록에 `x-colo=yes`만 존재 | 6회 조회 뒤 성공 | 확인된 구버전의 생략 예외에만 허용 |
| 첫 조회는 두 기능 모두 `yes`, 매 두 번째 조회는 시간 초과 | 6회 조회 뒤 `unknown`으로 성공 | 한 응답에서 두 값을 판독하고 불일치나 조회 실패를 차단 |

## 구현 순서

### 1. 양쪽에 적용할 설정 결정

1. 보호 시도마다 두 도메인의 QMP 연결을 확인하고 버전, 변경 전 기능 값과 실행 중인 마이그레이션 여부를 수집한다. 이미 복제 중인 쌍은 재설정하지 않는다. 이전 보호 시도의 값이나 machine type으로 이번 설정을 결정하지 않는다.
2. [공통 설정 함수](../../lib/ftctl/xcolo.sh)의 호출부를 한 쌍 단위로 묶는다. 양쪽에서 기존 조합인 `x-colo=true, return-path=false`를 먼저 요청한다. 이 요청은 실제 설정을 변경할 수 있으므로 각 결과를 보관한다. 정상 응답과 명시적인 의존성 거부만 다음 판정에 사용한다.
3. 양쪽 모두 수락하면 비활성을 유지한다. 양쪽 모두 QMP의 `Capability 'x-colo' requires capability 'return-path'` 오류를 반환한 경우에만 `x-colo=true, return-path=true`를 한 요청에 담아 각 측에 한 번씩 적용한다. 예상된 첫 거부는 협상 과정으로 기록한다. 버전 문자열, 일반 오류 또는 다른 기능의 의존성 오류로 전환하지 않는다.
4. 한쪽만 활성화를 요구하면 호환성이 입증되지 않은 혼합 구성으로 분류하고 중단한다. 구버전이 활성화 요청을 수락하더라도 체크포인트 호환성을 보장하지 않는다. 복제 모듈 미지원, 통신 실패, 빈 응답, 잘못된 JSON, 재설정 거부도 해당 단계에서 중단한다.

### 2. 실제 설정 확인과 실패 복구

- 각 측의 `query-migrate-capabilities` 응답 하나에서 두 기능의 불리언 값을 함께 읽는다. 양쪽의 `x-colo=true`와 합의한 `return-path`가 모두 일치해야 한다. 일시적인 조회 실패는 기존처럼 최대 3회까지 조회한다. 조회 실패·형식 오류·중복 항목을 비활성으로 간주하지 않는다.
- 구버전에서만 정상 목록에 `return-path` 항목 자체가 없고 명시적인 비활성 설정이 수락된 경우에 한해 [기존 생략 예외](362-ft-xcolo-qemu-924-return-path-capability-conflict-design-20260605.md)를 유지한다. 지원이 확인된 빌드와 해당 근거를 테스트에 명시한다. 활성 필수 조합이나 미확인 빌드에서는 생략을 허용하지 않는다.
- 사전 구성 디스크(`prebuilt`), 단일 노드(`with_nodes`), 디스크 계획(`with_disk_plan`)의 여섯 개 설정 지점에 같은 절차를 적용한다. 양쪽을 확인한 뒤 COLO용 NBD 내보내기와 디스크 연결을 진행한다. `migrate-incoming`, `migrate`, [라이브 재보호](../../lib/ftctl/xcolo_live.py)의 미러링에 들어가기 전에 동일한 쌍의 검증 결과를 확인한다. 도메인이 재생성되면 다시 협상한다.
- 콜드 전환에서 QEMU 준비에 앞서 수행하는 디스크 기준 복사와 COLO의 초기 상태 전송을 구분한다. 기존 디스크 복구, 체크포인트 지연, 필터, 네트워크 및 역할 검증 순서를 유지한다. [페일백의 일반 이관](../../lib/ftctl/xcolo_cutback.py)에서 `x-colo=false`를 설정하는 경로는 별도로 회귀 검증한다.
- 일부 설정만 성공하면 전송을 차단하고 동일한 QEMU 프로세스에서 이번 시도가 바꾼 값만 복원한 뒤 재조회한다. 응답 유실 등으로 상태를 확정할 수 없으면 기존 복구 절차에 넘기고 최초 실패와 복구 결과를 따로 기록한다. 원본의 쓰기 권한과 게스트 데이터를 보존한다.

### 3. 진단과 Mold 작업 이력 일치

- `ftctl_xcolo_require_supported_machine_contract`의 `ft_colo_return_path=false` 고정 기록을 분리한다. [머신 타입 정책](402-ft-cloud-machine-type-contract-design-20260619.md)은 유지하고 합의한 기대값과 역할별 실측값을 구분한다.
- `ftctl_xcolo_classify_startup_active_stream_failure`, `ftctl_xcolo_refine_primary_role_failure_reason`, `ftctl_xcolo_invalid_message_protocol_reason`은 현재 각각 활성 또는 비활성 자체를 오류 근거로 사용한다. 세 함수와 전송 직전 진단이 동일한 기대값을 참조하도록 바꾼다. 설정이 일치하면 필터·프로토콜 등 다른 오류의 근거를 유지한다.
- 보조 설정 거부가 보조 도메인 명의로만 기록되면 [원본 VM별 이력 조회](../../lib/ftctl/events.sh)에서 빠질 수 있다. [이벤트 상세 변환](../../lib/ftctl/logging.sh)은 공백으로 값을 나누므로 원문 오류를 그대로 넘기면 `desc=Capability`만 남는다. 원본 VM 이름과 해당 작업의 `scan_id`로 최종 결과를 남기고 `role`, `domain`, `reason`, `required_capability`, `expected_return_path`, `x_colo`, `return_path`를 각각 기록한다. 원문 URI와 인증 정보는 제외한다.
- 최종 거부 사유를 원본의 `last_error`에 보존한다. `events.log` → Agent → `getFtctlEvents` → Mold 장애보호 탭에서 동일 작업의 성공·실패와 거부한 쪽을 확인한다. 협상 성공과 보호 활성화를 구분하고 기존 양쪽 역할 검증을 통과한 뒤에만 활성으로 판정한다.

## 완료 판정과 증거

| 검증 대상 | 통과 조건 |
| --- | --- |
| [FTCTL 자체 시험](../../bin/ablestack_vm_ftctl_selftest.sh) 및 [CI](../../.github/workflows/ci.yml) | 위 다섯 응답, 양방향 혼합 조합, 다른 의존성 거부, 모듈 미지원, 손상된 응답, 한쪽 적용 실패, 재시도·복구를 자동화한다. 거부 시 COLO 전송 호출 0회, 원본 이력의 역할과 사유, 다음 시도의 독립성을 검증한다. |
| Rocky Linux 9.8 및 ABLESTACK QEMU 11.1.4 두 대 | 두 기능 모두 활성, quorum·NBD 복제, 최초 동기화와 양쪽 `query-colo-status`의 `primary`·`secondary`를 확인한다. 보조 상태 로드와 원본 완료 응답을 연속 5회 이상 짝지어 기록한다. |
| 기존 10.1.5 및 9.2.4 동종 쌍 | 비활성 설정 유지, 등록·복제·반복 체크포인트, 해제 후 재보호를 검증한다. 구버전의 잘못된 메시지 오류가 재발하지 않아야 한다. |
| Mold 통합 | 정상 등록·활성화와 실패 사례를 각각 실행한다. UI, API, FTCTL 이벤트의 시각·역할·결과를 대조하고 실패 시 활성 오표시, 잔여 복제 작업 및 원본 데이터 손실이 없어야 한다. |

구현 후 GitHub Actions에서 만든 FTCTL 패키지의 커밋, 실행 번호, 체크섬과 양쪽 실제 QEMU 버전을 기록한다. 모의 시험과 실환경 결과는 구분해 [연결된 이슈](https://github.com/ablecloud-team/ablestack-qemu-exec-tools/issues/171)의 작업 PR에 추가한다. 미실시 항목은 완료로 처리하지 않는다.
