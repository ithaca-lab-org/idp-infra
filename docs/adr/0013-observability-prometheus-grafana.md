# 0013. Observability: Prometheus and Grafana for the platform and for every deployed app

- Status: DRAFT, proposed (nothing built; the open decisions below have a recommended answer each and must be confirmed before acceptance)
- Date: 2026-11-29

## Context

The platform has no metrics stack. `idp-gitops` has no monitoring app and no `ServiceMonitor` or `PodMonitor`; the design in `IDP_NOTES.md` (sections 3 "07: Visibility", 4 and phase 6) names `kube-prometheus-stack`, Alertmanager, an OTel Collector and OpenCost but none of it exists. Today a failure is found by reading pod events and logs by hand (for example the `CreateContainerConfigError` and `no healthy upstream` lessons of Order #04).

Constraints that shape the design:

- **Budget-first, one Spot e2-standard-4 pool** (a second node appears for Spinnaker). The node is already crowded (Istio, Keycloak, Vault, Mongo, Spinnaker, the portal). Memory use of the stack is not measured yet.
- **The cluster is rebuilt on every `make up`** (ADR 0004). Metrics history is lost on `make down`; this matches the rest of the demo (re-seeded data).
- **Istio ambient mesh.** ztunnel gives L4 metrics per workload identity; L7 request metrics need a waypoint proxy, except at the ingress gateway Envoy, which sees every request that enters through a tenant hostname.
- **Tenants are isolated.** Namespaces have a default-deny ingress NetworkPolicy and (Order #03) a default AuthorizationPolicy per workload. Prometheus has no multi-tenancy: anyone who can run PromQL can read every namespace.
- **Private by default.** Admin UIs are reached over Tailscale (ADR 0005); secrets live in Secret Manager, never in Git.

## Decision (proposed)

Install `kube-prometheus-stack` with Argo CD, scrape every platform component and every tenant workload automatically, and give tenants their metrics through the portal first.

### Stack

- Argo app `kube-prometheus-stack` in namespace `monitoring` (idp-gitops, sync wave 15, after Spinnaker so it does not delay the critical path of a build; Grafana's Tailscale Ingress is wave 16; CRDs applied first and with server-side apply because of the size of the Prometheus Operator CRDs).
- Components: Prometheus Operator, Prometheus, Grafana, kube-state-metrics, node-exporter. **Alertmanager off** in the first pass (see Q3).
- Trimmed for the node: retention about 6 hours, no persistent disk (or a small one if measured necessary), control-plane scrapers (etcd, scheduler, controller-manager) disabled because GKE does not expose them, explicit resource requests and limits.
- Prometheus is not exposed. Grafana is reached over Tailscale like the other admin UIs (an Ingress in a separate `*-admin-access` Argo app, as for Argo CD, Vault and Spinnaker). Its admin password is generated into Secret Manager and copied in by `bootstrap-secrets.sh`; never in Git or logs.
- `monitoring` gets a default-deny NetworkPolicy with explicit allows (Prometheus egress to scrape targets, Grafana to Prometheus, Tailscale proxy to Grafana).

### Platform self-monitoring

Monitors and dashboards for: idp-operator, portal-api, idp-delivery, idp-broker and the notifier (controller-runtime metrics: reconcile errors, duration, queue depth), plus custom portal metrics (orders by status, request errors); Argo CD, cert-manager (alert later on a Certificate with `Ready=False`, a known gap), istiod, ztunnel, the ingress gateway, Keycloak (metrics enabled), Vault (telemetry), and Spinnaker only if cheap. `verify.sh` gains a check that the expected Prometheus targets are up.

### Per-app scraping (golden path)

- **Contract:** an app exposes Prometheus metrics at `/metrics` on a container port named `metrics`. An app that does not still gets mesh-level metrics (below).
- **Automatic discovery:** the operator creates a `PodMonitor` for each workload when it creates the workload's identity (Order #03 `WorkloadIdentity`). Tenants do not write monitors themselves.
- **Admission policy** (same mechanism as `idp-tenant-services`): tenants cannot create `ServiceMonitor`, `PodMonitor` or `Probe` objects, or any such object must select only its own namespace. Platform monitors set `sampleLimit` and `labelLimit` on tenant targets so one app cannot exhaust Prometheus with cardinality.
- **Network:** the operator adds a tenant NetworkPolicy (like `idp-allow-kubelet-probes`) allowing the Prometheus pods to reach the `metrics` port only.
- **Mesh:** whether Prometheus joins the ambient mesh with an allowed SPIFFE identity, or the default AuthorizationPolicy gets a scrape exception, is decided by a spike (see Risks).

### Metrics with no app work

- **Ingress gateway L7:** `istio_requests_total` and request duration for every route give request rate, errors and latency (RED) for any app reached through its hostname.
- **ztunnel L4:** TCP connections and bytes per workload identity.
- In-mesh L7 between services needs a waypoint per namespace and is not part of the first pass.

### Tenant access and isolation

Prometheus cannot separate tenants, so tenants do not get raw Prometheus or an unrestricted Grafana.

- **First:** portal-embedded charts. `portal-api` runs the PromQL itself after `AuthorizeNamespace` and always injects the namespace matcher; the browser never reaches Prometheus. Portal pages read their own namespace only; non-members get 404 (like Workloads).
- **Platform admins:** Grafana over Tailscale with dashboards for the platform and a per-namespace dashboard template (`?var-namespace=...`).
- **Later, optional:** tenant Grafana with SSO from Keycloak and a label-enforcing proxy (for example `prom-label-proxy`) in front of Prometheus, one data source per tenant, folders per namespace. A spike must first confirm what Grafana viewers can do by default (Explore, query editing), because a viewer who can edit a panel's query can leave the namespace.

### Logs and traces (out of scope for the first pass)

GKE already ships container logs to Cloud Logging; the notes prefer it over Loki. Traces go to Cloud Trace through an OTel Collector. Both get their own ADR or an addendum.

## Open decisions (answer before acceptance)

Each has a recommended answer; none is decided.

1. **Tenant access.** Portal charts only first, or Grafana for tenants too? Recommended: portal charts first, tenant Grafana after a spike.
2. **History.** Is losing metrics on every `make down` acceptable? Recommended: yes (re-seeded demo, ADR 0004); remote write to a durable store is a later option.
3. **Alerts.** Alertmanager now or later? Recommended: later, together with the iTop decision (ADR 0012), because the planned receiver is an iTop incident.
4. **App contract.** Must apps expose `/metrics` on a port named `metrics`? Recommended: yes as the golden path, optional for apps (mesh metrics still work). Unchecked: whether the sample `orders` app exposes `/metrics` today.
5. **Order of work.** Decided by the user on 2026-11-29: observability first (phases 1 to 3 below), then the iTop and namespace-approval work (ADR 0012).
6. **Resource budget.** What memory and CPU may the stack use on the current node? Recommended: measure first with `kubectl top nodes` at the next `make up` before and after phase 1; set limits from the result.
7. **Persistence.** Small PD for Prometheus or `emptyDir`? Recommended: `emptyDir` (6 hour retention).

## Risks

- **The mesh and policies may block scraping.** Order #03 gives each workload a default AuthorizationPolicy and Prometheus is not in the ambient mesh. A scrape may be denied, as the kubelet probes were by default-deny (SNAT from 169.254.7.127). Needs a spike; this is networking and mesh work and gets an Opus review.
- **CRD ordering.** Anything that ships a `ServiceMonitor` (idp-operator chart, others) must sync after the CRDs.
- **Capacity.** The node may not fit the stack next to Spinnaker. A repo-deployed iTop (ADR 0012) adds more load, which is why this ADR goes first.
- **Cardinality and cost.** Tenant labels can explode series counts; the limits above are the guard.
- **Grafana exposure.** Grafana must never be reachable without Tailscale or SSO.

## Consequences

- Operators get dashboards and `verify.sh` can check target health instead of only Argo status.
- The operator gains a `PodMonitor` child and one more NetworkPolicy, and an admission policy is added; a new `monitoring` namespace and Argo apps are added.
- Tenants see their own metrics in the portal only, through server-side enforced queries.
- Metrics are not durable across rebuilds.

## Alternatives considered

- **Google Managed Prometheus and Cloud Monitoring.** Durable and no Prometheus pods, but per-sample cost, different CRDs (`PodMonitoring`) and no Grafana-first story. Kept as the swap if durability or cost makes it better.
- **Grafana with tenant access from day one.** Faster for tenants but needs the label proxy and a verified viewer lockdown first.
- **Raw `ServiceMonitor` written by tenants.** Flexible but allows cross-namespace scraping and cardinality attacks without the admission policy above.
- **Loki for logs.** Another stateful component on a crowded node; Cloud Logging is already on.

## Proposed phases

1. The stack only (Argo apps, Grafana over Tailscale, secret, NetworkPolicies) plus a `verify.sh` target-health check. Measure capacity.
2. Platform component monitors and dashboards, including the portal custom metrics.
3. The tenant golden path: automatic `PodMonitor`, the scrape NetworkPolicy, the admission policy, the mesh spike, and the portal metrics charts from ingress gateway metrics.
4. Optional tenant Grafana after its spike.
5. Alertmanager, alerts (including Certificate not Ready), SLOs and OpenCost; the iTop incident receiver after ADR 0012.
