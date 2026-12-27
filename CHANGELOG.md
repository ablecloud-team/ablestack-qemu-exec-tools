# Changelog

이 문서는 ablestack-qemu-exec-tools 프로젝트의 모든 변경 이력을 기록합니다.
형식은 [Keep a Changelog](https://keepachangelog.com/en/1.0.0/)를 참고하며
버전 기기는 [Semantic Versioning](https://semver.org/)을 따릅니다.

---

## [Unreleased]

### Added

- 새로운 기능 추가 예정 목록

### Changed

- 변경 예정 사항

### Fixed

- 수정 예정 버그 목록

---

## [0.11.1] - 2026-12-27 Europa FT 업데이트

### Added

- Europa FT 1차 릴리즈로 라이브 페일백 직후 검증된 보조 RAW krbd 디스크를 재사용한다. 중복 초기 복사를 생략하고 전체 온라인 미러링, 최종 flush 및 COLO 역할 검사를 유지한다. [#234](https://github.com/ablecloud-team/ablestack-qemu-exec-tools/pull/234)
- GFS2 초기 보호 및 재보호 중 NBD 등록 응답이 유실되면 실제 export 목록을 확인하고 미등록이 확인된 때만 한 번 재시도한다. [#233](https://github.com/ablecloud-team/ablestack-qemu-exec-tools/pull/233)

### Changed

- krbd 기본 경로, 전환 시 역할 재확인, 페일백 VLAN 복원, GFS2 스냅샷 복구 내용 검증을 포함한다. [#226](https://github.com/ablecloud-team/ablestack-qemu-exec-tools/pull/226)
- 기존 설정 파일에 명시된 librbd는 자동으로 전환하지 않는다. 후보 호스트에 동일한 FTCTL을 먼저 설치하고 [Mold #2354](https://github.com/ablecloud-team/ablestack-cloud/pull/2354)의 복구 계약 지원 여부를 확인한다. [운영 안내](docs/ftctl/2350-krbd-xcolo.md)

---

## [0.3.0] - 2025-09-25

### Added

- Windows MSI 빌드 스크립트(`build-msi.ps1`) 버전/릴리즈 깃해시 반영
- Product.wxs에 설치 버전/릴리즈 깃해시를 MSI 생성 시 메트리에 기록하는 기능 추가
- GitHub Actions `build.yml` 에 릴리즈 자동화(RPM/DEB/MSI 빌드 및 Release 업로드)

### Changed

- Makefile: `VERSION` 파일 참조 방식으로 변경
- RPM spec/DEB control: 자동으로 버전/릴리즈 반영하도록 수정

### Fixed

- Windows 빌드 시 WiX 장치 처리 수정
- DEB 패키지 control 파일 버전 하드코딩 문제 수정

---

## [0.2.0] - 2025-09-15

### Added

- Linux용 vm_exec.sh, agent_policy_fix.sh 스크립트 작성
- DEB/RPM 패키지 초기 지원
- GitHub Actions ci.yml 추가

---

## [0.1.0] - 2025-08-30

### Added

- 프로젝트 초기 생성
- 기본 VM 게스트 명령 실행 기능 (Linux/Windows)
