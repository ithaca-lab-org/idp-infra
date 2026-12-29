# 0013. Observability: Prometheus and Grafana for the platform and for every deployed app

- Status: ACCEPTED 2026-12-01 (decisions 1 to 7 below accepted as recommended by the owner). Phase 1 and phase 2a are built and proven on GKE (2026-12-02 and 2026-12-04/05); phase 2b onward is not built. Open points are listed under "Still open".
- Date: 2026-11-29

## Context

The platform has no metrics stack. `idp-gitops` has no monitoring app and no `ServiceMonitor` or `PodMonitor`; the design in `IDP_NOTES.md` (sections 3 "07: Visibility", 4 and phase 6) names `kube-prometheus-stack`, Alertmanager, an OTel Collector and OpenCost but none of it exists. Today a failure is found by reading pod events and logs by hand (for example the `CreateContainerConfigError` and `no healthy upstream` lessons of Order #04).

Constraints that shape the design:

- **Budget-first, one Spot e2-standard-4 pool** (a second node appears for Spinnaker). The node is already crowded (Istio, Keycloak, Vault, Mongo, Spinnaker, the portal). Memory use of the stack is not measured yet.
- **The cluster is rebuilt on every `make up`** (ADR 0004). Metrics history is lost on `make down`; this matches the rest of the demo (re-seeded data).
- **Istio ambient mesh.** ztunnel gives L4 metrics per workload identity; L7 request metrics need a waypoint proxy, except at the ingress gateway Envoy, which sees every request that enters through a tenant hostname.
- **Tenants are isolated.** Namespaces have a default-deny ingress NetworkPolicy and (Order #03) a default AuthorizationPolicy per workload. Prometheus has no multi-tenancy: anyone who can run PromQL can read every namespace.
- **Private by default.** Admin UIs are reached over Tailscale (ADR 0005); secrets live in Secret Manager, never in Git.

## Decision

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

## Decisions (all accepted 2026-12-01)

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

## Phases

1. **DONE.** The stack only (Argo apps, Grafana over Tailscale, secret, NetworkPolicies) plus a `verify.sh` target-health check. Proven 2026-12-02: all targets up, the stack uses about 1.1 GiB (Grafana 485Mi, Prometheus 519Mi). Lessons: the Prometheus Operator CRDs are their own earlier Argo app (otherwise the operator starts first and leaves its Prometheus controller off); the Prometheus image is distroless, so it is queried with `kubectl port-forward`; the Grafana chart default ClusterRole can read every Secret, so RBAC and sidecars are namespaced.
2. Platform component monitors and dashboards, in tiers:
   - **2a DONE (2026-12-04/05):** istiod, ztunnel, the ingress gateway and cert-manager, plus three dashboards (ingress gateway RED with Envoy response flags, certificates, Istio control plane).
   - **2b (merged 2026-12-05; first `make up` 2026-12-07 found two bugs, fixed in idp-gitops #64: the PodMonitor CRD has no `bearerTokenFile`, so the operator is scraped through a Service and a ServiceMonitor, and Vault needs a `telemetry` stanza; Argo CD, Keycloak and VSO targets and the Vault token flow are proven; the operator and Vault targets are to be re-checked):** monitors for the operator, Argo CD, Keycloak, Vault and the Vault Secrets Operator, with the NetworkPolicy allows and RBAC they need (see "Phase 2b facts"). Opus review before merge. Check at the next `make up`: the five new target groups are up in Prometheus; Vault shows `up` only after the config Job stored the token.
   - **2c DONE (2026-12-12):** metrics in the portal binaries: idp-portal #59 (portal-api request count and latency per route pattern, notifier acked/nacked events, both plain HTTP on `:9090` behind a NetworkPolicy; broker and delivery HTTPS with Kubernetes authn/authz) and idp-gitops #65 (pins, monitors, NetworkPolicy allows). Proven: all five `idp-system` targets up. Accepted: node-local traffic skips NetworkPolicy on Dataplane V2, so the unauthenticated `:9090` counters are readable from the node.
   - **2d SPIKE DONE (2026-12-12):** the deployed Spinnaker 2026.4.1 exposes NO Prometheus metrics (see "Spinnaker", "Spike result"). Options 1 and 2 of the spike result were chosen.
   - **2d DONE (merged 2026-12-12 to 2026-12-29, proven on GKE 2026-12-29):** blackbox health probes of gate, orca, clouddriver, front50, echo and rosco (idp-gitops #67), delivery outcome metrics from the `idp-delivery` controller and the reserved namespace name `monitoring` (idp-portal #64), and the image and policy pins (idp-gitops #68). Proven: all six probes succeed, a `DeliveryRun` ordered in the portal was counted as SUCCEEDED with its duration, and the three `idp` dashboards show data in Grafana. OpenTelemetry (option 3) is not built.
3. The tenant golden path: automatic `PodMonitor`, the scrape NetworkPolicy, the admission policy, the mesh spike, and the portal metrics charts from ingress gateway metrics. Added items (questions of 2026-11-29): a portal **Traffic page** (gateway response codes and Envoy response flags), **tenant access logs** (needs its own design: the shared gateway log mixes all tenants, so the portal would filter by namespace on the server and would hold a broad log-read credential), and the **tenant `kubectl` question** (today only the owner has the `admin` RoleBinding; options: portal-only read access to pods, events and logs first, or `kubectl` through Keycloak groups with GKE Identity Service, unverified).
4. Optional tenant Grafana after its spike.
5. Alertmanager, alerts (including Certificate not Ready), SLOs and OpenCost; the iTop incident receiver after ADR 0012.

## Phase 2b facts (read from the live cluster, 2026-12-05)

- **Argo CD:** containers name their metrics port `metrics` (controller 8082, server 8083, repo-server 8084, applicationset 8080). The chart's own NetworkPolicies already allow `metrics` from any namespace for the controller and the repo server, the server allows any source, and the applicationset controller has no policy. So PodMonitors are enough: no policy change, no restart.
- **idp-operator:** serves HTTPS on `:8443` with Kubernetes authentication and authorization (`--metrics-secure` defaults to true) and its ClusterRole already allows token and access reviews. No `/metrics` reader role exists for it: add a ClusterRole (`nonResourceURLs: /metrics`, `get`) and bind it to Prometheus's ServiceAccount; the serving certificate is self-signed (skip verification or give it a certificate); add a NetworkPolicy allow for Prometheus on 8443 (the namespace has default-deny). No operator restart.
- **Keycloak:** `KC_METRICS_ENABLED` is already set and the management port 9000 is exposed by the Service as `http-internal`. Only a NetworkPolicy allow for Prometheus on 9000 (today only 8080 is allowed from the gateway and admin proxies) and a ServiceMonitor are needed. No restart.
- **Vault Secrets Operator:** `kube-rbac-proxy` on `:8443` with the existing ClusterRole `vault-secrets-operator-metrics-reader`; bind it to Prometheus's ServiceAccount and scrape over HTTPS with a bearer token (self-signed certificate). No NetworkPolicy in that namespace. No restart.
- **Vault:** TLS listener, no `telemetry` block, StatefulSet update strategy `OnDelete`. Scraping `/v1/sys/metrics?format=prometheus` needs either an unauthenticated-metrics listener setting (a config change that applies only when a pod is replaced) or a token. See "Vault metrics".
- **idp-broker and idp-delivery:** a `--metrics-bind-address` flag exists (default off) and would serve plain HTTP without authentication, which needs an argument change and so restarts the pods; left to 2c.
- **portal-api and notifier:** expose no metrics.

## Vault metrics (open: the owner asked which is ideal in production)

- **Token and policy** (a Vault policy that only reads `sys/metrics`, a token for Prometheus) is the usual production choice: least privilege and auditable, and the endpoint stays authenticated. It needs no listener change (no `unauthenticated_metrics_access`). CORRECTION 2026-12-07: the Prometheus format is NOT on by default; without a `telemetry { prometheus_retention_time }` stanza the endpoint answers 400 `prometheus is not enabled` even to a valid token. idp-gitops #64 adds the stanza; because the StatefulSet is `OnDelete` it reaches the pod only when it is replaced, so no running Vault is restarted by the merge. Costs: a token has to be created (for example by `bootstrap-secrets.sh` with the bootstrap token) and stored in a Secret in `monitoring`, it expires (production would renew it with Vault Agent), and Prometheus needs Vault's CA and the server name (`vault.vault.svc`) to verify TLS.
- **Unauthenticated metrics** (`unauthenticated_metrics_access` on a listener) limited by a NetworkPolicy to Prometheus is simpler, but anything that reaches the port reads Vault's operational metrics and the setting is a config change.
- **Decision (owner, 2026-12-05): token and policy.** Implementation: `bootstrap-secrets.sh` adds the token role `prometheus-metrics` (create the role, create a token from it) to the 30-minute bootstrap policy, because a token without sudo can only hand out policies it holds itself and a role lifts that for its `allowed_policies`; the vault-config Job writes policy `prometheus-metrics` (read `sys/metrics` only) and the role (orphan, no default policy), and mints a token from it (TTL 720h) and a second container patches it into the pre-created empty Secret `vault/vault-metrics-token` (the file handoff never prints it). A PodMonitor in `vault` reads it, verifies TLS with `vault-server-tls` `ca.crt` and the name `vault.vault.svc.cluster.local`. It only reaches a Vault configured from scratch (every `make up`). Follow-ups: renew the token (Vault Agent) instead of a 30 day TTL; if the store step fails after minting, the token is lost and Vault must be rebuilt.

## Restarts

The owner wants to avoid restarts of running components. Phase 2b as listed causes none: Argo CD, the operator, Keycloak and the Vault Secrets Operator need only monitors, RBAC and NetworkPolicies; Vault's token approach needs the `telemetry` stanza, which applies only when the pod is replaced (`OnDelete`). Broker and delivery metrics (which would restart those pods) are in 2c. Merging while the cluster is down also avoids any rollout.

## Spinnaker

A critical delivery path (the `idp-delivery` controller depends on Gate), so it should be monitored. Production practice: the Spinnaker services expose metrics through Spectator, which the `spinnaker-monitoring` daemon turns into Prometheus metrics, or the services' own Prometheus endpoints in newer releases (unverified for 2026.4.1). Key signals: Orca queue depth and pipeline execution success, failure and duration, Clouddriver cache age and caching-agent errors, Gate and Front50 latency and errors, plus Redis and MySQL health. Phase 2d starts with a spike to confirm what the deployed version exposes. Until then, kube-state-metrics already gives pod readiness and restarts for the `spinnaker` namespace.

### Spike result (2026-12-12, read-only against the live cluster)

Through `kubectl port-forward` to orca, gate, front50, clouddriver, echo and rosco, each of `/prometheus_metrics`, `/aop-prometheus`, `/actuator/prometheus`, `/actuator/metrics`, `/metrics`, `/spectator/metrics` and `/info` answered 404 (`/health` answered 200 on all but gate, which answered 404 there; gate has no login and may route health elsewhere). So none of the default metric endpoints is enabled in this deployment (upstream `spinnaker-kustomize` at the pinned 2026.4.1 commit, no observability plugin, no OpenTelemetry agent, nothing in `platform/spinnaker/config/`). Not checked: a management port other than the service port (the images have no shell). Findings from the web search (unverified for 2026.4.1): the `spinnaker-monitoring` daemon is deprecated since OSS 1.20; the Armory Observability plugin adds `/aop-prometheus` to each service (third-party plugin); the current spinnaker.io monitoring page recommends the OpenTelemetry Java agent per microservice plus an OpenTelemetry Collector.

Options, with a recommendation:
1. **Blackbox probes now (recommended first step):** a `Probe` for `/health` of gate, orca, clouddriver, front50 and echo, on top of kube-state-metrics (readiness and restarts already exist). Cheap, no change inside Spinnaker, no restart. Gate needs its real health path found first. A Prometheus `Probe` needs the blackbox exporter (about 20 MiB) and a NetworkPolicy allow in `spinnaker` for that pod.
2. **Delivery outcomes from our own controller:** `idp-delivery` (metrics enabled in phase 2c) is the component that knows whether a deploy succeeded, so counting `DeliveryRun` phases and durations there answers "do deploys work" better than Orca internals. Code in `idp-portal`, then a pin bump.
3. **OpenTelemetry agent plus Collector (later, if Orca queue depth, Clouddriver cache age or pipeline durations are needed):** a restart of each service and a new component; the Spot node has about 4 GiB of headroom, so measure first.
4. **Not recommended:** the deprecated monitoring daemon, and a third-party plugin on a platform that has no plugin today.
