<!--
Copyright 2026 ABLECLOUD

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
-->

# Planned FT operation contract

Cloud coordinates the operation and sends requests through the KVM agent on the
registered source. FTCTL records the intent and returns source-side evidence.
The target promotion path still validates the peer, replica identity, readiness,
and matching protection generation.

## Request

Use `ablestack_vm_ftctl incident-plan-<operation> --vm <domain>
--promotion-request <file> --json`. The request file follows the existing
root-owned FT incident request rules. It contains `operation_id`, `operation`,
`generation`, `source_vm_uuid`, `source_host_uuid`, `target_vm_uuid` and
`target_host_uuid`. The operation kind is `stop`, `switchover`, `maintenance`
or `relocate`. Supply the same identity on retries. The response carries
`version`, `generation`, `plan`, and, when applicable, promotion `fence`
evidence.

| Command | Source effect |
|---|---|
| `incident-plan-begin` | Records intent for a verified, unfenced COLO source. Repeats return the retained result. |
| `incident-plan-status` | Returns the phase and available evidence. |
| `incident-plan-fence` | Fences a verified, stopped source during a planned switchover. |
| `incident-plan-abort` | Ends unfenced intent and preserves any separately confirmed fence. |
| `incident-plan-complete` | Records completion once the required source evidence exists. |

The libvirt release hook records an expected stop for the matching domain.
A start observed before the fence invalidates that evidence. An expired or
previous-boot intent can be inspected or aborted. A real crash remains eligible
for the normal crash-fencing path. A planned fence produces
`planned_stop_fenced` for Cloud's explicit switchover path and retains the
existing cutback requirement.
