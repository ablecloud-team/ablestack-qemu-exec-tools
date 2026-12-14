# VM별 복구 정책과 Kubernetes 워커 관측

[정책 이슈 #168](https://github.com/ablecloud-team/ablestack-qemu-exec-tools/issues/168)과 [워커 이슈 #169](https://github.com/ablecloud-team/ablestack-qemu-exec-tools/issues/169)의 호스트 적용 절차다. 정책은 자동 조치를 허용할 수 있는 범위만 지정한다. 실제 조치는 작업 잠금, 관리자 일시정지, FT 보호, 동일 실행 세대, 공통 장애, 독립적인 생존 신호와 최종 재검증을 모두 통과해야 한다.

## 적용 순서

1. 기본 모드는 `observe`다. VM 정책을 받지 못했거나 파싱, 소유권, 실행 세대 또는 유효기간 확인에 실패하면 `policy_reason`을 확인하고 수동으로 점검한다.
2. 호스트 부팅 ID, VM UUID, QEMU PID와 프로세스 시작 틱을 현재 실행 세대에 연결한 VM 기록을 준비한다. 서비스 오퍼링 기본 정책을 적용하려면 운영자 또는 Mold가 검증한 오퍼링 UUID를 이 기록에 넣는다.
3. 오퍼링 모드가 허용하는 범위에서 VM 예외를 지정한다. 허용 범위는 `observe`(관측), `manual`(운영자 확인), `auto`(자동 복구 후보) 순으로 커진다. VM이 오퍼링보다 넓은 범위를 요청하거나 유형이 다르면 관측 전용으로 보류한다. 둘 중 먼저 만료되는 정책을 기준으로 한다.
4. `HANGCTL_AUTO_RECOVERY_ENABLED=1`로 명시적으로 활성화한 호스트에서만 `auto`가 가능하다. `HANGCTL_DRY_RUN=1` 또는 CLI `--dry-run`이 지정되면 요청 모드와 별도로 실제 적용 모드는 `observe`다.
5. 유형은 `standard`, `idle`, `large`, `worker` 중 하나다. 확인 시간은 전역 `HANGCTL_CONFIRM_WINDOW_SEC`(기본 120초)와 오퍼링·VM의 `window_sec` 중 가장 긴 값이다. `large`는 최소 300초다. 대형 워커에는 `worker`와 `window_sec: 300`을 함께 지정한다.

## 정책 조회, 적용 및 원복

기본 경로는 `/etc/ablestack/hangctl-policies`다. `HANGCTL_POLICY_DIR`로 변경할 수 있다. 운영 환경에서는 root가 소유한 전용 디렉터리(0700)와 일반 파일(0600)을 사용한다. 임시 후보 파일도 전용 디렉터리에 두며 심볼릭 링크, 하드 링크와 중복 JSON 키는 허용되지 않는다. 정책 파일 하나의 크기는 16 KiB 이하다.

다음 예는 설치된 호스트의 Bash에서 현재 실행 세대를 확인하고 해당 VM을 관측 전용으로 등록한다. `version`은 운영자가 부여한 개정 문자열이고 `expires_at`은 Unix epoch 초다.

```bash
set -euo pipefail
umask 077
lib=/usr/local/lib/ablestack-qemu-exec-tools/hangctl
for name in common config logging libvirt_wrap actions policy worker; do
  source "$lib/$name.sh"
done
hangctl_config_load_effective /etc/ablestack/ablestack-vm-hangctl.conf "" ""
dir=${HANGCTL_POLICY_DIR:-/etc/ablestack/hangctl-policies}
install -d -m 0700 "$dir"
vm=example-worker
identity=$(hangctl_qemu_identity "$vm")
uuid=${identity%%:*}
boot=$(cat /proc/sys/kernel/random/boot_id)
expiry=$(($(date +%s)+3600))
candidate=$(mktemp "$dir/.policy.XXXXXXXX")
trap 'rm -f "$candidate"' EXIT
jq -n --arg id "$identity" --arg uuid "$uuid" --arg boot "$boot" --argjson end "$expiry" \
  '{version:"review-1",vm_uuid:$uuid,identity:$id,host_boot_id:$boot,
    expires_at:$end,type:"large",mode:"observe"}' > "$candidate"
hangctl_publish_policy "$vm" "$identity" "$candidate"
hangctl_policy_status "$vm"
```

서비스 오퍼링 공통 정책을 먼저 배포하려면 다음 예의 UUID를 실제 오퍼링 ID로 교체한다. 위에서 정의한 변수와 함수를 사용한다.

```bash
offering=11111111-1111-1111-1111-111111111111
jq -n --arg id "$offering" --argjson end "$expiry" \
  '{version:"review-2",offering_uuid:$id,expires_at:$end,
    type:"large",mode:"manual",window_sec:300}' > "$candidate"
hangctl_publish_offering_policy "$offering" "$candidate"
jq -n --arg id "$identity" --arg uuid "$uuid" --arg boot "$boot" \
  --arg offer "$offering" --argjson end "$expiry" \
  '{version:"review-3",vm_uuid:$uuid,identity:$id,host_boot_id:$boot,
    expires_at:$end,offering_uuid:$offer}' > "$candidate"
hangctl_publish_policy "$vm" "$identity" "$candidate"
hangctl_policy_status "$vm"
```

각 함수는 후보를 검증한 후 동일 디렉터리의 임시 파일을 원자적으로 교체한다. 오퍼링은 `offering-<uuid>.json`, VM은 `vm-<uuid>.json`에 저장된다. 오류가 있는 후보를 거부하면 기존에 게시한 정책은 유지된다. 자동 조치를 해제하려면 유효한 새 개정에 `mode`를 `observe`로 지정해 다시 게시한다. 특정 VM만 원복할 때는 VM 예외만 바꾼다. 같은 오퍼링으로 묶은 유형을 일괄 원복할 때는 오퍼링 정책을 바꾼다. 기존 예외가 상위 정책과 충돌하면 `offering_conflict`로 보류된다.

조회 결과에서 `requested_mode`, `effective_mode`, `policy_reason`, `window_sec`, `policy_version`을 확인한다. 버전 해시에는 실행 세대, 호스트 정책과 모의 실행 여부, 참조한 파일의 개정 및 교체 정보가 포함된다. 같은 내용을 다시 게시해도 이전 승인과 버전이 달라진다. 이주 및 QEMU 재기동 뒤에는 새 실행 세대를 검증하고 새 기록을 발행한다.

## 워커 바인딩과 공급자

워커 정책에는 다음 필드를 추가한다. `cluster_uid`는 해당 클러스터의 `kube-system` 네임스페이스 UID다. 공동 운영자가 Node의 `status.nodeInfo.systemUUID`와 VM UUID 일치 여부를 확인한 후 실제 UID와 이름을 사용한다.

```json
{
  "type": "worker",
  "window_sec": 300,
  "worker": {
    "cluster_uid": "22222222-2222-2222-2222-222222222222",
    "node_uid": "33333333-3333-3333-3333-333333333333",
    "node_name": "worker-06"
  }
}
```

`hangctl_publish_worker`는 호스트에서 검사 루프와 분리해 실행한다. 운영자가 보호된 kubeconfig와 명시적인 컨텍스트를 제공한다. 읽기 권한은 `kube-system` 네임스페이스 1개, 대상 Node 1개, `kube-node-lease` 네임스페이스의 대상 이름 Lease 1개에 대한 `get`만 필요하다. 구성 파일이나 이벤트에 클러스터 인증정보를 추가하지 않는다. [Kubernetes Node Lease](https://kubernetes.io/docs/concepts/architecture/leases/#node-heartbeats)

```bash
install -d -m 0700 "${HANGCTL_WORKER_DIR:-/run/ablestack-vm-hangctl/workers}"
identity=$(hangctl_qemu_identity "$vm")
hangctl_publish_worker "$vm" "$identity" verified-context
```

관측 공급자는 한 호스트의 동일한 정책과 모의 실행 설정을 사용한다. 정책 버전과 실행 세대를 다시 확인하며 공급자 요청 간격은 `HANGCTL_WORKER_MAX_AGE_SEC`(기본 30초)보다 짧도록 한다. 집중 검사 중에는 검사 주기보다 자주 새 관측을 발행한다. 한 VM에 동시에 여러 공급자를 실행하지 않는다. 유효한 새 표본이 없는 경우에는 확인 횟수가 증가하지 않는다.

외부 공급자는 같은 호스트에서 `HANGCTL_WORKER_DIR/<vm_uuid>.json`을 0600 임시 파일로 쓴 뒤 원자적으로 교체한다. 다른 시스템의 단조 증가 시각은 재사용할 수 없다. 원본 Node, Lease, 토큰과 API 오류 본문은 저장하지 않는다.

| 필드 | 형식과 검증 |
| --- | --- |
| `vm_uuid`, `host_boot_id`, `identity`, `policy_version` | 현재 적용 정책의 VM UUID, 호스트 부팅 ID, UUID:PID:시작틱, 조회 결과의 SHA-256 해시 |
| `cluster_uid`, `node_uid`, `node_name` | 정책 바인딩과 정확히 일치해야 한다. Node 재등록 시 다시 검증한다. |
| `observed_ms` | API 조회를 시작한 호스트의 `CLOCK_MONOTONIC` 밀리초 |
| `status` | `ok`, `drain`, `maintenance`, `access_denied`, `network_unavailable`, `api_timeout`, `api_unavailable`, `not_found`, `identity_changed`, `invalid_response` |
| `lease_uid`, `renewal`, `duration_sec` | 정상 조회 시 Lease UID, `spec.renewTime`의 UTC 시각, `spec.leaseDurationSeconds` 정수. 이름, 네임스페이스, holderIdentity와 소유 Node의 UID를 확인한다. |
| `ready`, `ready_transition` | 정상 조회 시 Ready 조건의 `True`, `False`, `Unknown`과 `lastTransitionTime` UTC 시각 |

일반 VM에는 `UNSUPPORTED`를 반환한다. 워커는 검증된 Lease 갱신이 있으면 `PROGRESS`, cordon·drain 및 명시적인 점검 중에는 `PROTECTED`로 분류한다. API 오류, 신원 불일치, 오래된 관측, 시계 역행, Lease 교체와 최초 표본은 `UNKNOWN`으로 보류한다. 일반 검사에서 같은 표본을 다시 읽으면 `UNKNOWN`을 반환하고 기존 시간 기준은 유지한다. 이미 정지를 확정한 사건의 조치 직전 검사에 한해 아직 유효한 동일 `STALE` 표본의 바인딩과 내용을 다시 대조한다. 이 검사는 확인 횟수를 늘리지 않으며, 갱신·만료·drain을 발견하면 조치를 취소한다.

`STALE`은 실제 갱신을 먼저 관측한 뒤 연속된 새 표본에서 동일한 Lease 갱신 중단이 확인 시간과 Lease 기간 모두를 넘었을 때만 산출한다. 게스트 절대시각과 호스트 시각을 빼지 않는다. 이 신호 하나로 종료를 승인할 수 없다. 워커의 정지 근거와 기존 QGA 신호는 서로 독립된 정지 표로 중복 계산하지 않는다.
