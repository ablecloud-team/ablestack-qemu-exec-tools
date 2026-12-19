# ablestack-qemu-exec-tools 설치 및 배포 가이드

## 1. 준비사항

- **개발 환경**
  - GitHub 저장소 접근 권한
  - `git` 명령어 사용 가능
- **CI/CD**
  - GitHub Actions 설정됨(`.github/workflows/ci.yml`, `build.yml` 존재)
- **필수 파일**
  - `VERSION` (버전 및 릴리즈 번호 정의)
  - `Makefile`
  - `rpm/ablestack-qemu-exec-tools.spec`
  - `deb/control`
  - `windows/msi/build-msi.ps1`, `Product.wxs`

---

## 2. 버전 관리

버전은 `VERSION` 파일에서 관리합니다.

```
VERSION=0.3.0
RELEASE=1
```

- **VERSION**: 메이저/마이너 버전 (`0.3.0`)
- **RELEASE**: 동일 버전 내 빌드 차수 (`1`, `2` 등)

---

## 3. 로컬 빌드 (옵션)

### RPM 빌드 (RHEL 계열)

```bash
make rpm
ls rpmbuild/RPMS/*/*.rpm
```

### DEB 빌드 (Ubuntu 계열)

```bash
make deb
ls build/deb/*.deb
```

### MSI 빌드 (Windows)

```powershell
make windows
Get-ChildItem windows/msi/out/*.msi
```

---

## 4. GitHub Actions 기반 CI

- **?�작 조건**: `push` (main, develop 브랜�?, `pull_request`
- **?�행 ?�용**:
  - `make all` ?�행 (기본 빌드 검�?
- **목적**: 코드가 깨�?지 ?�았?��? ?�인

---

## 5. GitHub Actions ??Release 빌드

- **?�작 조건**: `git tag vX.Y.Z && git push origin vX.Y.Z`
- **?�행 ?�용**:
  - RPM 빌드 (Rocky Linux 9 컨테?�너)
  - DEB 빌드 (Ubuntu 최신)
  - MSI 빌드 (Windows + WiX v4)
- **결과�?*:
  - GitHub Release??`.rpm`, `.deb`, `.msi` ?�동 ?�로??- **릴리�??�트**:
  - `git log` 기반 ?�동 ?�성 (직전 ?�그 ?�후 커밋 ?�역)

---

## 6. 릴리�??�차

1. **버전 갱신**

   ```bash
   echo "VERSION=0.3.0" > VERSION
   echo "RELEASE=1" >> VERSION
   git add VERSION
   git commit -m "Bump version to 0.3.0-1"
   ```

2. **?�그 ?�성**

   ```bash
   git tag v0.3.0
   git push origin main --tags
   ```

3. **GitHub Actions ?�행**
   - Actions ??��???�크?�로???�인
   - 빌드 ?�료 ??Release ?�이지 ?�동 ?�성

4. **릴리�??�인**
   - `Release` ?�이지?�서 `.rpm`, `.deb`, `.msi` ?�운로드 가??   - 릴리�??�트 = `git log` ?�동 ?�성 ?�용

---

## 7. ?�치 ???�인 (Windows)

MSI ?�치 ??PowerShell?�서:

```powershell
Get-ItemProperty "HKLM:\SOFTWARE\AbleStack\QemuExecTools" |
  Select-Object Version, Release, GitHash, InstallDir
```

---

## 8. ?��?보수 ??- **??버전 배포** ?�에??`VERSION` ?�일�??�정 ???�그 ?�시 ??Actions ?�동 ?�행

- **긴급 ?�치** ?�에??`RELEASE` 값을 증�? (`2`, `3` ??
- **릴리�??�트 관�?*�????�교?�게 ?�려�?`CHANGELOG.md`�?추�??�도 ??(?�재??`git log` 기반)

---

# ???�약

- **ci.yml** ??개발 브랜�?PR 빌드 검�?
- **build.yml** ???�그 기반 ?�식 릴리�?빌드 & ?�동 ?�로??
- **?�용?�는 VERSION ?�정 + ?�그 ?�시�??�면 ??*

## FTCTL 설치와 업데이트 시 방화벽 정책 유지

Cube 설치 중에는 firewalld 데몬이 동작하지 않습니다. FTCTL은 서비스 정의를 설치하고 `firewall-offline-cmd`로 대상 영역에 영구 등록합니다. 첫 부팅 후에는 다음 명령으로 영구 설정과 실행 중인 규칙을 모두 확인합니다.

```bash
sudo /usr/local/bin/ablestack_vm_ftctl_firewalld status
sudo firewall-cmd --get-active-zones
sudo firewall-cmd --info-service=ablestack-vm-ftctl-remote-nbd
```

기본 등록 대상은 firewalld의 기본 영역입니다. 운영 환경에서는 설치 전 관리 인터페이스가 속한 영역을 확인하세요. 영역 전체에 등록하면 해당 영역에서 접근 가능한 모든 출발지에 서비스 포트가 열립니다. 범위를 제한해야 한다면 설치 전에 `/etc/ablestack/ablestack-vm-ftctl.conf`에 다음과 같이 지정합니다. 주소는 해당 사이트의 워커 주소로 바꿉니다.

```bash
FTCTL_FIREWALLD_ZONE="public"
FTCTL_FIREWALLD_SOURCES="192.0.2.10/32 192.0.2.11/32"
```

기존 영역 전체 허용이 있으면 출발지 제한만 추가해도 범위가 좁아지지 않습니다. 현재 허용 범위와 사용 중인 연결을 검토한 뒤 변경합니다. 포트는 같은 설정 파일의 실제 값을 따릅니다. 기본 NBD 범위는 TCP 10809–10872이며 자동 할당 범위는 TCP 11809–11824입니다.

### 실행 중인 호스트

Mold 보안그룹과 libvirt는 firewalld 외부에서도 커널에 직접 규칙을 만듭니다. 전체 방화벽을 다시 읽으면 이 규칙이 사라질 수 있습니다.

- RPM과 `install.sh`는 `apply`로 FTCTL을 반영합니다. 운영 중 설정을 다시 적용하려면 `sudo /usr/local/bin/ablestack_vm_ftctl_firewalld reload`를 실행합니다. 두 작업 모두 FTCTL 범위에서만 동작합니다.
- firewalld가 새 서비스 XML을 아직 읽지 않았다면 현재 실행 환경에 필요한 포트를 임시 rich rule로 허용합니다. 이때 영구 영역에는 서비스로 등록됩니다. 등록 상태와 포트는 도구의 `status`로 검사합니다.
- 자동으로 firewalld나 libvirtd를 재시작하거나 `firewall-cmd --reload`, `--runtime-to-permanent`를 실행하지 않습니다. 다른 도구나 관리자가 별도로 수행하는 전역 재적용은 이 보호 범위에 포함되지 않습니다.

### 백업과 검증

변경 전에 `/var/backups/ablestack/ftctl-firewall/` 아래에 작업별 비공개 디렉터리를 만듭니다. 출력된 `backup=` 경로에서 `complete` 파일이 있어야 백업이 끝난 것입니다. chroot에서는 설치 대상의 영구 설정만 저장합니다. 실행 중인 호스트에서는 firewalld 영역·정책·직접 규칙과 설치된 도구가 제공하는 IPv4·IPv6·브리지 규칙, IP 집합 및 nftables 규칙을 저장합니다.

백업이나 등록 검사에 실패하면 성공으로 처리하지 않습니다. 변경 후 기존 체인과 정책, 점프를 포함한 규칙의 상대 순서와 직접 규칙을 확인합니다. 동시에 다른 관리자가 정책을 바꿔도 오류가 보고될 수 있습니다. 이때 백업과 현재 상태를 비교합니다. 과거 테이블 전체를 일괄 복원하면 그 사이 생성된 VM이나 보안그룹 변경을 덮어쓸 수 있습니다.

### 회귀 시험

`bash tests/ftctl_firewalld_no_reload_smoke.sh`와 `bash tests/ftctl_firewalld_policy_smoke.sh`는 모의 환경에서 실행합니다. 별도 Rocky Linux 시험 환경에서는 firewalld, iptables, dbus-daemon과 네임스페이스 권한을 준비하고 `sudo bash tests/ftctl_firewalld_netns_smoke.sh`를 실행합니다. 격리된 네트워크에서 직접 추가한 필터의 TCP 허용과 차단을 설치 전후와 설정 변경 후에 대조합니다.
