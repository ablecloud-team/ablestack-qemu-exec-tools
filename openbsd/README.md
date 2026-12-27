# OpenBSD용 ABLESTACK Tools
OpenBSD 8.0과 7.9 amd64 전용 통합 매체입니다. COM1을 콘솔, COM2를 ISA QGA 전용으로 구성합니다. root로 CD를 마운트하고 ksh install-openbsd.sh를 실행합니다.
빈 이미지 제작 시에만 --golden-image를 추가합니다. 신뢰할 수 있는 ConfigDrive 또는 Mold DHCP 서버에서 제공한 키와 사용자 데이터를 사용합니다. openbsd 계정과 bcrypt 암호 해시, ssh_authorized_keys, runcmd를 지원합니다. 전체 cloud-init 구현은 아닙니다.
프로세스 제어는 관리자가 /usr/local/etc/ablestack-worker.json에 지정한 비특권 사용자와 절대 경로 argv로 시작한 자식만 대상으로 합니다. ablestack_worker 서비스는 기본적으로 꺼져 있습니다.
