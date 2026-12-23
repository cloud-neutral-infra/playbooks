# APISIX Legacy Surface Inventory & Migration Plan

Updated: `2026-12-23` (Wave 5 Track 5 audit)

## Status Summary

All remaining APISIX references in `cloud-neutral-infra/playbooks` are **wired into active playbooks or supporting roles**. No zero-caller APISIX files were deleted in this pass.

`shipyard-kit/accounts` already removed its `apisix_url` / `ApisixURL` / `tokenConfigured.apisix` contract fields in migration `2026122301`. Remaining playbook-side surfaces must follow **Expand-and-Contract** once live runtime ownership is cut over.

## Already Retired

- `xconnect-apisix.service` and `xconnect-apisix-config.service` (`deploy_apisix_pg_gateway.yml` / `roles/vhosts/apisix_pg_gateway`) — documented in [edge-service-consolidation.md](edge-service-consolidation.md).

## Active Runtime References

| Surface | Files | Current Caller / Role | Replacement Target | Retirement Prerequisite |
| --- | --- | --- | --- | --- |
| Core `apisix_service` stack | `deploy_apisix.yml`, `deploy_apisix_svc.plus.yaml`, `roles/vhosts/apisix_service/`, `deploy_svc_plus_core_services_stack.yml` (L104–213) | Default `stack_services` includes `apisix`; imports `deploy_apisix.yml` | `cloud-neutral-infra/fluxgate` / Caddy edge | Confirm zero hosts run `/opt/svc-ai-gateway`, remove `apisix` from `stack_services` default and callers, then delete role + playbooks. |
| AI Aggregator v1 APISIX adapter | `deploy_ai_aggregator.yaml`, `deploy_ai_aggregator_v1.yml`, `deploy-ai-aggregator-v1.yml`, `roles/vhosts/ai_aggregator_v1/tasks/apisix*.yml`, `templates/apisix.service.j2`, `files/run_handoff.py`, `files/model-allowlist-stage.py`, `defaults/main.yml` | `ai_aggregator_gateway_adapter` defaults to `apisix`; `ai_aggregator_v1` routes to `apisix.yml` when `adapter == 'apisix'` | `direct-new-api` or `caddy-ingress` / `k3s-ingress` | Flip GitOps manifests away from `spec.gateway.adapter: apisix`, switch role default away from `apisix`, validate homelab/prod cutover, then remove adapter tasks/templates. |
| AI Gateway / Homelab playbooks | `deploy_ai_aggregator_homelab_models.yml`, `deploy_ai_gateway_unified.yml`, `deploy_ai_gateway_direct_new_api.yml` | Directly manage `ai-aggregator-apisix.service`, `/run/ai-aggregator/apisix/apisix.yaml`, and `/opt/ai-aggregator/apisix-3.16.0/conf/config.yaml` | Direct New API + Caddy / Fluxgate | Migrate homelab AI Aggregator host off `ai-aggregator-apisix.service` and confirm rollback window closed. |
| Console service runtime env | `roles/vhosts/console_service/defaults/main.yml` (L62), `roles/vhosts/console_service/templates/env.runtime.j2` (L32) | Exports `APISIX_AI_GATEWAY_URL` | `AI_GATEWAY_URL` / Fluxgate endpoint | Remove `APISIX_AI_GATEWAY_URL` consumer in Console app first (Expand), then remove env var from Ansible template (Contract). |
| Vector observability targets | `roles/vhosts/vector-agent/defaults/main.yml` (L100–108), `docs/ai-aggregator-observability.md`, `roles/docker/observability-server/files/ai-aggregator-overview.json` | Defines optional `vector_ai_aggregator_metrics_targets` (`127.0.0.1:9091/apisix/prometheus/metrics`) and TCP probe (`127.0.0.1:9080`) | Fluxgate / New API / LiteLLM metrics | Remove only after AI Aggregator APISIX runtime is decommissioned. |
| Flagger loadtester helper | `roles/k8s_helm/flagger-loadtester/files/setup.sh` (L28) | Hardcodes `ingressClassName: apisix` | `traefik` (cluster standard) | Verify whether script is still executed in any cluster bootstrap; migrate to `traefik` or retire script. |

## Do-Not-Touch Rule

Do not delete any active playbook, role, or env var template above until its target host/manifest migration is verified in live state and no callers remain in GitOps or CI workflows.
