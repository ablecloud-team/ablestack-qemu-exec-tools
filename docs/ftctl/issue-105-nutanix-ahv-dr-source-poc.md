# Nutanix AHV 스냅샷 데이터 경로 PoC

[Cloud #956](https://github.com/ablecloud-team/ablestack-cloud/issues/956) · [Qemu #105](https://github.com/ablecloud-team/ablestack-qemu-exec-tools/issues/105) · 2026-12-01

Prism Central pc.7.3.1.18, Prism Element AOS 7.0.1.15, AHV 10.0.1.9 환경이다. PE의 `/api/nutanix/v3/vm_snapshots`로 만든 crash-consistent 스냅샷의 raw 파일을 NFS로 읽었다. 작업자는 31번 공유 GFS2의 qcow2와 32번 Ceph RBD의 raw 이미지를 사용했다. PC v4.1 복구 지점은 생성 및 조회 후 삭제했다. v4 경로에서 전체 디스크 바이트 읽기는 검증되지 않았다. [Nutanix v2 API](https://www.nutanix.dev/api_reference/apis/prism_v2.html) · [Nutanix v3 API](https://www.nutanix.dev/api_reference/apis/prism_v3.html) · [Nutanix v4 변경 구간 안내](https://www.nutanix.dev/2025/01/15/nutanix-v4-disaster-recovery-api-series-part-2-changed-blocks-tracking-cbt-and-changed-regions-tracking-crt/)

## 검증 결과

| 검증 | 관찰 결과 |
| --- | --- |
| 실행 중인 Rocky SCSI | 10 GiB와 8 GiB 두 디스크를 GFS2와 RBD로 각각 전체 복사했다. 네 쌍 모두 `qemu-img compare`가 0으로 종료했다. |
| 변경이 없는 Rocky SCSI | 서로 다른 스냅샷 간 두 디스크의 변경 구간이 각각 0개였다. 두 저장소에서 쓰기 없이 이후 스냅샷과 전체 바이트를 대조했다. |
| Windows Server 2022 SCSI | 원본 32 GiB 시스템 디스크에서 실제 변경 구간 15개와 102,400바이트를 조회했다. 8 GiB 데이터 디스크는 변경 구간이 0개였다. GFS2와 RBD 모두 변경 적용 후 두 디스크의 전체 논리 바이트가 후속 스냅샷과 일치했다. |
| 정지·호스트 이동 | NIC가 없는 일회용 VM의 정지 상태와 AHV 호스트 이동 후 스냅샷에서 각각 128 MiB와 256 MiB 두 vDisk를 식별했다. 이동 전후 물리 vDisk ID가 같았고 변경 구간은 각각 0개였다. |
| 유실된 기준 | 존재한 적이 없는 baseline 파일을 넘겼을 때 두 디스크에서 HTTP 400을 받았다. 삭제 직후 provider GET이 404인 실제 스냅샷의 기존 파일 경로에는 변경 구간 0개가 반환됐다. baseline 수명과 파일 증거를 먼저 확인해야 한다. |
| 인증과 NFS 접근 거부 | 무인증 VM 조회에서 HTTP 401을 확인했다. 비인가 서비스 컨테이너는 같은 작업자에서 읽기 전용 마운트를 요청했을 때 서버가 거부했다. 관리자 자격에서 API를 검증했고 제품별 최소 라이선스와 세분화된 별도 서비스 계정 역할은 확정하지 못했다. |
| 스냅샷 매핑 | 스냅샷 응답에서 실제 두 디스크 외에 서비스 컨테이너 경로 2개를 반환했다. PE v2 VM 인벤토리에서 CD-ROM을 제외한 두 물리 vDisk로 스냅샷 파일을 검증했다. PC v4 디스크 장치 ID와 PE 물리 vDisk UUID가 달랐다. |

## 재현 절차

1. PE v2 VM의 `vm_disk_info`에서 CD-ROM을 제외하고 버스·인덱스, 물리 vDisk UUID, 논리 크기를 확보한다. PC 인벤토리의 논리 디스크는 버스·인덱스로 대조한다. 같은 위치·ID가 둘 이상이거나 기대 디스크가 빠졌으면 실패한다.
2. 정확한 VM UUID의 PE v3 스냅샷을 생성한다. 생성 응답의 스냅샷 UUID를 즉시 기록한다. 완료된 스냅샷 이름과 VM UUID를 검증하고 `snapshot_file_list`의 실제 경로를 데이터 디스크와 일대일로 연결한다.
3. 작업자에서 지정한 컨테이너를 `ro,vers=3,proto=tcp,nolock,nosuid,nodev,noexec`로 마운트한다. 각 파일은 `/<container>/.snapshot/.../.acropolis/vmdisk/<physical-vdisk-uuid>`에 속해야 한다. 실제 raw 파일의 논리 크기, 정규 경로, 읽기 가능성을 확인한다.
4. `qemu-img convert -f raw -O qcow2`로 소유한 qcow2 파일을 만들거나 `qemu-img convert -f raw -O raw`로 소유한 RBD 이미지를 만든다. `qemu-img compare -q -f raw -F <target-format> <source> <target>`가 각 디스크에서 0인지 확인한다.
5. PE의 `/api/nutanix/v3/data/changed_regions`에 기준·이후 스냅샷의 디스크 위치를 전달한다. 기준과 이후 스냅샷의 존재, VM·백킹 UUID·크기를 검증한 다음 모든 페이지와 구간을 수집한다. 중복·겹침·크기 밖·미지원 종류를 오류로 처리한다. 이후 스냅샷의 해당 offset에서 읽은 바이트를 같은 offset에 적용한다. 모든 변경을 적용한 다음 전체 대상 이미지를 이후 스냅샷과 비교한다.
6. 기준 경로를 바꿔 실패 응답을 재현한다. 실제 기준 스냅샷 삭제 후에는 경로 문자열로만 변경 API를 호출해 0개가 반환되더라도 이전 기준을 적용할 수 없는지 확인한다.
7. 해당 실행에서 만든 잠금 및 경로를 검증해 마운트를 해제한다. 정확한 소유 ID를 확인하고 스냅샷, 테스트 VM, qcow2/RBD 이미지가 사라졌는지 조회한다.

임시 자원만 정리했다. PE 스냅샷 7개와 PC 복구 지점은 정확한 ID로 삭제를 확인했다. 일회용 VM은 PC·PE v3 조회에서 404였고 PE v2 목록에도 없었다. 31.1·31.2의 qcow2 4개 및 32.1·32.2의 RBD 4개는 개별 경로로 조회해 삭제를 확인했다. 원본 9대의 전원, 펌웨어, UUID 및 디스크 구성은 PC/PE에서 전후 일치했다.

## 구현 경계

- `lib/n2k/source_adapter.sh`의 Prism snapshot 작업과 물리 vDisk 매핑, `lib/n2k/nutanix_api.sh`의 요청 유틸리티, 읽기 전용 NFS 및 변경 구간 처리 로직은 검토 가능한 재사용 단위다. 마이그레이션의 원본 종료, 변환, 임시 복원 VM, 컷오버 전체 실행 경로는 지속 DR에서 사용하지 않는다.
- 작업자가 원본 VM의 현재 AHV 호스트가 아닌 Prism Element 및 스토리지에 도달하면 복제할 수 있다. API의 TLS 신뢰와 저장소 ACL을 별도로 확인한다. 원본 사이트와 Plan의 안전한 참조를 사용하고 자격증명과 셸 인수를 로그에 노출하지 않는다.
- ID·가상 크기가 일치하는 모든 디스크를 검증한 후에만 소유한 checkpoint를 게시한다. 작업 취소, 권한 변경, 대상 오류, lease 상실 시 기존 복구 지점은 유지한다. 유효 기준의 확인이 실패하면 변경 없음 처리 전에 실패시키고 재시드 여부를 결정한다.
- Full Seed와 증분 구현은 이 데이터 경로를 사용할 수 있다. 복구·테스트·해제는 대상 체크포인트 기반으로 후속 이슈에서 검증한다. AHV 방향 쓰기, 페일백, 재보호는 미지원 상태로 둔다.
