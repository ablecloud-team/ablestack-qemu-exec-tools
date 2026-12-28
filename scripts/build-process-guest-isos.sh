#!/usr/bin/env bash
# Copyright 2026 ABLECLOUD. Apache-2.0.
set -euo pipefail
repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
packages=$(realpath "${1:?package root required}")
windows=$(realpath "${2:?Windows payload required}")
output=$(realpath -m "${3:?output directory required}")
version=${4:?artifact version required}
[[ $version =~ ^[A-Za-z0-9._-]+$ ]] || { echo 'Unsafe artifact version' >&2; exit 2; }
mkdir -p "$output"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

for family in rhel sles rocky almalinux oraclelinux centosstream fedora ubuntu debian; do
    root="$stage/$family"
    mkdir -p "$root/packages"
    case "$family" in
        rhel|sles) ;; # Use entitled repositories on the guest, never redistribute subscription content.
        *) cp -a "$packages/$family/." "$root/packages/" ;;
    esac
    bash "$repo/scripts/stage-process-repair.sh" "$root"
    install -m 0755 "$repo/scripts/install-guest-process-linux.sh" "$root/install-linux.sh"
    install -m 0755 "$repo/lib/golden/host-clock.sh" "$root/host-clock.sh"
    mkdir "$root/golden"
    install -m 0644 "$repo/lib/golden/"{configure.py,DataSourceCloudStack.py,lease.sh} "$root/golden/"
    printf '%s\n' "$family" > "$root/FAMILY"
    if [[ $family == rhel || $family == sles ]]; then
        printf 'ABLESTACK Tools for %s. Configure signed vendor repositories or preinstall dependencies. Run sudo bash install-linux.sh\n' "$family" > "$root/README.txt"
    else
        printf 'ABLESTACK Tools offline guest installer for %s. Run: sudo bash install-linux.sh\n' "$family" > "$root/README.txt"
    fi
    echo 'RHEL 8-10 / SLES 15 SP7 and 16.0-16.1 / Fedora 44-45 / CentOS Stream 9-10 / Oracle Linux 8-10 / AlmaLinux 8-10 / Rocky 10 / Ubuntu 26.04 / Debian 13 image builders only: sudo bash install-linux.sh --golden-image' >> "$root/README.txt"
    echo "Mandatory dedicated KVM PHC mode requires chrony and ptp_kvm. Allows backward clock steps. Run sudo bash host-clock.sh enable-step, status or restore." >> "$root/README.txt"
    (cd "$root" && find . -type f -print0 | sort -z | xargs -0 sha256sum) > "$stage/checksums-$family"
    mv "$stage/checksums-$family" "$root/SHA256SUMS"
    genisoimage -quiet -r -J -V "ABLESTACK-${family^^}" \
        -o "$output/ABLESTACK-Tools-$family-$version.iso" "$root"
done

test "$(tr -d '\r\n' < "$windows/SOURCE_COMMIT")" = "$(git -C "$repo" rev-parse HEAD)"
root="$stage/windows"
mkdir -p "$root/process-management"
cp -a "$windows/." "$root/process-management/"
install -m 0644 "$repo/windows/process-management/install-iso.ps1" "$root/install.ps1"
install -m 0644 "$repo/windows/process-management/install-iso.bat" "$root/install.bat"
printf 'windows\n' > "$root/FAMILY"
cat > "$root/README.txt" <<'EOF'
ABLESTACK Tools offline Windows installer
Run install.bat from the ISO. Approve the Windows administrator prompt.
The installer configures VirtIO drivers, QEMU Guest Agent, and ABLESTACK Process Tools.
VirtIO driver license and redistribution notice: process-management/virtio-win_license.txt
Exit code 3010 means installation completed and Windows must be restarted.
Installation and MSI logs are saved under C:\ProgramData\ABLESTACK-Tools.
EOF
for required in install.bat install.ps1 process-management/install.ps1 \
    process-management/virtio-win-gt-x64.msi \
    process-management/virtio-win_license.txt \
    process-management/qemu-ga-x86_64.msi \
    process-management/ABLESTACK-ProcessTools.msi; do
    test -s "$root/$required" || { echo "Windows installer payload missing: $required" >&2; exit 2; }
done
for variant in 2k19 2k22 2k25 w11; do
    for spec in NetKVM:netkvm vioserial:vioser Balloon:balloon; do
        component=${spec%%:*}
        stem=${spec#*:}
        for extension in inf cat sys; do
            test -s "$root/process-management/drivers/$component/$variant/amd64/$stem.$extension" || {
                echo "Signed Windows driver missing: $component/$variant/$stem.$extension" >&2
                exit 2
            }
        done
    done
done
(cd "$root" && find . -type f -print0 | sort -z | xargs -0 sha256sum) > "$stage/checksums-windows"
mv "$stage/checksums-windows" "$root/SHA256SUMS"
genisoimage -quiet -r -J -V ABLESTACK-WINDOWS \
    -o "$output/ABLESTACK-Tools-windows-$version.iso" "$root"

bash "$repo/freebsd/stage.sh" "$stage/freebsd"
genisoimage -quiet -r -J -V ABLESTACK-FREEBSD -o "$output/ABLESTACK-Tools-freebsd-$version.iso" "$stage/freebsd"
bash "$repo/openbsd/stage.sh" "$stage/openbsd"
bash "$repo/netbsd/stage.sh" "$stage/netbsd"
bash "$repo/omnios/stage.sh" "$stage/omnios"
bash "$repo/solaris/stage.sh" "$stage/solaris"
genisoimage -quiet -r -J -V ABLESTACK-OPENBSD -o "$output/ABLESTACK-Tools-openbsd-$version.iso" "$stage/openbsd"
genisoimage -quiet -r -J -V ABLESTACK-NETBSD -o "$output/ABLESTACK-Tools-netbsd-$version.iso" "$stage/netbsd"
genisoimage -quiet -r -J -V ABLESTACK-OMNIOS -o "$output/ABLESTACK-Tools-omnios-$version.iso" "$stage/omnios"
genisoimage -quiet -r -J -V ABLESTACK-SOLARIS -o "$output/ABLESTACK-Tools-solaris-$version.iso" "$stage/solaris"

for family in unixware openserver; do
    bash "$repo/xinuos/stage.sh" "$family" "$stage/$family"
    genisoimage -quiet -r -J -V "ABLESTACK-${family^^}" -o "$output/ABLESTACK-Tools-$family-$version.iso" "$stage/$family"
done

for iso in "$output"/*.iso; do
    isoinfo -i "$iso" -R -f | grep '/install-linux.sh\|/install.ps1\|/install-freebsd.sh\|/install-openbsd.sh\|/install-netbsd.sh\|/install-omnios.sh\|/install-solaris.sh\|/install-unixware.sh\|/install-openserver.sh' >/dev/null
done
