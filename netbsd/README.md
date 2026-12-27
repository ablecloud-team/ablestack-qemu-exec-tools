# NetBSD용 ABLESTACK Tools
NetBSD 11.1과 10.2 amd64 전용 통합 매체입니다. COM1을 콘솔, COM2를 ISA QGA 전용으로 구성합니다. root로 CD를 마운트하고 sh install-netbsd.sh를 실행합니다.
빈 이미지 제작 시에만 --golden-image를 추가합니다. 신뢰할 수 있는 ConfigDrive 또는 Mold DHCP 서버에서 제공한 키와 사용자 데이터를 사용합니다. netbsd 계정과 bcrypt 암호 해시, ssh_authorized_keys, runcmd를 지원합니다. 전체 cloud-init 구현은 아닙니다.
프로세스 제어는 관리자가 /usr/local/etc/ablestack-worker.json에 지정한 비특권 사용자와 절대 경로 argv로 시작한 자식만 대상으로 합니다. ablestack_worker 서비스는 기본적으로 꺼져 있습니다.

## 관리 대상 등록

root 소유이며 그룹과 다른 사용자에게 쓰기 권한이 없는 /usr/local/etc/ablestack-worker.json을 만듭니다. user에는 전용 비특권 계정을, argv에는 절대 경로로 지정한 포그라운드 프로그램과 인자 목록을 입력합니다. 실행 파일과 상위 디렉터리는 root 소유여야 하며 심볼릭 링크를 사용할 수 없습니다. 서비스 계정과 실행 프로그램의 권한을 확인한 후 echo ablestack_worker=YES >>/etc/rc.conf 및 /etc/rc.d/ablestack_worker start를 실행합니다. 종료한 서비스를 다시 시작하려면 게스트에서 /etc/rc.d/ablestack_worker start를 실행합니다.

콘솔 암호는 72바이트 이하로 정하고 bcrypt 2a 또는 2b 해시(비용 04~15)를 사용합니다. NetBSD의 crypt 형식에 맞게 2a로 저장합니다.
