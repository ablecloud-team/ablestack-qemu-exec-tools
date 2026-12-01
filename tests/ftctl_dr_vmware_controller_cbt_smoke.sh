#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
source "${ROOT}/lib/ftctl/dr_vmware.sh"

ftctl_ensure_dir() { mkdir -p "$1"; }
ftctl_dr_runtime_profile_value() { printf '%s\n' 'VMWARE'; }
ftctl_dr_runtime_profile_bool_default() { [[ "$3" == true ]]; }
ftctl_dr_runtime_credential_path() { return 0; }
ftctl_now_iso8601() { printf '2026-12-01T00:00:00Z\n'; }

export FTCTL_DR_VMWARE_GOVC_BIN="$TMP/govc"
cat > "$FTCTL_DR_VMWARE_GOVC_BIN" <<'GOVC'
#!/usr/bin/env bash
set -euo pipefail
case "$1" in
    about) ;;
    vm.info)
      cat <<'INFO'
{"VirtualMachines":[{"Config":{"ChangeTrackingEnabled":true,
 "ExtraConfig":[{"Key":"ide0:0.ctkEnabled","Value":"true"},
                {"Key":"sata0:1.ctkEnabled","Value":"true"},
                {"Key":"scsi0:0.ctkEnabled","Value":"true"}],
 "Hardware":{"Device":[
     {"Key":200,"BusNumber":0,"DeviceInfo":{"Label":"IDE 0"}},
     {"Key":1500,"BusNumber":0,"DeviceInfo":{"Label":"SATA controller 0"}},
     {"Key":1000,"BusNumber":0,"DeviceInfo":{"Label":"SCSI controller 0"}},
     {"Key":3000,"ControllerKey":200,"UnitNumber":0,"Backing":{"FileName":"ide.vmdk"}},
     {"Key":16001,"ControllerKey":1500,"UnitNumber":1,"Backing":{"FileName":"sata.vmdk"}},
     {"Key":2000,"ControllerKey":1000,"UnitNumber":0,"Backing":{"FileName":"scsi.vmdk"}}
 ]}}}]}
INFO
      ;;
    *) printf 'Unexpected govc action %s\n' "$1" >&2; exit 1 ;;
esac
GOVC
chmod +x "$FTCTL_DR_VMWARE_GOVC_BIN"
cat > "$TMP/profile.json" <<'JSON'
{"source":{"provider":"VMWARE","externalRef":"vm-101"},
 "credentials":{"source":{"endpoint":"https://vcenter.example","principal":"test",
 "auth":{"password":"synthetic"}}}}
JSON
cat > "$TMP/disk-map.json" <<'JSON'
{"disks":[
    {"sourceDiskKey":"3000","sourceDiskRef":"ide.vmdk"},
    {"sourceDiskKey":"16001","sourceDiskRef":"sata.vmdk","cbtDiskId":"scsi0:1"},
    {"sourceDiskKey":"2000","sourceDiskRef":"scsi.vmdk","cbtDiskId":"scsi0:0"}
]}
JSON

ftctl_dr_vmware_ensure_cbt_enabled test-plan test-run "$TMP/profile.json" "$TMP/disk-map.json" "$TMP/ctk.json"
jq -e '.lifecycleState == "CONFIGURED_PENDING_ACTIVATION"
       and .unresolvedDisks == []
       and [.disks[].cbtDiskId] == ["ide0:0","sata0:1","scsi0:0"]' "$TMP/ctk.json" >/dev/null
printf 'FTCTL VMware mixed-controller CBT preflight passed\n'
