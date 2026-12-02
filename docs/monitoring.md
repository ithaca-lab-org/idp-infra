# Monitoring (Prometheus and Grafana)

Design and decisions: [ADR 0013](adr/0013-observability-prometheus-grafana.md). Phase 1 installs the stack; nothing scrapes tenant workloads yet.

## What runs

Argo CD apps in idp-gitops (wave 15 and 16): `kube-prometheus-stack` (Prometheus, Grafana, kube-state-metrics, node-exporter; Alertmanager off; 6 h retention; no disk, so history is lost on `make down`), `monitoring-config` (default-deny ingress NetworkPolicies) and `monitoring-admin-access` (Tailscale Ingress `grafana-admin`). Prometheus is never exposed. Grafana is reachable only over Tailscale.

## Open Grafana

1. The Secret `monitoring/grafana-admin` is created by `scripts/bootstrap-secrets.sh` (part of `make up`) from Secret Manager `grafana-admin-password`, generated at random on the first run.
2. Read the password without printing it into a log: `gcloud secrets versions access latest --secret=grafana-admin-password --project=<project>`. The user is `admin`.
3. From a device on the tailnet open `https://grafana-admin.<tailnet>.ts.net` (the tailnet name is in the Secret Manager secret `tailnet-domain`). The Ingress needs MagicDNS and HTTPS certificates enabled and the `tag:k8s` ACL grant, as for the other admin UIs (`docs/tailscale.md`).

## Check it

`scripts/verify.sh` step 9 asks Prometheus for its active targets through `kubectl port-forward` to the Prometheus pod (the image is distroless, so no `exec`; port-forward does not use the pod network, so the default-deny policy does not block it; local port 19090, override with `PROM_PF_PORT`) and fails if fewer than 5 are up or any is down. By hand: `kubectl -n monitoring get pods`.

## Measure before tuning (ADR 0013, decision 6)

At the next `make up`, record `kubectl top nodes` before and after the stack, and `kubectl -n monitoring top pods`; adjust the requests and limits in idp-gitops `platform/kube-prometheus-stack/values.yaml`.

## Known limits of phase 1

- The Prometheus Operator admission webhook is off (rule validation happens at reconcile time).
- No platform or tenant monitors yet: ServiceMonitors and PodMonitors are only selected when they carry the release label `release: kube-prometheus-stack`.
- No alerts: Alertmanager is off and the default rules only feed the dashboards.
