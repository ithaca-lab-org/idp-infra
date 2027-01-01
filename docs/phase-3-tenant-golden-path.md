# Phase 3 design: metrics for tenant apps (ADR 0013)

Status: ACCEPTED by the owner 2027-01-01. Reviewed once (Opus, 2026-12-29); the fixes for that review were not re-reviewed.
Nothing here is built, and scraping from inside the mesh is unproven until the spike.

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
| NetworkPolicy (per namespace) | new `idp-allow-prometheus`: to pods that have the workload label, from Prometheus pods in `monitoring`, TCP 15008 |
| PodMonitor (per workload) | selects `idp.ithaca-idp.com/workload=<name>`, port `metrics`, owned by the WorkloadIdentity, with the release label and no `namespaceSelector` |

The NetworkPolicy sees only the mesh tunnel port, so it cannot narrow to 9090; the AuthorizationPolicy
does. Selecting only labelled pods matters: a pod without the label has no AuthorizationPolicy.

Behind a flag, `TENANT_METRICS_ENABLED`:

- The admission policy admits exactly two AuthorizationPolicy shapes (with and without the Prometheus
  rule). Pinning only the new one would, with the flag off, block the first child and so every new
  workload.
- Turning the flag off removes the PodMonitors and `idp-allow-prometheus`. Test both states in envtest.

The PodMonitor CRD arrives after the operator starts (CRDs are sync wave 14, the operator wave 12), and
the existing CRD check runs once at startup. Move the CRD app before wave 12; a missing CRD must still
skip only the PodMonitor, not the WorkloadIdentity controller.

### 3. Limits on tenant targets (set on every PodMonitor)

Starting values, to be measured: `interval: 60s`, `bodySizeLimit: 1MB`, `sampleLimit: 1000`,
`targetLimit: 20`, `labelLimit: 30`, `labelNameLengthLimit: 100`, `labelValueLengthLimit: 200`. Over a
limit, the scrape fails for that workload only.

**`followRedirects: false` is required.** By default a tenant's `/metrics` could redirect Prometheus to
another tenant's port 9090, or to its own `localhost:9090/federate`, and store the answer as the
attacker's series.

`metricRelabelings` drop names starting `istio_`, `pilot_`, `idp_`, `kube_`, `node_`, `container_`,
`apiserver_`, `probe_` or `certmanager_`, and names containing `:` (recording rules). A denylist is only
a backstop: platform dashboards and rules must also pin `job` or `namespace`. Target labels such as
`namespace` already win over the app's own (`honorLabels` stays false).

**Accepted risk:** these limits are per scrape. A tenant that changes label values on every
scrape can still create on the order of a million series an hour per workload, and nothing caps the
total. Watch `scrape_series_added`. See "Shared Prometheus, and production".

### Shared Prometheus, and production

**Decision (owner, 2027-01-01): tenants share the platform Prometheus for now.** The node is crowded, and
the tenants of this demo platform are under the owner's control. A tenant that overloads Prometheus takes
platform monitoring down with it.

With tenants the platform team does not control, do not share it:

- Keep platform monitoring apart from tenant metrics.
- Send tenant metrics to a multi-tenant backend (for example Grafana Mimir) or a managed service that
  caps each tenant's active series.
- Isolate collection too: an agent per tenant, or at least strict limits. Hostile tenants may need their
  own cluster.

The smallest step from here is a second Prometheus for tenant targets.

### 4. Admission policy

- `idp-operator-scope`: cover `podmonitors` and pin the whole spec above (limits, redirects, relabelings,
  no annotations, no proxy, auth or TLS fields); update the AuthorizationPolicy and NetworkPolicy shapes.
- A new policy refuses `ServiceMonitor`, `PodMonitor`, `Probe`, `ScrapeConfig` and `PrometheusRule` in
  operator-managed namespaces from anyone but the operator. Rules are selected from every namespace by
  the same release label and query all tenants. Defence in depth: RBAC already refuses them.

### 5. Portal charts

`portal-api` runs fixed queries after `AuthorizeNamespace` and sets the namespace matcher itself. It
takes no PromQL from the browser. A NetworkPolicy lets `portal-api` reach Prometheus on 9090.

First charts, from the gateway only, so they work with no app change: request rate by response code,
5xx ratio, p95 latency and Envoy response flags (the Traffic page). Queries pin the gateway's `job` and
filter on `destination_service_namespace`.

## Risks to settle first (spike, cluster up)

1. Prometheus in ambient still scrapes all current targets (39 up before the change).
2. `monitoring` is default-deny, so the ambient kubelet probes (SNAT 169.254.7.127) need the same allow
   that tenant namespaces have. It ships before the ambient label.
3. Grafana, which stays outside the mesh, still reaches Prometheus.
4. A tenant pod accepts the scrape with the new rules, and refuses it from any other pod.
5. A redirect from a tenant's `/metrics` is not followed.
6. Memory of Prometheus before and after (limit 1 GiB).
7. Gateway 5xx for a route with no working Service carry `destination_service_namespace`; if not, the
   Traffic page misses those errors.

No official document was found for Prometheus scraping from inside ambient, so items 1, 3 and 4 are
unproven until the spike.

## Delivery slices

1. Spike (the user applies; no code merged).
2. idp-portal: operator children, admission policy, flag. idp-gitops: Prometheus label, NetworkPolicies,
   pin. Restarts Prometheus (its history is lost) and the operator.
3. `sample-orders-api`: add `/metrics` on 9090, to prove the path end to end.
4. idp-portal: queries and the Traffic page.

Not in this design: tenant access logs, tenant `kubectl`, tenant Grafana. Each needs its own.
