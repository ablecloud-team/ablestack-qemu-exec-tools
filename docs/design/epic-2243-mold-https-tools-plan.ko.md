# V2K·N2K 및 운영 도구의 Mold HTTPS 지원 계획

[상위 Epic #2243](https://github.com/ablecloud-team/ablestack-cloud/issues/2243)

## 변경 대상

`lib/v2k/cloudstack_api.sh`와 `lib/n2k/cloudstack_api.sh`는 Mold로 서명된 GET/POST를 보낸다. vCenter/Prism 소스 검증과 별도로 대상 Mold API의 CA 선택을 두 호출 경로에서 일관되게 처리해야 한다. `lib/v2k/interactive.sh`, `lib/n2k/interactive.sh`, Cloud 대상 엔진과 에이전트 래퍼는 같은 정책을 전달해야 한다. Cloud 대상 검증과 등록·인계·복구는 라이브러리 단위로 함께 추적한다.

실환경에서 V2K 사전 점검에 사용한 `getMigrationDiskControllerCapabilities`가 CA 검증에서 실패했다. fleet은 동일한 작업의 실패를 기록했지만 `status --json`은 manifest의 초기 상태를 보고했다. HTTPS 지원과 실패 상태 전파를 함께 검증한다.

## 호출 및 상태 계약

- 대상 URL은 운영자/Cloud가 지정한 스킴·포트와 경로를 유지한다. 신규 마법사 예시를 HTTPS로 갱신하고 명시적인 HTTP URL을 받아들인다. HTTPS 요청은 시스템 CA를 기본으로 하고 대상별 CA 번들을 선택할 수 있게 한다. 설치 환경의 시스템 신뢰를 덮어쓰지 않으며 출처가 검증된 PEM을 해당 목적지 요청에만 사용한다.
- Mold CA 입력은 에이전트, CLI, 마법사, 무인 실행에서 문서화된 우선순위로 해석한다. CLI 옵션·환경 변수의 최종 이름은 Cloud 계약과 함께 확정한다. 에이전트 전달 파일을 사용할 경우 권한을 제한하고 해당 실행에서 참조한다. 재개는 동일한 목적지를 확인하고 최신의 승인된 신뢰 구성을 다시 검증한다.
- GET과 POST, 컨트롤러 preflight, 스토리지 조회, 이미지 등록, 볼륨·VM 인계, 상태 조회와 정리에서 검증 정책 하나를 적용한다. 서명 파라미터와 인코딩을 보존한다. URL 수정이나 리다이렉트로 신뢰 대상이 바뀌는 경우 차단한다. TLS 오류는 인증 오류, 시간 초과, API 응답 오류와 구분한다. 로그·상태에는 인증 정보나 서명된 URL을 기록하지 않는다.
- 실행별 종료 결과를 원자적으로 저장한다. 같은 workdir과 동일 시도의 terminal 상태가 manifest 초기 진행값보다 우선한다. `status --json`은 작업 식별자, 단계, 상태와 정제된 오류를 반환하되 이전 소비자의 필드와 기계 판독 형식을 유지한다. 이전 시도의 실패가 재시도·동일 이름 VM의 진행을 덮어쓰지 않도록 하고, 프로세스 재시작 뒤에도 결과가 재구성되는지 확인한다.
- 각 workflow의 쓰기 단계 전에 대상 연결과 API 접근을 점검한다. 실패한 요청을 HTTP나 인증서 검사 없는 요청으로 재시도하지 않는다. VMware 및 Nutanix 소스 API, libvirt 단독 대상, 독립 디스크 변환 경로는 각각 기존의 설정과 회귀 검증을 사용한다.

## 단계별 산출물

| 단계 | 범위 | 완료 기준 |
| --- | --- | --- |
| 1 | V2K/N2K Cloud API 라이브러리 | 동일 옵션을 사용하는 GET/POST 계약과 실제 임시 HTTPS 서버 테스트. 정상 CA, 미등록 CA, 만료, SAN 불일치, 잘못된 체인, 인증 오류와 HTTP 회귀 확인. |
| 2 | V2K/N2K CLI·마법사·에이전트 연동과 Cloud 대상 | 사전 점검, Phase 1, Phase 2, 재개, 등록/인계 및 실패 정리 경로에서 읽기 전용 실패와 쓰기 순서 검증. 구버전 Cloud/agent와 새 Tools 및 반대 조합의 호환 조건 명시. |
| 3 | fleet 및 상태 | `failed`가 같은 시도의 CLI JSON → 에이전트 → Mold API → UI로 전파됨을 확인. 동일 이름 작업 두 건, 재시도 및 워커 재시작을 검증. |
| 4 | 인접 도구와 릴리즈 | FTCTL/HANGCTL, 게스트 관리 도구, 릴리즈/운영 스크립트에서 Mold 관리 API를 실제 호출하는 경로를 인벤토리화한다. 직접 호출에는 정책과 테스트를 적용하고, Cloud가 대신 호출하는 경로는 해당 Cloud 소비자 검증에 연결한다. 영향을 받는 지원 RPM/DEB 및 오프라인 ISO의 설정·문서·패키징을 검증한다. |

## 통합 검증

- 기존 V2K/N2K CI·Cloud handoff 테스트에 실제 TLS 검증 케이스를 추가한다. CA 교체 기간에는 이전/신규 번들의 승인 범위와 제거 후 실패를 확인한다. API 키, 서명, 프록시 인증 정보가 stdout·stderr·진행 이벤트에 포함되지 않는지 검사한다.
- 22.x에서 Cloud와 Tools의 호환 버전을 설치해, 여러 워커에서 V2K/N2K UI 작업과 독립 CLI/마법사를 확인한다. VMware·Nutanix 원본별 Phase 1/2, RBD와 지원 파일 스토리지, 실패 후 재개와 대상 자원 소유권을 함께 확인한다.
- FTCTL에서 공통 기능을 수정할 경우 기존 VMware-to-RBD, RBD-to-RBD, SharedMountPoint 경로의 상태와 lifecycle 계약을 검증한다. 공용 DR 스키마나 런타임이 바뀌면 release tombstone 및 호스트 재시작 회귀를 패키지 생성 전에 실행한다.

## 실행 설정

독립 CLI와 마법사는 기존 URL·인증 옵션과 함께 V2K의 `V2K_CLOUD_CA_FILE`, N2K의 `N2K_CLOUD_CA_FILE` 또는 공통 `ABLESTACK_MOLD_CA_FILE` 환경 변수로 대상의 승인된 PEM 번들을 받는다. 두 변수가 있으면 도구별 변수를 우선한다. 지정하지 않은 HTTPS는 운영체제의 신뢰 저장소로 검증한다. 명시 HTTP는 기존 호출 경로를 사용하므로 CA 입력이 필요 없다. 원본 VMware/Prism 클라이언트의 CA 변수는 Mold HTTPS 전송에 적용하지 않는다.

Cloud가 실행한 작업은 관리 HTTPS 인증서의 공개 CA를 워크디렉터리에 전달한다. GET/POST 서명 방식은 그대로 사용한다. TLS 오류가 발생하면 해당 인증서, 번들 또는 연결 설정을 수정한 뒤 작업을 재개할 수 있다.
