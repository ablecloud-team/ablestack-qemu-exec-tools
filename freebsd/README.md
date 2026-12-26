# FreeBSD amd64

15.2 및 14.5 UFS용 통합 매체다. 루트로 ISO에서 `sh install-freebsd.sh`를 실행한다.
새 BASIC-CLOUDINIT 이미지 제작에만 `--golden-image`를 붙인다. 이 모드는 키 전용 SSH를 설정하며
기존 VM의 원격 접속 정책을 바꿀 수 있다. 일반망은 호스트 이름을 주는 단일 Mold DHCP가 필요하다.

## 관리할 프로세스 등록

프로세스 목록의 일반 항목은 조회 전용이다. 이 버전에서는 VM당 전용 포그라운드 서비스
하나를 등록한다. 자식 프로세스를 분리하거나 스스로 데몬화하는 프로그램은 등록하지 않는다.
프로세스 실행 권한은 전용 일반 계정으로 제한한다. 예시는 재시작 확인용이며 실제 운영에서는
관리하려는 프로그램과 인수로 교체한다.

```sh
umask 077
echo '{"user":"nobody","argv":["/bin/sleep","3600"]}' >/usr/local/etc/ablestack-worker.json
chmod 600 /usr/local/etc/ablestack-worker.json
sysrc ablestack_worker_enable=YES
service ablestack_worker start
```

실행 파일과 모든 상위 디렉터리는 root 소유이고 그룹과 기타 사용자에게 쓰기를 허용하지 않아야 한다.
Mold 프로세스 목록을 새로 고친 뒤 ablestack-worker가 연결된 항목에서 종료, 강제 종료 또는
서비스 재시작을 선택한다. 종료한 서비스는 다시 시작할 때까지 정지 상태다. 실행 중 설정 변경 시
기존 요청은 거부된다. 새 설정은 관리자가 게스트에서 서비스를 다시 시작해 적용한다.
