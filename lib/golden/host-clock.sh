#!/bin/bash
# Dedicated KVM clock mode. Golden image policy permits stepping in both directions.
set -euo pipefail
die(){ echo "host-clock: $*" >&2; exit 1; }
[[ $EUID == 0 ]] || die 'run as root'
conf=/etc/chrony.conf
unit=chronyd.service
if [[ -d /etc/chrony && -f /etc/chrony/chrony.conf ]];then
    conf=/etc/chrony/chrony.conf
    unit=chrony.service
fi
dir=/var/lib/ablestack-host-clock
helper=/usr/local/sbin/ablestack-host-clock
drop=/etc/systemd/system/$unit.d/80-ablestack-clock.conf
probe(){
    modprobe ptp_kvm || die "install the matching ptp_kvm kernel module for $(uname -r)"
    for retry in {1..50};do
        for clock in /sys/class/ptp/ptp*/clock_name;do
            [[ -r $clock ]] || continue
            [[ $(cat "$clock") == 'KVM virtual PTP'* ]] || continue
            node=/dev/$(basename "$(dirname "$clock")")
            if [[ -c $node ]];then
                ln -sfn "$node" /dev/ablestack-kvm-clock
                return
            fi
        done
        sleep .1
    done
    die 'KVM PHC unavailable'
}
restore(){
    [[ -f $dir/original ]] || die 'missing saved configuration'
    if [[ -f $dir/vendor-default ]];then
        rm -f "$conf"
    else
        cp -p "$dir/original" "$conf"
    fi
    rm -f "$drop" /dev/ablestack-kvm-clock
    systemctl daemon-reload
    if [[ -f $dir/inactive ]];then systemctl stop "$unit";else systemctl restart "$unit";fi
    if [[ -f $dir/disabled ]];then systemctl disable "$unit";fi
    rm -f "$dir"/{inactive,disabled,original,vendor-default} "$helper"
}
case ${1:-} in
    probe) probe; exit;;
    status) chronyc sources -n; chronyc tracking;exit;;
    restore) restore;exit;;
    enable-step)
        # On first boot agetty can revoke tty1 while chronyc writes progress.
        # Verification and rollback must not depend on a console descriptor.
        exec 3>&1
        umask 077
        log=$(mktemp /var/log/ablestack-clock.XXXXXXXX)
        exec </dev/null >>"$log" 2>&1
        trap 'rc=$?; if (( rc )); then echo "host-clock failed, see $log" >&3 || :; else echo "host-clock ready, see $log" >&3 || :; fi' EXIT
        umask 022
        ;;
    *) die 'use enable-step (allows backward steps), status or restore';;
esac
# SLES 16 reads the vendor file only while the local override is absent.
source_conf=$conf
if [[ $conf == /etc/chrony.conf && ! -e $conf && ! -L $conf ]] &&
   grep -Eq '^ID="?sles"?$' /etc/os-release;then
    source_conf=/usr/etc/chrony.conf
fi
[[ -f $source_conf && ! -L $source_conf ]] || die 'install chrony first and check configuration'
for svc in systemd-timesyncd ntpd ntp ntpsec;do
    if systemctl is-active -q "$svc";then die "stop conflicting service $svc first";fi
done
probe
install -d -m 0700 "$dir"
if [[ -f $dir/original ]];then
    grep -Fxq '# ABLESTACK KVM clock' "$conf" || die 'configuration modified'
else
    systemctl is-active -q "$unit" || touch "$dir/inactive"
    systemctl is-enabled -q "$unit" || touch "$dir/disabled"
    cp -p "$source_conf" "$dir/original"
    if [[ $source_conf != "$conf" ]];then touch "$dir/vendor-default";fi
fi
trap 'trap - ERR; restore; exit 1' ERR
if [[ ! $0 -ef $helper ]];then install -m 0755 "$0" "$helper";fi
install -d "$(dirname "$drop")"
printf '[Service]\nExecStartPre=+%s probe\n' "$helper" >"$drop"
cat >"$conf" <<'CONF'
# ABLESTACK KVM clock
refclock PHC /dev/ablestack-kvm-clock poll 1 dpoll -2 refid KVM prefer
makestep 0.1 -1
port 0
CONF
if command -v restorecon >/dev/null;then restorecon "$helper" "$conf" "$drop";fi
chronyd -p -f "$conf" >/dev/null
systemctl daemon-reload
systemctl enable "$unit"
systemctl restart "$unit"
chronyc -n waitsync 40 0.01 0 1
chronyc -n sources | grep -E '^#[*] +KVM '
