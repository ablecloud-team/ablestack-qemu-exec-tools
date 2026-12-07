<!--
Licensed to the Apache Software Foundation (ASF) under one
or more contributor license agreements.  See the NOTICE file
distributed with this work for additional information
regarding copyright ownership.  The ASF licenses this file
to you under the Apache License, Version 2.0 (the
"License"); you may not use this file except in compliance
with the License.  You may obtain a copy of the License at

  http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing,
software distributed under the License is distributed on an
"AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
KIND, either express or implied.  See the License for the
specific language governing permissions and limitations
under the License.
-->

# ABLESTACK 양방향 DR 운영 작업의 FTCTL 계약

[Cloud Epic #2143](https://github.com/ablecloud-team/ablestack-cloud/issues/2143) · 기준 코드 `41e57114996` · 2026-12-07

## 현재 경계

- RBD 복제의 스냅샷 이름은 계획에서 계산한 식별자와 실행 순번을 사용한다. 증분은 기록된 기준 스냅샷과 현재 DR 스냅샷을 기준으로 계산한다. qcow2 경로는 디스크별 영속 비트맵의 기록 가능 여부와 체크포인트를 사용한다. 체크포인트 봉인에서 외부 backing을 평탄화한다는 사실은 사용자 VM 스냅샷이 변경하는 활성 체인의 동시 사용을 보장하지 않는다.
- Cloud의 원본 브로커는 VM의 최신 위치와 활성 FTCTL 런타임 소유자를 고려한다. 그 자체로 실행 중인 QMP 작업·오래된 워커·신규 위치 간의 인계를 보장하지 않는다.
- 이 설계는 Cloud의 정책·권한 판단을 운영 작업 진입점으로 사용한다. FTCTL은 호스트와 저장소에서만 확인할 수 있는 전송·디스크·권한 증거를 반환하고 환경이 바뀌면 실제 쓰기 또는 지점 게시 직전에 다시 검증한다.

[RBD 스냅샷 이름 및 기준점](https://github.com/ablecloud-team/ablestack-qemu-exec-tools/blob/41e5711499627014eb38cd8030c78462a0f81ba0/lib/ftctl/dr_ablestack.sh#L2788-L2825) · [qcow2 비트맵 확인](https://github.com/ablecloud-team/ablestack-qemu-exec-tools/blob/41e5711499627014eb38cd8030c78462a0f81ba0/lib/ftctl/dr_ablestack.sh#L1247-L1329) · [불변 체크포인트 복사](https://github.com/ablecloud-team/ablestack-qemu-exec-tools/blob/41e5711499627014eb38cd8030c78462a0f81ba0/lib/ftctl/qcow2_checkpoint.py#L324-L341)

## P1 호스트 이동과 전원

1. 계획·VM·세대 및 쓰기 권한을 재확인한다. 공유 스토리지의 같은 디스크에서 진행 가능한 호스트 이동과 디스크를 옮기는 작업을 구분한다. 복제 주기와 QMP 블록 작업은 이동 전 안전한 경계까지 마무리하거나 경합 사유를 반환한다.
2. 이동 이후 VM의 실제 위치, 디스크 식별자, 스토리지 접근 가능성과 작업 소유권을 새로 확인한다. RBD는 기존 이미지·스냅샷과 기준점의 동일성을, qcow2는 파일·활성 노드·영속 비트맵의 동일성과 유효성을 확인한다. 같은 디스크 경로 문자열만으로 증분을 재개하지 않는다.
3. 증분의 연속성을 입증하면 기존 기준점을 사용한다. 증거가 부족하면 이전에 게시된 READY 지점과 참조를 유지하고 재시드 필요 상태를 반환한다. 지연 작업이 새 세대에 쓰거나 지점을 게시할 수 없어야 한다.
4. 안정적 권한 측의 정상 전원 작업과 저장소 기반 오프라인 복제를 지원한다. 권한 전환 중 전원 작업은 기존 DR 실행에서만 허용한다. 원본 단절 시 대상의 검증된 복구 지점과 격리 계약으로 복구할 수 있어야 하며, 원본 재접속 시 오래된 워커와 전원 작업의 권한을 다시 검증한다. 유지보수와 정리에서도 동일한 자원 소유권 확인을 사용한다.

### QEMU Tools #139의 워커 권한과 복구 지점 게시

복제 주기를 시작할 때 Plan, VM이 포함된 프로필, 원본·대상 쓰기 권한, Cloud 권한 세대와 로컬 워커 소유권을 기록한다. 같은 증거를 복제, 대상 확인, 복구 지점 등록과 READY 상태 기록에 사용한다. 권한을 재사용하기 직전에 원본과 활성 세션을 다시 확인하며, 세대가 바뀌면 이전 워커의 실패나 성공 상태로 새 세대의 복구 지점과 상태를 덮어쓰지 않는다.

호스트가 다시 시작될 때 보호 해제 기록이나 대상의 쓰기 권한이 확인된 원본 워커는 새 쓰기 작업을 시작하지 않는다. 대상에서 재보호가 완료된 경우에는 활성 재보호 세션의 Plan과 Run이 일치하고 프로필이 확정된 역방향 프로필과 동일한 워커만 복제를 이어 간다. 마지막 READY 복구 지점은 유지한다. 계획된 페일오버의 최종 복제 및 페일백의 역복제도 같은 게시 전 검사를 사용한다.

### QEMU Tools #140의 원본 라이브 마이그레이션 인계

Cloud는 안정적인 SOURCE 권한과 같은 공유 저장소를 확인한 뒤 활성 복제 워커의 일시중지 Run을 완료합니다. dr-source-migration-check의 QUIESCE는 복제 주기 잠금을 잡고 일시중지를 요청합니다. 전송이 완료되어 게시를 기다리는 지점은 기존 워커가 게시한 뒤 일시중지를 확정합니다. DRAINED 단계에서는 기존에 일시중지된 워커의 Plan과 VM, Cloud 권한 세대, 일시중지 Run, 제어 세대, 기존 READY 지점이 일치하는지 검사합니다. 게시 완료를 기다리는 체크포인트나 새 워커가 남아 있으면 해당 시도의 경합 사유를 반환합니다.

CAPTURE 단계는 기존 VM 호스트에서 활성 도메인의 UUID와 쓰기 가능한 모든 디스크를 확인합니다. QMP 블록 작업이 비어 있어야 합니다. RBD는 이미지와 Ceph 클러스터의 식별자, 기준 스냅샷 이름과 ID, 가상 용량을 확인합니다. GFS2/qcow2는 파일시스템 UUID와 inode, 활성 디스크 노드, 정상적으로 기록 중인 DR 영속 비트맵을 확인합니다.

VERIFY 단계는 실제 이동 대상에서 같은 증거를 다시 조회합니다. 증거가 다르면 기존 READY 지점을 유지하고 재시드 또는 재확인 사유를 반환합니다. 증거가 일치하고 새 워커가 아직 없는 호스트에서는 확인된 RBD 기준 스냅샷으로 로컬 캐시를 준비할 수 있습니다. RETIRE 단계는 기존 워커의 일시중지 제어 세대가 일치할 때에만 STOP으로 전환합니다. 그다음 Cloud가 기존 READY 지점과 새 권한 범위를 넘겨 RECOVER_SYNC를 호출합니다.

## P2 사용자 스냅샷과 디스크 형상

- 사용자 VM 디스크·디스크+메모리·볼륨 스냅샷의 사용 가능 여부를 볼륨 형식, 활성 블록 작업, 현재 기준점과 실제 소유권으로 판단한다. 처음에는 RBD 일반 볼륨 스냅샷 생성·삭제와 DR 증분의 공존을 검증한다. qcow2 체인 변경 및 메모리 상태는 QMP 블록 노드·비트맵·복구 결과가 검증된 조합에 한해 지원을 확대한다.
- 체크포인트 보존 정책은 DR의 계획·지점·디스크·세대 증거로 확인한 아티팩트에만 적용한다. 이름 접두사나 스토리지 전체의 나열 결과로 소유권을 추정하지 않는다. DR 기준점은 사용자 작업이 삭제·되돌리지 못하게 하고 사용자 스냅샷은 DR 정리에서 보존한다.
- CPU·메모리 변경은 Cloud의 실행별 사양 계약에 따른다. 디스크 형상이 달라질 때 기존 매핑으로 쓰지 말고 검증 가능한 사유를 반환한다. 향후 확장 경로는 새 매핑·세대 및 필요시 전체 재시드를 적용한 뒤 검증된 세트만 게시한다. 부분 변경 또는 실패에서 직전 정상 지점과 저장소 소유권이 유지돼야 한다.

### QEMU Tools #141의 사용자 스냅샷과 DR 소유권

RBD 원본 기준점과 대상 복구 지점은 Plan UUID, 지점 참조, 디스크 키, 세대, 목적과 Ceph FSID, 이미지 ID, 스냅샷 ID를 기록한다. 동일한 이름의 사용자 스냅샷이나 교체된 스냅샷은 소유권 오류를 반환한다. 기록이 없는 기존 지점의 복원 호환성을 유지하고 자동 삭제 후보에서 제외한다.

호스트 명령 dr-user-snapshot-check는 dr-user-snapshot-v1 계약으로 원본 VM과 Plan, 권한 세대, READY 지점, 활성 QMP 디스크와 블록 작업, RBD 기준점 및 요청 스냅샷 소유권을 확인한다. RBD RAW 일반 볼륨 생성과 일반 스냅샷 삭제만 허용 대상으로 답한다. 활성 복제 주기, 대상 지점 게시 대기, QEMU 블록 작업 중에는 재시도 가능한 결과를 반환한다. 새 소유권 증거가 기록된 원본 기준점은 대상이 승인한 READY 지점과 정확히 일치해야 한다. 보호 중에는 사용자 되돌리기와 검증되지 않은 VM 디스크·디스크+메모리 스냅샷을 제한한다.

31 GFS2의 격리 도메인에서 메모리 복원 후 메모리 값을 확인했고, 외부 디스크 스냅샷 후 활성 qcow2가 별도 오버레이로 이동하는 것을 확인했다. 기존 파일과 오버레이의 데이터 복원 검증은 각각 통과했다. 보호 기준점까지 이어지는 체인 및 비트맵의 일관성은 이 작업 조합의 제품 지원 범위에서 제외한다.

## 검증 계획

- 31 GFS2/qcow2와 32 RBD의 양방향에서 호스트 이동, 정지 VM의 파일 복제, QMP 경합, 원본 격리 및 복귀, 권한 전환, 정상 증분과 안전한 재시드를 검증한다. 다중 디스크와 중간 디스크 실패가 있어도 부분 지점을 게시하지 않아야 한다.
- 사용자 스냅샷을 생성·삭제하는 동안 DR의 원본 기준점과 대상 READY 지점이 유지되는지 확인한다. 스토리지별로 사용자 스냅샷과 DR 지점을 독립 조회하고 마지막 READY 지점에서 실제 복구를 검증한다.
- VMware→RBD, RBD→RBD, SharedMountPoint qcow2→qcow2, 원본 사이트 단절, 복제 일시중지, 테스트 복구·정리, 페일오버·페일백과 release tombstone 회귀를 유지한다. 실행 증거와 사용자에게 반환하는 사유는 Cloud 설계와 같은 Epic에서 변경한다.

이번 PR은 설계와 재현 범위를 기록한다. 실 장비에서의 인수 조건은 제품 구현 뒤 검증한다.

### QEMU Tools #142의 디스크 매핑과 게시

ABLESTACK 간 보호 계획에서 복제 워커는 디스크 키·개수·가상 용량과 실제 원본 파일 또는 RBD 이미지 식별자를 쓰기 전에 확인한다. 현재 호스트에 VM이 실행 중이면 읽기 전용 장치를 제외한 QEMU 디스크 목록과 비교한다. 원격 또는 정지 VM의 공유 스토리지 경로는 배치를 고정하지 않고 파일 및 이미지 식별자로 확인한다. 대상 NBD는 디스크별 연결 위치와 동일한 내보내기 세대·가상 용량을 확인한다.

전체 디스크 전송 전후에 같은 매핑인지 확인하고 대상은 모든 디스크의 용량과 식별자가 맞을 때에만 새 복구 지점을 게시한다. 명시적 전체 재시드에서만 같은 디스크의 증설 또는 새 디스크 추가를 검증한다. 축소, 삭제, 동일 키의 원본 또는 대상 교체에는 제한 사유를 반환한다. 전송이 일부에서 실패하면 마지막 READY 지점과 저장소 소유권을 보존하고 미완료 전송이 남은 대상은 전체 재시드를 거쳐 복구한다.
