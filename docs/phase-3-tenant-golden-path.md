# Phase 3 design: metrics for tenant apps (ADR 0013)

Status: DRAFT, not reviewed, not accepted. Nothing here is built.

## Goal

A team gets metrics for a workload without writing a monitor or a policy, and one tenant cannot read
another tenant's pods or exhaust Prometheus.

## What exists today

- Tenant namespaces are in the ambient mesh, with default-deny ingress NetworkPolicies.
- Each `WorkloadIdentity` has an L4 AuthorizationPolicy that admits only its own namespace and the
  ingress gateway. Prometheus is outside the mesh, so it has no identity and is refused.
- Tenants cannot create monitors: Spinnaker deploys only Deployments and Services, and the chart does
  not aggregate the monitoring CRDs into `admin`. Prometheus selects any monitor with the label
  `release: kube-prometheus-stack` in any namespace, so this RBAC is the only guard.
- Ingress gateway metrics already cover request rate, errors and latency for every routed app.
- The sample app `orders` serves port 8080 and has no `/metrics`.

## Contract for an app (opt-in)

Expose `/metrics` over plain HTTP on a container port **named `metrics`, number 9090**.

- A separate port keeps `/metrics` off the public route, which forwards only to Service port 80.
- The number is fixed because an AuthorizationPolicy matches port numbers, not names.
- A pod without a port named `metrics` gets no scrape target, so apps that opt out show nothing as down.

## Design

### 1. Prometheus joins the ambient mesh

Label only the Prometheus pod `istio.io/dataplane-mode: ambient`. Tenant policies can then admit one
identity, `cluster.local/ns/monitoring/sa/kube-prometheus-stack-prometheus`, over mTLS.

The alternative, an AuthorizationPolicy rule for port 9090 with no source, is simpler but lets
anything that passes the NetworkPolicy read a tenant's metrics, and the scrape is plaintext.

### 2. What the operator adds

| Object | Change |
|---|---|
| AuthorizationPolicy (per workload) | one more rule: the Prometheus principal, to port `9090` only |
| NetworkPolicy (per namespace) | new `idp-allow-prometheus`: from Prometheus pods in `monitoring`, TCP 15008 |
| PodMonitor (per workload) | selects `idp.ithaca-idp.com/workload=<name>`, port `metrics`, owned by the WorkloadIdentity, with the release label and no `namespaceSelector` |

The NetworkPolicy sees only the mesh tunnel port, so it cannot narrow to 9090; the AuthorizationPolicy
does. A pod without the workload label has no AuthorizationPolicy, so Prometheus could reach any of its
ports. Only a monitor makes it do so, and only the operator writes monitors.

Behind a flag, `TENANT_METRICS_ENABLED`. A missing PodMonitor CRD must skip only the PodMonitor, not the
whole WorkloadIdentity controller.

### 3. Limits on tenant targets (set on every PodMonitor)

Starting values, to be measured: `sampleLimit: 1000`, `targetLimit: 20`, `labelLimit: 30`,
`labelValueLengthLimit: 200`. Over a limit, the scrape fails for that workload only.

`metricRelabelings` drop names starting `istio_`, `idp_`, `kube_`, `probe_` or `certmanager_`, so a
tenant cannot feed series into platform dashboards. Target labels such as `namespace` already win over
the app's own (`honorLabels` stays false).

### 4. Admission policy

- `idp-operator-scope`: cover `podmonitors` and pin the whole spec above, including the limits, the
  relabelings and no annotations; update the pinned AuthorizationPolicy and NetworkPolicy shapes.
- A new policy refuses `ServiceMonitor`, `PodMonitor`, `Probe` and `ScrapeConfig` in operator-managed
  namespaces from anyone but the operator. Defence in depth: RBAC already refuses them.

### 5. Portal charts

`portal-api` runs fixed queries after `AuthorizeNamespace` and sets the namespace matcher itself. It
takes no PromQL from the browser. A NetworkPolicy lets `portal-api` reach Prometheus on 9090.

First charts, from the gateway only, so they work with no app change: request rate by response code,
5xx ratio, p95 latency and Envoy response flags (the Traffic page). Queries pin the gateway's `job` and
filter on `destination_service_namespace`.

## Risks to settle first (spike, cluster up)

1. Prometheus in ambient still scrapes all current targets (39 up before the change).
2. `monitoring` is default-deny, so the ambient kubelet probes (SNAT 169.254.7.127) will likely need
   the same allow that tenant namespaces have.
3. Grafana, which stays outside the mesh, still reaches Prometheus.
4. A tenant pod accepts the scrape with the new rules, and refuses it from any other pod.
5. Memory of Prometheus before and after (limit 1 GiB).

## Delivery slices

1. Spike (the user applies; no code merged).
2. idp-portal: operator children, admission policy, flag. idp-gitops: Prometheus label, NetworkPolicies,
   pin. Restarts Prometheus (its history is lost) and the operator.
3. `sample-orders-api`: add `/metrics` on 9090, to prove the path end to end.
4. idp-portal: queries and the Traffic page.

Not in this design: tenant access logs, tenant `kubectl`, tenant Grafana. Each needs its own.
