#!/usr/bin/env bash
# Copyright 2026 ABLECLOUD. Apache-2.0.
# Run only on a GitHub Actions runner. Each directory is an offline guest repo.
set -euo pipefail
out=$(realpath -m "${1:?output directory required}")
command -v docker >/dev/null || { echo 'Docker is required on the Actions runner' >&2; exit 2; }
mkdir -p "$out"

for family in rocky almalinux oraclelinux centosstream fedora; do
    image=rockylinux/rockylinux
    if [[ $family == almalinux ]]; then image=almalinux; fi
    if [[ $family == oraclelinux ]]; then image=oraclelinux; fi
    majors=(8 9 10)
    if [[ $family == fedora ]]; then
        image=registry.fedoraproject.org/fedora
        majors=(44 45)
    fi
    for major in "${majors[@]}"; do
        tag=$major
        if [[ $family == centosstream ]]; then
            [[ $major != 8 ]] || continue
            image=quay.io/centos/centos
            tag=stream$major
        fi
        dest="$out/$family/$major"
        mkdir -p "$dest"
        packages=(qemu-guest-agent chrony policycoreutils policycoreutils-python-utils)
        if [[ $family == fedora ]]; then packages+=(wget2-wget firewalld); fi
        if [[ $major == 8 ]]; then packages+=(python39); else packages+=(python3); fi
        docker run --rm -v "$dest:/out" "$image:$tag" \
            bash -euo pipefail -c '
              if [[ -f /etc/fedora-release ]]; then
                  dnf -y install dnf5-plugins createrepo_c
              else
                  dnf -y install dnf-plugins-core createrepo_c
              fi
              dnf download --resolve --alldeps --destdir=/out "$@"
              ls /out/qemu-guest-agent-*.rpm >/dev/null
              createrepo_c /out
            ' bash "${packages[@]}"
    done
done

for spec in ubuntu:22.04 ubuntu:24.04 ubuntu:26.04 debian:12 debian:13; do
    family=${spec%%:*}
    version=${spec#*:}
    dest="$out/$family/$version"
    mkdir -p "$dest"
    docker run --rm -v "$dest:/out" "$spec" bash -euo pipefail -c '
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq
      apt-get install -y -qq --no-install-recommends dpkg-dev
      apt-get clean
      apt-get --download-only install -y --reinstall qemu-guest-agent chrony python3
      cp /var/cache/apt/archives/*.deb /out/
      ls /out/qemu-guest-agent_*.deb >/dev/null
      cd /out
      dpkg-scanpackages . /dev/null | gzip -9 > Packages.gz
    '
done

for family in rocky almalinux oraclelinux centosstream fedora ubuntu debian; do
    test -n "$(find "$out/$family" -type f \( -name '*.rpm' -o -name '*.deb' \) -print -quit)"
done
