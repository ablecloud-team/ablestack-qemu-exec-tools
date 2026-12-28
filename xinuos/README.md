# UnixWare 7 / OpenServer 6 guest evaluation

**루트 파일시스템 확장은 수동 작업입니다.** Mold에서 루트 디스크를 늘려도
VxFS의 / 용량은 자동으로 늘어나지 않습니다. 이 ISO는 디스크 레이블이나
파일시스템을 변경하지 않습니다. 설치 전 필요한 루트 용량을 정하십시오.
기존 VM은 복구 가능한 백업을 준비하고 공급사에 현재 버전의 ODM 및
VxFS 확장 권한과 절차를 확인하십시오. 파티션만 변경하면 데이터가 손실될
수 있습니다. 권한이 없다면 별도 데이터 디스크 사용 또는 큰 디스크로
재설치한 후 복원하는 방법을 검토하십시오.

Use the matching install-*.sh with --check to inspect the disk.
With --install it installs local inspection and process utilities. Add the
name of a dedicated, non-root account as the next argument only to opt in
to first-boot configuration using a trusted CloudStack ConfigDrive.
User data is saved privately and never executed. Existing keys are not replaced.
Run /usr/bin/perl /opt/ablestack/xinuos/process.pl list or test to inspect the
process table or exercise a temporary supervised child. No remote command service
is enabled. This is development media.
