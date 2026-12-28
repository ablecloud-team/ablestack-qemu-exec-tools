#!/usr/bin/env bash
# Copyright 2026 ABLECLOUD. Apache-2.0.
# Guest-only, offline installer from an ABLESTACK Tools family ISO.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
fail() { printf 'ABLESTACK Tools: %s\n' "$*" >&2; exit 4; }
golden=false
if [[ $# == 1 && $1 == --golden-image ]]; then
    golden=true
elif [[ $# != 0 ]]; then
    fail 'Usage: install-linux.sh [--golden-image]'
fi
[[ $EUID == 0 ]] || fail 'Run as root'
[[ $(uname -m) == x86_64 ]] || fail 'Only x86_64 is supported'
[[ -r /etc/os-release ]] || fail 'OS identity unavailable'
# os-release is administrator-owned distribution metadata, not ISO content.
# shellcheck source=/dev/null
source /etc/os-release
case "${ID:-}:${VERSION_ID:-}" in
    rhel:8.*|rhel:9.*|rhel:10.*)
        [[ $VERSION_ID =~ ^(8|9|10)\.[0-9]+$ ]] || fail "Invalid RHEL version"
        family=rhel; version=$VERSION_ID ;;
    sles:15.7|sles:16.0|sles:16.1) family=sles; version=$VERSION_ID ;;
    fedora:44|fedora:45) family=fedora; version=$VERSION_ID ;;
    centos:9|centos:10)
        [[ ${NAME:-} == "CentOS Stream" ]] || fail 'Expected CentOS Stream'
        family=centosstream; version=$VERSION_ID ;;
    ol:8.*|ol:9.*|ol:10.*)
        [[ $VERSION_ID =~ ^(8|9|10)\.[0-9]+$ ]] || fail "Invalid Oracle Linux version"
        family=oraclelinux; version=${VERSION_ID%%.*} ;;
    almalinux:8.*|almalinux:9.*|almalinux:10.*)
        [[ $VERSION_ID =~ ^(8|9|10)\.[0-9]+$ ]] || fail "Invalid AlmaLinux version"
        family=almalinux; version=${VERSION_ID%%.*} ;;
    rocky:8.*) family=rocky; version=8 ;;
    rocky:9.*) family=rocky; version=9 ;;
    rocky:10.*) family=rocky; version=10 ;;
    ubuntu:22.04|ubuntu:24.04|ubuntu:26.04) family=ubuntu; version=$VERSION_ID ;;
    debian:12|debian:13) family=debian; version=$VERSION_ID ;;
    *) fail "Unsupported guest OS: ${ID:-unknown} ${VERSION_ID:-unknown}" ;;
esac
[[ -f "$here/SHA256SUMS" ]] || fail 'ISO checksum manifest missing'
(cd "$here" && sha256sum -c --status SHA256SUMS) || fail 'ISO payload checksum mismatch'
[[ -r "$here/FAMILY" && $(cat "$here/FAMILY") == "$family" ]] || fail "Wrong Tools ISO for $family"
if $golden && [[ $family != rhel && $family != sles && $family != fedora && $family != centosstream && $family != oraclelinux && $family != almalinux && "$family:$version" != rocky:10 && "$family:$version" != ubuntu:26.04 && "$family:$version" != debian:13 ]]; then
    fail 'Golden mode supports RHEL 8-10, SLES 15 SP7 and 16.0-16.1, Fedora 44-45, CentOS Stream 9-10, Oracle Linux 8-10, AlmaLinux 8-10, Rocky 10, Ubuntu 26.04 and Debian 13 only'
fi
repo="$here/packages/$version"
[[ $family == rhel || $family == sles || -d "$repo" ]] || fail "Offline payload missing for $family $version"

python_ready() {
    for candidate in python3 python3.9 python3.11; do
        if command -v "$candidate" >/dev/null && "$candidate" -c 'import sys; assert sys.version_info >= (3, 8)' 2>/dev/null; then
            return 0
        fi
    done
    return 1
}
need_qga=false
if [[ $family == rhel || $family == sles ]]; then
    packages=(qemu-guest-agent chrony)
    if ! python_ready || [[ $family:$version == sles:15.7 && ! -x /usr/bin/python3.11 ]]; then
        case "$family:$version" in
            rhel:8.*) packages+=(python39) ;;
            sles:15.7) packages+=(python311) ;;
            *) packages+=(python3) ;;
        esac
    fi
    if $golden; then
        packages+=(cloud-init wget)
        if [[ $family == rhel ]]; then
            packages+=(cloud-utils-growpart xfsprogs NetworkManager)
        else
            packages+=(growpart e2fsprogs)
        fi
    fi
    if command -v getenforce >/dev/null && [[ $(getenforce) != Disabled ]]; then
        packages+=(policycoreutils policycoreutils-python-utils)
    fi
    missing=()
    for pkg in "${packages[@]}"; do
        rpm -q "$pkg" >/dev/null 2>&1 || missing+=("$pkg")
    done
    if (( ${#missing[@]} )); then
        if [[ $family == rhel ]]; then
            dnf -y --setopt='*.gpgcheck=1' install "${missing[@]}" || fail 'Check signed RHEL BaseOS and AppStream repositories'
        else
            zypper --non-interactive install --no-recommends "${missing[@]}" || fail 'Check registered SLES modules and repositories'
        fi
    fi
elif [[ "$family" == fedora || "$family" == rocky || "$family" == centosstream || "$family" == oraclelinux || "$family" == almalinux ]]; then
    rpm -q qemu-guest-agent >/dev/null 2>&1 || need_qga=true
    packages=()
    if $golden && [[ $family == fedora ]]; then
        command -v wget >/dev/null || packages+=(wget2-wget)
        command -v firewall-cmd >/dev/null || packages+=(firewalld)
    fi
    command -v chronyd >/dev/null || packages+=(chrony)
    if [[ $need_qga == true ]]; then packages+=(qemu-guest-agent); fi
    if ! python_ready; then
        if [[ $version == 8 ]]; then packages+=(python39); else packages+=(python3); fi
    fi
    if command -v getenforce >/dev/null && [[ $(getenforce) != Disabled ]]; then
        command -v semodule >/dev/null || packages+=(policycoreutils)
        command -v semanage >/dev/null || packages+=(policycoreutils-python-utils)
    fi
    if (( ${#packages[@]} )); then
        [[ -f "$repo/repodata/repomd.xml" ]] || fail 'Offline RPM repository metadata missing'
        key_file="/etc/pki/rpm-gpg/RPM-GPG-KEY-Rocky-$version"
        if [[ $family == fedora ]]; then
            key_file="/etc/pki/rpm-gpg/RPM-GPG-KEY-fedora-$version-primary"
            if [[ ! -r $key_file ]]; then key_file="/usr/share/pki/rpm-gpg/RPM-GPG-KEY-fedora-$version-primary"; fi
        elif [[ $family == centosstream ]]; then
            key_file=/etc/pki/rpm-gpg/RPM-GPG-KEY-centosofficial
            if [[ $version == 10 ]]; then key_file+=-SHA256; fi
        elif [[ $family == oraclelinux ]]; then
            key_file="/etc/pki/rpm-gpg/RPM-GPG-KEY-oracle"
        elif [[ $family == almalinux ]]; then
            key_file="/etc/pki/rpm-gpg/RPM-GPG-KEY-AlmaLinux-$version"
            if [[ $version == 8 && ! -r $key_file ]]; then key_file=/etc/pki/rpm-gpg/RPM-GPG-KEY-AlmaLinux; fi
        fi
        [[ -r "$key_file" ]] || fail 'Distribution signing key missing'
        command -v gpg >/dev/null || fail 'Distribution signing key verification requires gpg'
        case "$family:$version" in
            fedora:44) key_fingerprint=36F612DCF27F7D1A48A835E4DBFCF71C6D9F90A6 ;;
            fedora:45) key_fingerprint=4F50A6114CD5C6976A7F1179655A4B02F577861E ;;
            centosstream:9|centosstream:10) key_fingerprint=99DB70FAE1D7CE227FB6488205B555B38483C65D ;;
            oraclelinux:8) key_fingerprint=76FD3DB13AB67410B89DB10E82562EA9AD986DA3 ;;
            oraclelinux:9|oraclelinux:10) key_fingerprint=3E6D826D3FBAB389C2F38E34BC4D06A08D8B756F ;;
            almalinux:8) key_fingerprint=BC5EDDCADF502C077F1582882AE81E8ACED7258B ;;
            almalinux:9) key_fingerprint=BF18AC2876178908D6E71267D36CB86CB86B3716 ;;
            almalinux:10) key_fingerprint=EE6DB7B98F5BF5EDD9DA0DE5DEE5C11CC2A1E572 ;;
            rocky:8) key_fingerprint=7051C470A929F454CEBE37B715AF5DAC6D745A60 ;;
            rocky:9) key_fingerprint=21CB256AE16FC54C6E652949702D426D350D275D ;;
            rocky:10) key_fingerprint=FC226859C0860BF0DDB95B085B106C736FEDFC85 ;;
        esac
        # AlmaLinux 8 may bundle a retired primary key. Only allow the pinned primaries.
        primary_keys=$(gpg --quiet --batch --show-keys --with-colons "$key_file" |
            awk -F: '$1=="pub"{primary=1} $1=="fpr" && primary {print toupper($10); primary=0}')
        found=false
        for fingerprint in $primary_keys; do
            if [[ $fingerprint == "$key_fingerprint" ]]; then
                found=true
            elif [[ $family == oraclelinux && $version != 8 && $fingerprint == 982231759C7467065D0CE9B2A7DD07088B4EFBE6 ]]; then
                # Second Oracle Linux 9/10 distribution primary.
                found=true
            elif [[ "$family:$version:$fingerprint" != almalinux:8:5E9B8F5617B5066CE92057C3488FCF7C3ABB34F8 ]]; then
                fail 'Unexpected distribution signing key'
            fi
        done
        $found || fail 'Missing distribution signing key'
        rpmkeys --import "$key_file" || fail 'Distribution signing key import failed'
        for rpm in "$repo"/*.rpm; do
            [[ -f "$rpm" ]] || fail 'Offline RPM package missing'
            rpmkeys --checksig "$rpm" >/dev/null || fail "RPM signature invalid: $(basename "$rpm")"
        done
        repo_options=()
        # EL8 Python 3.9 RPMs are modular; this signed offline repo has no module stream metadata.
        if [[ $version == 8 ]]; then repo_options+=(--setopt=ablestack-tools.module_hotfixes=1); fi
        dnf --disablerepo='*' --repofrompath=ablestack-tools,"file://$repo" \
            --enablerepo=ablestack-tools --setopt=install_weak_deps=False \
            --setopt=ablestack-tools.gpgcheck=1 \
            --setopt=ablestack-tools.gpgkey="file://$key_file" "${repo_options[@]}" \
            install -y "${packages[@]}" || fail 'Offline RPM installation failed'
    fi
else
    dpkg-query -W -f='${Status}' qemu-guest-agent 2>/dev/null | grep -q 'install ok installed' || need_qga=true
    packages=()
    command -v chronyd >/dev/null || packages+=(chrony)
    if [[ $need_qga == true ]]; then packages+=(qemu-guest-agent); fi
    python_ready || packages+=(python3)
    if (( ${#packages[@]} )); then
        [[ -f "$repo/Packages.gz" ]] || fail 'Offline DEB repository metadata missing'
        lists=$(mktemp -d /tmp/ablestack-apt-lists.XXXXXX)
        trap 'rm -rf "$lists"' EXIT
        mkdir -p "$lists/partial"
        chmod 755 "$lists"
        sources=$(mktemp /tmp/ablestack-apt-sources.XXXXXX)
        trap 'rm -rf "$lists"; rm -f "$sources"' EXIT
        printf 'deb [trusted=yes] file:%s ./\n' "$repo" > "$sources"
        chmod 644 "$sources"
        apt_options=(-o "Dir::Etc::sourcelist=$sources" -o 'Dir::Etc::sourceparts=-'
                     -o "Dir::State::lists=$lists" -o 'Acquire::Languages=none')
        apt-get "${apt_options[@]}" update -qq || fail 'Offline DEB index failed'
        apt-get "${apt_options[@]}" install --no-install-recommends -y "${packages[@]}" \
            || fail 'Offline DEB installation failed'
    fi
fi

python_ready || fail 'Python 3.8+ unavailable after installation'
command -v qemu-ga >/dev/null || [[ -x /usr/sbin/qemu-ga ]] || fail 'QGA binary missing after installation'
qga_unit_state=$(systemctl is-enabled qemu-guest-agent 2>/dev/null || true)
case $qga_unit_state in
    enabled|static|indirect) ;;
    *) systemctl enable qemu-guest-agent || fail "QGA service enablement failed" ;;
esac
systemctl start qemu-guest-agent || fail "QGA service failed to start"
systemctl is-active --quiet qemu-guest-agent || fail 'QGA service is not running'
if $golden; then
    /usr/bin/python3 -I "$here/golden/configure.py" "$ID" "$VERSION_ID"
    if [[ $family == sles ]]; then
        # SLES 15 presets disable every cloud-init stage. SLES 16 also
        # provides static units that are pulled in by the generator.
        for unit in cloud-init-local cloud-init cloud-config cloud-final; do
            case $(systemctl is-enabled "$unit.service" 2>/dev/null || :) in
                enabled|static|indirect) ;;
                disabled) systemctl enable "$unit.service" || fail "Cannot enable $unit" ;;
                *) fail "Check unavailable or masked $unit.service" ;;
            esac
        done
    fi
fi
bash "$here/host-clock.sh" enable-step || fail "Mandatory KVM host clock setup failed"
exec bash "$here/process-management/install-linux.sh"
