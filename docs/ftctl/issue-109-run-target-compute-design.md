# 실행별 DR 대상 컴퓨트 계약 (#955 / #109)

- 지원되는 Mold 대상의 운영·테스트 페일오버에서만 대상 오퍼링과 CPU 수, CPU 속도(MHz), 메모리(MiB)를 받는다. 고정형 오퍼링 필드는 오퍼링을 따르고, 가변 필드는 실행값과 Plan 기본값 순으로 결정한다. 값이 부족한 과거 동적 Plan은 대상 오퍼링과 값을 보완해야 하며 원본 조회 없이 검증한다.
- API가 받은 필드의 정규화된 값과 실제 적용할 값을 기존 Run 요청 JSON에 별개로 저장한다. 확정된 오퍼링 UUID 및 사양은 실행 재시도와 재시작의 기준이다. 같은 idempotency key로 입력을 변경하면 기존 Run과 자원을 유지하고 충돌을 반환한다.
- Cloud가 Plan 소유자와 호출자의 오퍼링 접근 권한, 범위, 변경 조건과 용량을 확인한다. 대상의 스냅샷 재검증에서 유효성 또는 사양이 달라지면 중단한다. 운영 replica의 변경은 보호 Plan과 Run 소유권이 확인된 정지 VM에서 기존 VM 오퍼링 변경 절차로만 수행한다. 실행 사양을 확인한 뒤 기동하며, 실패한 경우 기동하지 않고 재시도 또는 기존 복구 절차를 사용한다. 대상 VM이나 디스크를 삭제해 재생성하지 않는다.
- Cloud가 FTCTL에 전달하는 기존 profile의 `request.targetCompute`에는 `serviceOfferingId`(UUID), `cpuNumber`, `cpuSpeed`, `memoryMiB`를 넣는다. FTCTL은 해당 Plan/Run의 동일 스냅샷을 게스트 준비 manifest의 `target.compute`에 기록한다. 소스 사양 및 boot hardware와 별개다. 실행 전용 정보는 Plan 매핑과 역방향 재복제의 기본 사양에 반영하지 않는다.
- 기존 테스트 세션은 동일 Run이 소유한 VM만 다시 사용한다. 신규 테스트 VM과 해당 세션 자원만 변경·정리한다. 정리 후 Plan과 운영 replica 설정을 비교한다.
- 검증은 두 실행 유형에서 신규·기존 및 고정형·가변형, 작고 큰 사양, 충돌·실패·재시작과 원본 단절을 포함한다. 실제 VM XML의 CPU·메모리, Cloud Run, FTCTL manifest를 대조한다. 기존 DR lifecycle 및 release tombstone도 확인한다.

### Cloud #955 페일백 검증에서 발견한 저장소 경계

- RBD 이미지의 복원점 메타데이터가 커지면 `qemu-img info` JSON을 인자 하나에 넣는 프로브가 Linux 인자 한도를 넘는다. 블록 복사의 크기 조회는 JSON을 표준 입력으로 읽고 기존 크기 검증을 유지한다.
- GFS2 복원점의 복제 완료본을 대상 경로에 rename하면 관리 export가 기록한 inode가 바뀐다. 전체 디스크 검증 및 writer 차단 후 열린 대상 파일을 제자리에서 복원하고 fsync한다. 중단된 복원은 저널과 동일한 불변 복원점으로 재시도한다. 기존 물리 identity 비교를 유지하며, 이전 버전에서 이미 교체된 backing은 자동 승인하지 않는다.
