set -e
source lib/ftctl/profile.sh
FTCTL_FENCING_SSH_USER=root
FTCTL_PROFILE_DIR=$(mktemp -d "/tmp/ft-checkpoint.XXXXXX")
FTCTL_DEFAULT_PRIMARY_URI=qemu:///system
FTCTL_DEFAULT_PEER_URI=qemu+ssh://peer/system
FTCTL_TRANSIENT_NET_GRACE_SEC=30
FTCTL_DEFAULT_PEER_SSH_PORT=22
FTCTL_DEFAULT_PEER_SSH_USER=root
ftctl_ensure_dir(){ test -d "$1"; }
ftctl_log_event(){ :; }
vm=checkpoint-check
export FTCTL_CHECKPOINT_DIR="$FTCTL_PROFILE_DIR/policy"
mkdir "$FTCTL_CHECKPOINT_DIR"
trap 'rm -f "$FTCTL_PROFILE_DIR/$vm.conf" "$FTCTL_CHECKPOINT_DIR/$vm.ms";rmdir "$FTCTL_CHECKPOINT_DIR" "$FTCTL_PROFILE_DIR"' EXIT
args=("$vm" ft qemu+ssh://peer/system default auto remote-nbd cloud-managed ready secondary-local peer-vm manual-block rbd 192.0.2.2:10809 192.0.2.2:9400 tcp:192.0.2.2:10809 tcp:192.0.2.2:9400)
ftctl_profile_write_vm "${args[@]}"
ftctl_profile_load_vm "$vm"
test "$FTCTL_PROFILE_XCOLO_CHECKPOINT_DELAY" = 2000
rm "$FTCTL_PROFILE_DIR/$vm.conf"
echo 200 >"$FTCTL_CHECKPOINT_DIR/$vm.ms"
ftctl_profile_write_vm "${args[@]}"
ftctl_profile_load_vm "$vm"
test "$FTCTL_PROFILE_XCOLO_CHECKPOINT_DELAY" = 200
while (( ${#args[@]} < 32 ));do args+=("");done
ftctl_profile_write_vm "${args[@]}" 100
ftctl_profile_write_vm "${args[@]}"
ftctl_profile_load_vm "$vm"
test "$FTCTL_PROFILE_XCOLO_CHECKPOINT_DELAY" = 100
for bad in 0 -1 08 abc 60001 18446744073709551617;do
  if ftctl_profile_write_vm "${args[@]}" "$bad";then exit 1;fi
done
ftctl_profile_load_vm "$vm"
test "$FTCTL_PROFILE_XCOLO_CHECKPOINT_DELAY" = 100
rm "$FTCTL_PROFILE_DIR/$vm.conf"
ftctl_profile_write_vm "${args[@]}"
ftctl_profile_load_vm "$vm"
test "$FTCTL_PROFILE_XCOLO_CHECKPOINT_DELAY" = 200
