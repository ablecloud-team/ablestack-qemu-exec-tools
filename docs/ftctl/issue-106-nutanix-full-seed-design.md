# Nutanix AHV Full Seed 엔진

Cloud #957이 제공하는 `NUTANIX_TO_KVM` Plan은 원본 공급자를 `NUTANIX`, 대상을 `ABLESTACK`으로 전달한다. 원본 VM UUID와 PE HTTPS 주소, 디스크별 PE 물리 vDisk UUID 및 논리 크기로 실행마다 인벤토리를 대조한다. Prism 암호는 기존 Agent 런타임 자격증명 채널에서 읽는다. 자격증명 값은 영속 profile과 이벤트에서 제외한다.

작업자는 대상 공유 저장소에 직접 접근하고 PE의 스냅샷을 읽기 전용 NFS로 마운트한다. 각 원본의 현재 AHV 호스트에 의존하지 않는다. FTCTL의 기존 대상 경로 정규화, 소유권 영수증, scheduler writer fence, transfer timeout 및 다중 디스크 checkpoint barrier를 사용한다. 각 스냅샷 파일과 가상 크기를 확인하고 대상 디스크에 전체를 쓴 뒤 전체 내용을 비교한다. 모든 디스크 작업을 통과한 결과만 내구성 있는 체크포인트 게시 대상으로 전달한다.

작업 디렉터리에는 고유한 소유 이름과 스냅샷 UUID의 영수증을 둔다. 종료 시 동일한 VM과 스냅샷인지 확인하고 제거한다. 프로세스가 강제 종료되면 동일 실행에서 영수증을 재확인하며, 남은 스냅샷에는 공급자 만료 시각을 둔다. API 또는 NFS 오류와 부분 데이터 쓰기는 다음 성공 체크포인트를 만들지 않는다.

최초 동기화 및 명시적인 Full Reseed를 사용한다. 주기적 증분, 복구 및 역방향 운용은 후속 P4 검증 범위다. 기존 VMware·ABLESTACK 경로는 기존 공급자 규칙을 사용한다.
