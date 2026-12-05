# Mold FT 호스트 검증 계획

[Mold Epic #2104](https://github.com/ablecloud-team/ablestack-cloud/issues/2104) · [QEMU Tools Epic #117](https://github.com/ablecloud-team/ablestack-qemu-exec-tools/issues/117)

## 배포 사전 확인

2026-12-03 테스트 호스트 3대의 libvirt 10.10.0은 기본 QEMU 9.1.0을 실행한다. 모두 Mold가 지정하는 `pc-i440fx-9.2`의 도메인 기능 조회를 거부했다. 별도 장치나 디스크 없이 실행한 QMP의 `query-commands`에도 COLO 명령이 없었다. 설치된 FTCTL은 `0.9.5-1`이고 `protect-start`가 CLI 도움말에 없었으며, FTCTL 타이머는 비활성 상태였다.

`main`의 FTCTL `0.10.0-1` 패키지는 `make ftctl-rpm`으로 빌드했다. 이 패키지는 FTCTL 사용자 공간과 systemd 단위를 제공한다. X-COLO 기능을 제공하는 QEMU 패키지는 배포 전에 별도로 확인한다. 원본·보조 양쪽의 실제 libvirt 에뮬레이터 경로, machine type, `query-colo-status`, `x-colo-lost-heartbeat`, X-COLO 마이그레이션 기능, FTCTL CLI와 타이머를 기록한다.

## 스토리지와 게스트

| 경로 | 검증할 형식 | 우선 게스트 |
| --- | --- | --- |
| 호스트 로컬 → 다른 호스트 로컬 | qcow2 → qcow2 | Rocky Linux, Ubuntu 24.04, Windows 10 |
| 호스트 로컬 → 공유 파일시스템 | qcow2 → 공유 qcow2 | Rocky Linux, Ubuntu 24.04, Windows 10 |
| 호스트 로컬 → 공유 RBD | qcow2 → RBD/raw | Rocky Linux 선행 후 동일 게스트 확대 |

Windows Server 2022와 Windows 11은 설치 미디어 확보 후 후보에 추가한다. Windows 11은 부팅·펌웨어·TPM 조합과 COLO 호환성을 별도로 확인한다. 공유 RBD는 FTCTL의 librbd 대상 조건, 실제 이미지 경로와 롤백·정리까지 확인한다.

## 실행과 판정

1. 시험 VM의 루트·데이터 디스크에 식별 가능한 검증 데이터를 만들고 게스트 heartbeat와 지속 쓰기를 기록한다.
2. UI 보호 등록에 대응하는 FTCTL 이벤트와 상태를 수집한다. 최초 전환 중 정지 시간, 볼륨별 초기 복제, X-COLO 양측 역할, 활성 측과 단일 게스트 응답을 확인한다.
3. 수동 전환에서 원본 펜싱 이후 보조 QMP의 승격, `failed_over/colo_failover/secondary`, 게스트 응답과 데이터 일치를 확인한다. FT 페일백은 FT 전용 `failback` 명령으로 원본 복귀와 재보호까지 확인한다.
4. 기존 워크로드가 없는 전용 호스트에서 QEMU 프로세스 종료, 호스트 링크 단절, 호스트 전원 상실을 따로 실시한다. 자동 승격 여부와 소요 시간, 펜싱, 중복 활성 여부, 마지막으로 유지된 데이터 쓰기를 기록한다. 기존 워크로드가 실행 중인 호스트 환경에서는 전체 호스트 장애 시험을 보류한다.
5. 정상 보호 해제 후 남은 X-COLO 도메인, NBD 프로세스·리스너, RBD 매핑, FTCTL 프로필·상태, 볼륨을 확인한다.

## #119 실행 기준선

- 대상은 KVM gpu2·gpu3, libvirt 10.10.0, Machine 타입 pc-i440fx-9.2 및 FTCTL 0.10.0입니다. 실제 에뮬레이터 경로는 도메인 XML과 실행 중 프로세스로 확인합니다.
- QEMU 10.1.0에서 원본이 COLO primary에 들어가지 않는 문제를 분리 재현했습니다. [QEMU의 precopy COLO 상태 전이 수정](https://www.mail-archive.com/qemu-devel%40nongnu.org/msg1151390.html)이 포함된 QEMU 10.1.5를 두 호스트의 검증 기준으로 사용합니다.
- 시험용 QEMU RPM은 qemu-ablestack-10.1.5-1.ft2104.el9_8.x86_64이며 SHA-256은 0d8a9e23721d307f594f07d71c7c17db6388cb8af31f5b6afcbc705e90ebf510입니다. 소스 서명을 검증한 QEMU 10.1.5를 ABLESTACK RPM 사양과 Rocky 9.8 빌드 환경으로 패키징했습니다.
- 호스트 단위 배포는 기존 FTCTL 런타임과 설정의 백업, 대상 리소스의 SHA-256 비교, 설치 후 CLI와 타이머 상태 확인 순으로 진행합니다.
- RBD의 기본 보호 런타임은 librbd입니다. 호스트 접근 가능 여부와 RBD를 사용한 FT 수명주기 시험 결과를 각각 기록합니다.

## #120 재기동 후 상태 복구 계약

- 보호 프로필과 생성 XML은 호스트 재기동 뒤에도 보존됩니다. 현재 작업 상태, 잠금, 배치 프로세스 및 QMP 연결은 해당 부팅의 휘발성 증거입니다.
- 상태 파일이 사라진 Cloud 관리형 FT는 보존된 보조 XML의 도메인 이름을 현재 보호 프로필과 대조합니다. 등록을 시작하기 전 프로필과 다른 보조 VM의 이전 XML은 기존 보호가 있었다는 증거로 사용하지 않습니다.
- 이전 보호 근거가 남아 있으면 status 결과는 error, unknown 전송·활성 측 및 xcolo_runtime_recovery_required를 반환합니다. 두 호스트의 도메인 상태, QMP 역할·전송 상태 및 확인 시각은 xcolo_observed 필드로 조회합니다. 확인된 이전 오버레이 이름은 과거 증거입니다.
- 타이머는 기존 잠금으로 복구 필요 상태를 한 번 기록합니다. 이후 상태 조회는 현재 도메인을 확인합니다. 해당 상태에는 자동 재보호 또는 활성 측 전환을 실행할 권한이 없습니다.

## #121 보조 호스트 승격 계약

Cloud는 원본 호스트의 관리망 단절과 펜싱 증거를 구분합니다. 원본 호스트에 대한 인증된 Out-of-Band 확인이 전원 Off를 보고할 때 해당 호스트와 보호 세대에 묶은 요청을 보조 호스트에 전달합니다. FTCTL은 보조 호스트의 로컬 libvirt/QMP만 제어합니다.

보조 호스트의 권한 있는 에이전트는 root 소유 권한 0600의 JSON을 만들고 ablestack_vm_ftctl promote-secondary --vm 보조이름 --promotion-request 파일 --json을 호출합니다. 필요한 속성은 source_vm, secondary_vm, secondary_uuid, source_host_uuid, generation, operation_id 및 fence의 state, method, source_host_uuid, observed_at입니다. method는 out_of_band, state는 confirmed_off이며 observed_at은 Unix 초 단위입니다. secondary_uuid에는 보조 libvirt 도메인의 런타임 UUID를 사용합니다. Mold가 생성한 COLO 보조 도메인은 원본의 런타임 UUID를 유지합니다.

이 명령은 보조 UUID, COLO secondary 역할과 전송 상태, 활성 디스크의 현재 오버레이 세대를 확인합니다. 확인한 원본 펜싱 결과는 180초 동안 승격 요청에 사용할 수 있습니다. 현재 보호 세대에 대한 첫 작업을 먼저 기록하고 QMP 전환은 한 번만 요청합니다. 재호출은 실제 QMP 승격 여부를 재확인해 ok, pending 또는 fail과 구체 사유를 반환합니다.

승격 완료는 실제 QMP 역할 전이와 도메인 running 상태를 확인한 결과입니다. 원본이 돌아왔을 때의 보호 상태는 호스트 복구 명령과 Cloud의 펜싱·활성 권한 정책으로 판단합니다.

## #122 혼합 스토리지의 초기 보호

FT는 초기 보호 방향에서 원본 디스크 형식과 보조 볼륨의 형식을 각각 확인합니다. librbd 런타임에서 GFS2의 qcow2 파일과 안정적인 Ceph RBD 경로의 raw 이미지를 양방향으로 조합할 수 있습니다. RBD → GFS2 초기화는 원본의 raw 블록 데이터를 읽기 전용으로 내보내고, 기존 보조 파일형 볼륨에 qcow2 이미지로 작성하며 가상 크기와 이미지 형식을 확인합니다.

다른 블록 장치, raw 파일 대상 및 legacy krbd 런타임은 이 혼합 초기 보호 경로의 호환성 조건을 충족하지 않습니다. 호스트 검증에서 초기 보호와 페일백의 복귀 데이터 경로를 각각 판정합니다.

Mold KVM can expose the same RBD device as /dev/rbd//pool/image. The FT startup graph and its librbd preflight resolve that existing path to pool/image.
