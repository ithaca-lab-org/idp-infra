#!/usr/bin/env bash
# Post-build checks, run by `make up` and by hand (`make verify`). Deterministic:
# exits non-zero on the first failing check after a polling timeout.
#
# Prints a header for each step, progress while it waits (what is still not ready and
# how long it has been waiting), and a summary of every check at the end, also on failure.
# Steps: (1) cluster access; (2) every Argo CD Application is Synced and Healthy;
#        (3) the Tailscale operator is available; (4) cert-manager is available;
#        (5) echo app: wildcard Certificate Ready, DNS -> reserved IP, HTTPS 200 (once the app exists).
#        (6) identity: Keycloak public issuer answers, admin console and master realm are not routed.
#        (7) portal stack: lldap seed, MongoDB, portal, operator, notifier and an end-to-end order smoke test
#            (creates and deletes a throwaway TeamNamespace; skip it with VERIFY_SMOKE=0). With
#            VAULT_ENABLED on the operator it also checks the namespace got its Vault access objects.
#            If the WorkloadIdentity CRD exists and the operator runs its controller, it also creates
#            a WorkloadIdentity verify-wl there and checks its ServiceAccount, HTTPRoute hostname,
#            AuthorizationPolicy, SPIFFE ID and (Vault on) VaultAuth; skipped otherwise.
#        (8) vault: vault-0 Running and ready, Vault initialized and unsealed (Cloud KMS), the listener
#            serves verified TLS (in-cluster CA) on the Service name with the certificate currently in
#            its Secret and refuses plain HTTP, and the
#            VSO demo Secret vault-demo/hello has key message (value never printed). Needs jq.
# Bash 3.2 compatible (macOS): no associative arrays, no grep -P.
set -euo pipefail

PROJECT="${PROJECT_ID:-project-324502ff-9928-4b17-a89}"
ZONE="${ZONE:-us-central1-a}"
CLUSTER="${CLUSTER:-idp}"
DOMAIN="${DOMAIN:-ithaca-idp.com}"
TIMEOUT="${VERIFY_TIMEOUT:-900}" # seconds to wait for the sync waves to settle
INTERVAL=10
TOTAL_STEPS=9

START=$SECONDS
RESULTS=""
APPS_TABLE=""
SMOKE_NAME="verify-smoke"
SMOKE_CREATED=""

elapsed() { printf '%ss' "$((SECONDS - START))"; }
step() { printf '\n==> [%s/%s] %s  (t+%s)\n' "$1" "$TOTAL_STEPS" "$2" "$(elapsed)"; }
info() { printf '    %s\n' "$*"; }
record() { RESULTS="${RESULTS}$(printf '%-5s %s  (t+%s)' "$1" "$2" "$(elapsed)")"$'\n'; }
pass() { record PASS "$*"; printf '    PASS  %s\n' "$*"; }
skip() { record SKIP "$*"; printf '    SKIP  %s\n' "$*"; }
fail() { record FAIL "$*"; printf '    FAIL  %s\n' "$*" >&2; exit 1; }

# Always print what was checked, even when a check failed and the script exits early.
summary() {
  local rc=$?
  # Never leave the smoke-test resource behind, also when a check failed.
  if [ -n "$SMOKE_CREATED" ]; then
    kubectl delete teamnamespace "$SMOKE_NAME" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  fi
  printf '\n===== verify.sh summary (took %s) =====\n' "$(elapsed)"
  if [ -n "$APPS_TABLE" ]; then
    printf 'Argo CD applications (name, sync, health):\n'
    printf '%s\n' "$APPS_TABLE" | awk -F'\t' 'NF>=3 {printf "  %-22s %-10s %s\n", $1, $2, $3}'
    printf '\n'
  fi
  printf '%s' "$RESULTS"
  if [ "$rc" -eq 0 ]; then
    printf 'RESULT: all checks passed\n'
  else
    printf 'RESULT: FAILED (see the FAIL line above)\n' >&2
  fi
}
trap summary EXIT

apps_table() {
  kubectl get applications.argoproj.io -n argocd \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.sync.status}{"\t"}{.status.health.status}{"\n"}{end}' 2>/dev/null
}

# --- 1. cluster access --------------------------------------------------------
step 1 "cluster access ($CLUSTER, through the DNS endpoint)"
# Idempotent: makes sure kubectl points at this cluster.
gcloud container clusters get-credentials "$CLUSTER" --dns-endpoint --zone "$ZONE" --project "$PROJECT" >/dev/null 2>&1 \
  || fail "could not get credentials for $CLUSTER (needs gcloud with --dns-endpoint support)"
pass "kubectl is pointed at cluster $CLUSTER"

# --- 2. Argo CD applications --------------------------------------------------
step 2 "Argo CD applications Synced and Healthy (waiting up to ${TIMEOUT}s)"
deadline=$((SECONDS + TIMEOUT))
wait_start=$SECONDS
last_bad="__none__"
last_print=$SECONDS
while :; do
  APPS_TABLE="$(apps_table || true)"
  total="$(awk -F'\t' 'NF>=3' <<<"$APPS_TABLE" | wc -l | tr -d ' ')"
  bad="$(awk -F'\t' 'NF>=3 && ($2!="Synced" || $3!="Healthy") {printf "%s(%s/%s) ", $1, $2, $3}' <<<"$APPS_TABLE")"
  bad="${bad% }"
  ready=$((total - $(awk -F'\t' 'NF>=3 && ($2!="Synced" || $3!="Healthy")' <<<"$APPS_TABLE" | wc -l | tr -d ' ')))
  if [ "$total" -gt 0 ] && [ -z "$bad" ]; then
    pass "all $total Argo CD applications are Synced and Healthy (after $((SECONDS - wait_start))s)"
    break
  fi
  # Print when something changed, and a heartbeat every 30s so a quiet wait is visible.
  if [ "$bad" != "$last_bad" ] || [ $((SECONDS - last_print)) -ge 30 ]; then
    if [ "$total" -eq 0 ]; then
      info "[$((SECONDS - wait_start))s] no applications yet (is Argo CD syncing the root app?)"
    else
      info "[$((SECONDS - wait_start))s] $ready/$total ready; waiting on: $bad"
    fi
    last_bad="$bad"
    last_print=$SECONDS
  fi
  if [ "$SECONDS" -ge "$deadline" ]; then
    fail "Argo CD applications not all Synced/Healthy after ${TIMEOUT}s (waiting on: ${bad:-none found})"
  fi
  sleep "$INTERVAL"
done

# --- 3. Tailscale operator (wave 2) ------------------------------------------
step 3 "Tailscale operator"
info "waiting up to 180s for deployment/operator in namespace tailscale"
# Needs Secret tailscale/operator-oauth from scripts/bootstrap-secrets.sh; without it the Pod never starts.
kubectl -n tailscale wait --for=condition=Available deployment/operator --timeout=180s >/dev/null \
  || fail "deployment operator in tailscale is not Available (Secret tailscale/operator-oauth missing? run ./scripts/bootstrap-secrets.sh)"
pass "Tailscale operator deployment is Available"

# --- 4. cert-manager ---------------------------------------------------------
step 4 "cert-manager"
for d in cert-manager cert-manager-webhook cert-manager-cainjector; do
  info "waiting up to 120s for deployment/$d"
  kubectl -n cert-manager wait --for=condition=Available "deployment/$d" --timeout=120s >/dev/null \
    || fail "deployment $d in cert-manager is not Available"
done
pass "cert-manager deployments are Available"

# --- 5. echo app (wave 7) ----------------------------------------------------
step 5 "echo app (certificate, DNS, HTTPS)"
if kubectl get applications.argoproj.io echo -n argocd >/dev/null 2>&1; then
  HOST="echo.apps.${DOMAIN}"
  REGION="${REGION:-us-central1}"

  # 5a. wildcard certificate issued (staging by default, see ADR 0006)
  info "waiting up to 300s for Certificate wildcard-apps in istio-ingress"
  kubectl -n istio-ingress wait --for=condition=Ready certificate/wildcard-apps --timeout=300s >/dev/null \
    || fail "Certificate wildcard-apps in istio-ingress is not Ready (kubectl -n istio-ingress describe certificate wildcard-apps)"
  issuer="$(kubectl -n istio-ingress get certificate wildcard-apps -o jsonpath='{.spec.issuerRef.name}')"
  pass "wildcard certificate is Ready (issuer: $issuer)"

  # 5b. DNS points at the reserved ingress IP
  want_ip="${INGRESS_IP:-$(gcloud compute addresses describe idp-ingress --region "$REGION" --project "$PROJECT" --format='value(address)' 2>/dev/null || true)}"
  [ -n "$want_ip" ] || fail "could not determine the reserved ingress IP (set INGRESS_IP or check gcloud access)"
  got_ip="$(dig +short "$HOST" @8.8.8.8 | tail -n 1)"
  [ "$got_ip" = "$want_ip" ] || fail "$HOST resolves to '${got_ip:-nothing}', expected $want_ip"
  pass "$HOST resolves to the reserved ingress IP $want_ip"

  # 5c. HTTPS 200. The staging CA is not in any trust store, so use -k and say so.
  curl_opts=(-s -o /dev/null -w '%{http_code}' --max-time 20)
  case "$issuer" in
    *staging*) curl_opts+=(-k); note=" (certificate is from the Let's Encrypt STAGING CA, so TLS trust was not checked)" ;;
    *) note="" ;;
  esac
  info "requesting https://${HOST} (the load balancer can lag the Gateway; waiting up to 300s)"
  deadline=$((SECONDS + 300))
  http_start=$SECONDS
  while :; do
    code="$(curl "${curl_opts[@]}" "https://${HOST}" || true)"
    [ "$code" = "200" ] && break
    [ "$SECONDS" -ge "$deadline" ] && fail "https://${HOST} returned HTTP ${code:-none} after 300s"
    info "[$((SECONDS - http_start))s] HTTP ${code:-none}, retrying"
    sleep 10
  done
  pass "https://${HOST} returned 200${note}"
else
  skip "echo app not deployed yet (wave 7)"
fi

# --- 6. identity (waves 8-9) -------------------------------------------------
step 6 "identity (Keycloak public issuer, admin not exposed)"
if kubectl get applications.argoproj.io keycloak -n argocd >/dev/null 2>&1; then
  AUTH_HOST="auth.apps.${DOMAIN}"
  info "waiting up to 600s for statefulset/keycloak in identity"
  kubectl -n identity rollout status statefulset/keycloak --timeout=600s >/dev/null \
    || fail "statefulset keycloak in identity is not ready (Secrets identity/* missing? run ./scripts/bootstrap-secrets.sh)"
  pass "Keycloak is ready"

  id_curl=(-s --max-time 20)
  case "$(kubectl -n istio-ingress get certificate wildcard-apps -o jsonpath='{.spec.issuerRef.name}' 2>/dev/null)" in
    *staging*) id_curl+=(-k) ;;
  esac
  disco="https://${AUTH_HOST}/realms/ithaca/.well-known/openid-configuration"
  deadline=$((SECONDS + 300))
  while :; do
    body="$(curl "${id_curl[@]}" "$disco" || true)"
    case "$body" in *"\"issuer\":\"https://${AUTH_HOST}/realms/ithaca\""*) break ;; esac
    [ "$SECONDS" -ge "$deadline" ] && fail "$disco did not return the expected issuer after 300s"
    info "issuer not answering yet, retrying"
    sleep 10
  done
  pass "public issuer is https://${AUTH_HOST}/realms/ithaca"

  for path in /admin/master/console/ /realms/master/.well-known/openid-configuration /metrics; do
    code="$(curl "${id_curl[@]}" -o /dev/null -w '%{http_code}' "https://${AUTH_HOST}${path}" || true)"
    [ "$code" = "404" ] || fail "https://${AUTH_HOST}${path} returned HTTP ${code:-none}, expected 404 (must not be exposed)"
  done
  pass "admin console, master realm and metrics are not exposed publicly (404)"
else
  skip "keycloak not deployed yet (wave 9)"
fi

# --- 7. portal stack (waves 8-12) --------------------------------------------
step 7 "portal stack (lldap seed, MongoDB, portal, operator, order smoke test)"
if kubectl get applications.argoproj.io portal -n argocd >/dev/null 2>&1; then
  if kubectl -n identity get job lldap-seed >/dev/null 2>&1; then
    info "waiting up to 300s for job/lldap-seed"
    kubectl -n identity wait --for=condition=complete job/lldap-seed --timeout=300s >/dev/null \
      || fail "job lldap-seed did not complete (kubectl -n identity logs job/lldap-seed)"
    pass "lldap seed Job completed (users and groups are in the directory)"
  else
    skip "lldap seed Job not present"
  fi

  info "waiting up to 300s for statefulset/portal-mongo"
  kubectl -n idp-system rollout status statefulset/portal-mongo --timeout=300s >/dev/null \
    || fail "statefulset portal-mongo in idp-system is not ready (kubectl -n idp-system logs portal-mongo-0)"
  pass "portal MongoDB is ready"

  for d in portal-api idp-operator; do
    info "waiting up to 300s for deployment/$d"
    kubectl -n idp-system wait --for=condition=Available "deployment/$d" --timeout=300s >/dev/null \
      || fail "deployment $d in idp-system is not Available (kubectl -n idp-system logs deploy/$d)"
  done
  pass "portal-api and idp-operator are Available"

  # Order events: portal-api publishes, the notifier subscribes. Only present once idp-gitops
  # deploys the notifier. The smoke order below bypasses the portal, so it sends no event; this
  # checks that both sides started cleanly and reports whether email sending is on.
  if kubectl -n idp-system get deployment notifier >/dev/null 2>&1; then
    info "waiting up to 300s for deployment/notifier"
    kubectl -n idp-system wait --for=condition=Available deployment/notifier --timeout=300s >/dev/null       || fail "deployment notifier in idp-system is not Available (kubectl -n idp-system logs deploy/notifier)"
    nlog=""
    deadline=$((SECONDS + 90))
    while :; do
      nlog="$(kubectl -n idp-system logs deploy/notifier 2>&1 || true)"
      case "$nlog" in *"notifier started"*) break ;; esac
      [ "$SECONDS" -ge "$deadline" ] && fail "notifier did not report 'notifier started' (kubectl -n idp-system logs deploy/notifier)"
      info "notifier is not subscribed yet, retrying"
      sleep 5
    done
    case "$nlog" in
      *" ERROR "*) fail "notifier logged errors (a Pub/Sub or Workload Identity problem?): $(printf '%s\n' "$nlog" | grep ' ERROR ' | head -n 1)" ;;
    esac
    case "$nlog" in
      *"email sending is OFF"*) mode="email sending is OFF (logs only)" ;;
      *"email sending is ON"*) mode="email sending is ON" ;;
      *) fail "notifier did not report its email mode" ;;
    esac
    plog="$(kubectl -n idp-system logs deploy/portal-api 2>&1 || true)"
    case "$plog" in
      *"publishing order events"*) ;;
      *) fail "portal-api is not publishing order events (PUBSUB_TOPIC unset or the image predates idp-portal #16): kubectl -n idp-system logs deploy/portal-api" ;;
    esac
    pass "notifier is subscribed (${mode}); portal-api publishes order events"
  else
    skip "notifier not deployed yet"
  fi

  kubectl wait --for=condition=Established crd/teamnamespaces.idp.ithaca-idp.com --timeout=60s >/dev/null \
    || fail "CRD teamnamespaces.idp.ithaca-idp.com is not established"
  kubectl get validatingadmissionpolicy idp-operator-scope >/dev/null 2>&1 \
    || fail "ValidatingAdmissionPolicy idp-operator-scope is missing: the operator would run unconfined"
  pass "TeamNamespace CRD is established and the operator admission policy is present"

  PORTAL_HOST="portal.apps.${DOMAIN}"
  p_curl=(-s -o /dev/null -w '%{http_code}' --max-time 20)
  case "$(kubectl -n istio-ingress get certificate wildcard-apps -o jsonpath='{.spec.issuerRef.name}' 2>/dev/null)" in
    *staging*) p_curl+=(-k) ;;
  esac
  for want in "/healthz 200" "/auth/login 302" "/api/orders 401"; do
    path="${want% *}"; code_want="${want#* }"
    deadline=$((SECONDS + 180))
    while :; do
      code="$(curl "${p_curl[@]}" "https://${PORTAL_HOST}${path}" || true)"
      [ "$code" = "$code_want" ] && break
      [ "$SECONDS" -ge "$deadline" ] && fail "https://${PORTAL_HOST}${path} returned HTTP ${code:-none}, expected ${code_want}"
      info "${path}: HTTP ${code:-none}, retrying"
      sleep 10
    done
  done
  pass "portal answers: /healthz 200, /auth/login redirects, /api/orders refuses anonymous callers (401)"

  if [ "${VERIFY_SMOKE:-1}" = "0" ]; then
    skip "order smoke test disabled (VERIFY_SMOKE=0)"
  else
    SMOKE_CREATED=1
    kubectl apply -f - >/dev/null <<EOF || fail "could not create the smoke-test TeamNamespace"
apiVersion: idp.ithaca-idp.com/v1alpha1
kind: TeamNamespace
metadata:
  name: ${SMOKE_NAME}
spec:
  businessUnit: verify-bu
  owner: verify@example.com
  size: small
  orderId: ORD-0000-000000
EOF
    info "waiting up to 180s for the operator to reconcile ${SMOKE_NAME}"
    # Poll: `kubectl wait --for=jsonpath` errors at once ("status is not found") while the operator
    # has not written .status yet, which made this step flaky.
    smoke_deadline=$((SECONDS + 180))
    until [ "$(kubectl get "teamnamespace/${SMOKE_NAME}" -o jsonpath='{.status.phase}' 2>/dev/null)" = "Ready" ]; do
      [ "$SECONDS" -ge "$smoke_deadline" ] \
        && fail "TeamNamespace ${SMOKE_NAME} did not become Ready within 180s (phase: $(kubectl get "teamnamespace/${SMOKE_NAME}" -o jsonpath='{.status.phase}' 2>/dev/null || true); kubectl get teamnamespace ${SMOKE_NAME} -o yaml; kubectl -n idp-system logs deploy/idp-operator)"
      sleep 3
    done
    kubectl -n "$SMOKE_NAME" get resourcequota/idp-quota limitrange/idp-limits networkpolicy/idp-default-deny-ingress rolebinding/idp-namespace-admin >/dev/null \
      || fail "namespace ${SMOKE_NAME} is missing quota, limits, network policy or the owner binding"
    pass "order smoke test: namespace created with quota, limits, default-deny policy and owner binding"
    # Per-namespace Vault access (idp-portal #19): only when the operator runs with VAULT_ENABLED=true.
    # The operator first purges kv/<ns>/ in Vault, then creates the ServiceAccount and VaultAuth,
    # so give it time. This proves the objects exist; the templated login itself is exercised by a
    # VaultStaticSecret (see workloads/vault/README.md, "Per-namespace access").
    if [ "$(kubectl -n idp-system get deployment idp-operator -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="VAULT_ENABLED")].value}' 2>/dev/null || true)" = "true" ]; then
      info "waiting up to 120s for the operator to create vault-reader and its VaultAuth in ${SMOKE_NAME}"
      vdeadline=$((SECONDS + ${VERIFY_VAULT_WAIT:-120}))
      while :; do
        if kubectl -n "$SMOKE_NAME" get serviceaccount/vault-reader vaultauth/vault-reader >/dev/null 2>&1; then
          break
        fi
        [ "$SECONDS" -ge "$vdeadline" ] && fail "namespace ${SMOKE_NAME} has no vault-reader ServiceAccount and VaultAuth (kubectl get teamnamespace ${SMOKE_NAME} -o yaml for the VaultReady condition; kubectl -n idp-system logs deploy/idp-operator)"
        sleep 5
      done
      vready="$(kubectl get "teamnamespace/${SMOKE_NAME}" -o jsonpath='{.status.conditions[?(@.type=="VaultReady")].status}' 2>/dev/null || true)"
      [ "$vready" = "True" ] || fail "TeamNamespace ${SMOKE_NAME} condition VaultReady is '${vready:-missing}', expected True"
      pass "order smoke test: namespace has the Vault access objects (vault-reader ServiceAccount and VaultAuth, VaultReady=True)"
    else
      skip "operator runs without VAULT_ENABLED: per-namespace Vault access not checked"
    fi
    # Per-workload identity (Order #03): only when the CRD exists and the operator runs the
    # WorkloadIdentity controller (an operator without the CRDs logs "WorkloadIdentity controller
    # disabled"). The WorkloadIdentity lives in the smoke namespace, so its removal is covered by
    # the namespace deletion below (no extra kubectl delete).
    WL_CRD="workloadidentities.idp.ithaca-idp.com"
    WL_NAME="verify-wl"
    if ! kubectl get crd "$WL_CRD" >/dev/null 2>&1; then
      skip "WorkloadIdentity CRD not installed: per-workload identity not checked"
    elif kubectl -n idp-system logs deploy/idp-operator --tail=-1 2>/dev/null | grep -q 'WorkloadIdentity controller disabled'; then
      skip "operator runs without the WorkloadIdentity controller (too old or CRDs added after it started): per-workload identity not checked"
    else
      kubectl apply -f - >/dev/null <<EOF || fail "could not create the smoke-test WorkloadIdentity"
apiVersion: idp.ithaca-idp.com/v1alpha1
kind: WorkloadIdentity
metadata:
  name: ${WL_NAME}
  namespace: ${SMOKE_NAME}
spec: {}
EOF
      info "waiting up to 120s for the operator to sync WorkloadIdentity ${WL_NAME}"
      wdeadline=$((SECONDS + 120))
      until [ "$(kubectl -n "$SMOKE_NAME" get "workloadidentity/${WL_NAME}" -o jsonpath='{.status.conditions[?(@.type=="Synced")].status}' 2>/dev/null || true)" = "True" ]; do
        [ "$SECONDS" -ge "$wdeadline" ] \
          && fail "WorkloadIdentity ${SMOKE_NAME}/${WL_NAME} is not Synced=True within 120s (kubectl -n ${SMOKE_NAME} get workloadidentity ${WL_NAME} -o yaml; kubectl -n idp-system logs deploy/idp-operator)"
        sleep 3
      done
      kubectl -n "$SMOKE_NAME" get "serviceaccount/${WL_NAME}" "httproute/${WL_NAME}" "authorizationpolicy/${WL_NAME}" >/dev/null 2>&1 \
        || fail "namespace ${SMOKE_NAME} is missing ServiceAccount, HTTPRoute or AuthorizationPolicy ${WL_NAME}"
      wl_host="$(kubectl -n "$SMOKE_NAME" get "httproute/${WL_NAME}" -o jsonpath='{.spec.hostnames[0]}' 2>/dev/null || true)"
      [ "$wl_host" = "${WL_NAME}.${SMOKE_NAME}.apps.ithaca-idp.com" ] \
        || fail "HTTPRoute ${WL_NAME} hostname is '${wl_host:-none}', expected ${WL_NAME}.${SMOKE_NAME}.apps.ithaca-idp.com"
      wl_spiffe="$(kubectl -n "$SMOKE_NAME" get "workloadidentity/${WL_NAME}" -o jsonpath='{.status.spiffeID}' 2>/dev/null || true)"
      [ "$wl_spiffe" = "spiffe://cluster.local/ns/${SMOKE_NAME}/sa/${WL_NAME}" ] \
        || fail "WorkloadIdentity ${WL_NAME} status.spiffeID is '${wl_spiffe:-none}', expected spiffe://cluster.local/ns/${SMOKE_NAME}/sa/${WL_NAME}"
      pass "order smoke test: WorkloadIdentity ${WL_NAME} synced (ServiceAccount, HTTPRoute ${wl_host}, AuthorizationPolicy, SPIFFE ID ${wl_spiffe})"
      if [ "$(kubectl -n idp-system get deployment idp-operator -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="VAULT_ENABLED")].value}' 2>/dev/null || true)" = "true" ]; then
        kubectl -n "$SMOKE_NAME" get "vaultauth/${WL_NAME}" >/dev/null 2>&1 \
          || fail "namespace ${SMOKE_NAME} has no VaultAuth ${WL_NAME} (VAULT_ENABLED=true; kubectl -n idp-system logs deploy/idp-operator)"
        pass "order smoke test: WorkloadIdentity ${WL_NAME} has its VaultAuth"
      fi
    fi
    kubectl delete teamnamespace "$SMOKE_NAME" --wait=false >/dev/null || fail "could not delete the smoke-test TeamNamespace"
    kubectl wait --for=delete "namespace/${SMOKE_NAME}" --timeout=180s >/dev/null \
      || fail "namespace ${SMOKE_NAME} was not removed after its TeamNamespace was deleted"
    SMOKE_CREATED=""
    pass "order smoke test: deleting the TeamNamespace removed the namespace"
  fi
else
  skip "portal not deployed yet (wave 11)"
fi

# --- 8. vault ---------------------------------------------------------------
step 8 "vault (initialized, unsealed by Cloud KMS, TLS listener, VSO demo secret)"
if kubectl get applications.argoproj.io vault -n argocd >/dev/null 2>&1; then
  command -v jq >/dev/null 2>&1 || fail "jq not found on PATH (needed to read vault status)"

  # The chart's StatefulSet uses the OnDelete update strategy, so `rollout status` does not work:
  # poll the ready count instead. vault-0 is Ready even while sealed or uninitialized (the readiness
  # probe accepts those states so the init can reach it); the vault status check below catches them.
  info "waiting up to 600s for statefulset/vault in vault"
  deadline=$((SECONDS + 600))
  while :; do
    ready="$(kubectl -n vault get statefulset vault -o jsonpath='{.status.readyReplicas}/{.spec.replicas}' 2>/dev/null || true)"
    case "$ready" in
      /* | "" | 0/*) ;;
      *) [ "${ready%/*}" = "${ready#*/}" ] && break ;;
    esac
    [ "$SECONDS" -ge "$deadline" ] \
      && fail "statefulset vault in vault is not ready (${ready:-not found}; not initialized? run ./scripts/bootstrap-secrets.sh; kubectl -n vault logs vault-0; no StatefulSet: is Certificate vault/vault-server-tls Ready? kubectl -n vault describe certificate vault-server-tls)"
    info "statefulset vault ready ${ready:-?}, retrying"
    sleep "$INTERVAL"
  done
  phase="$(kubectl -n vault get pod vault-0 -o jsonpath='{.status.phase}' 2>/dev/null || true)"
  [ "$phase" = Running ] || fail "pod vault-0 is ${phase:-missing}, expected Running"
  pass "statefulset vault is ready and vault-0 is Running"

  # Exit code 0 = unsealed, 2 = sealed, 1 = error; the status output holds no secrets.
  if vstatus="$(kubectl -n vault exec vault-0 -- vault status -format=json 2>/dev/null)"; then vrc=0; else vrc=$?; fi
  vinit="$(printf '%s' "$vstatus" | jq -r '.initialized' 2>/dev/null || true)"
  vsealed="$(printf '%s' "$vstatus" | jq -r '.sealed' 2>/dev/null || true)"
  vtype="$(printf '%s' "$vstatus" | jq -r '.type' 2>/dev/null || true)"
  [ "$vinit" = true ] || fail "Vault is not initialized (vault status exit $vrc): run ./scripts/bootstrap-secrets.sh"
  [ "$vrc" = 0 ] && [ "$vsealed" = false ] \
    || fail "Vault is initialized but sealed (vault status exit $vrc): KMS auto-unseal failing, see kubectl -n vault logs vault-0 and docs/vault.md"
  pass "Vault is initialized and unsealed (seal type: ${vtype:-unknown})"

  # TLS listener (idp-gitops workloads/vault/tls.yaml, idp-infra ADR 0008). The in-pod CLI verifies
  # with VAULT_CACERT (the in-cluster CA only). The status output holds no secrets.
  cready="$(kubectl -n vault get certificate vault-server-tls -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
  [ "$cready" = True ] || fail "Certificate vault/vault-server-tls is not Ready (kubectl -n vault describe certificate vault-server-tls)"
  # Single quotes: the variables expand inside vault-0, not here.
  # shellcheck disable=SC2016
  vaddr="$(kubectl -n vault exec vault-0 -c vault -- sh -c 'printf "%s %s" "$VAULT_ADDR" "${VAULT_CACERT:-}"' 2>/dev/null || true)"
  case "$vaddr" in
    "https://127.0.0.1:8200 /"*) ;;
    *) fail "vault-0 has VAULT_ADDR/VAULT_CACERT '${vaddr:-unknown}', expected https://127.0.0.1:8200 and a CA file (idp-gitops platform/vault/values.yaml)" ;;
  esac
  # The Service name VSO, portal-api and idp-operator use: certificate SAN and chain verified.
  if verr="$(kubectl -n vault exec vault-0 -c vault -- sh -c 'VAULT_ADDR=https://vault.vault.svc.cluster.local:8200 vault status' 2>&1 >/dev/null)"; then
    pass "Vault serves TLS verified against the in-cluster CA (127.0.0.1 and vault.vault.svc.cluster.local)"
  else
    fail "TLS to https://vault.vault.svc.cluster.local:8200 failed verification or Vault is not unsealed: $(printf '%s' "$verr" | grep -v '^$' | head -n 3 | tr '\n' ' ')"
  fi
  # The served certificate must be the one in the Secret: after a renewal, a failed tls-reload
  # SIGHUP leaves Vault on the old one (still valid and CA-signed, so the check above passes). The
  # pod has no openssl, so this pins the Secret's leaf (first PEM block of tls.crt) as the ONLY
  # trusted root: Go accepts a root identical to the served leaf and rejects any other certificate,
  # even one from the same CA. Retries cover the kubelet's Secret refresh plus the sidecar's 60 s
  # poll right after a renewal.
  # shellcheck disable=SC2016
  LEAF_CHECK='f=/tmp/verify-served-leaf.pem
awk "/-BEGIN CERTIFICATE-/{n++} n==1" /vault/userconfig/vault-server-tls/tls.crt >"$f" || exit 1
VAULT_CACERT="$f" vault status >/dev/null 2>&1
rc=$?
rm -f "$f"
exit "$rc"'
  deadline=$((SECONDS + 180))
  until kubectl -n vault exec vault-0 -c vault -- sh -c "$LEAF_CHECK" >/dev/null 2>&1; do
    [ "$SECONDS" -ge "$deadline" ] \
      && fail "Vault serves a different certificate than Secret vault/vault-server-tls for 180s: the tls-reload sidecar did not reload it (kubectl -n vault logs vault-0 -c tls-reload; a human may run kubectl -n vault delete pod vault-0; idp-gitops workloads/vault/README.md, \"TLS listener\")"
    info "served certificate differs from the Secret (renewal in progress?), retrying"
    sleep "$INTERVAL"
  done
  pass "Vault serves the current certificate from Secret vault/vault-server-tls (reload works)"
  # Plain HTTP must not be served: Vault's TLS listener answers 400 "Client sent an HTTP request to
  # an HTTPS server", so the CLI exits non-zero.
  if pout="$(kubectl -n vault exec vault-0 -c vault -- sh -c 'VAULT_ADDR=http://127.0.0.1:8200 vault status' 2>&1)"; then
    fail "Vault answered plain HTTP on 127.0.0.1:8200: the listener is not TLS-only (tls_disable set?)"
  fi
  case "$pout" in
    *"HTTP request to an HTTPS server"*) pass "plain HTTP is refused (400: HTTP request to an HTTPS server)" ;;
    *) pass "plain HTTP is refused ($(printf '%s' "$pout" | grep -v '^$' | head -n 1))" ;;
  esac

  # Only checks that the key exists and is not empty: the template never outputs the value.
  info "waiting up to 180s for Secret vault-demo/hello (synced by VSO from kv/vault-demo/hello)"
  deadline=$((SECONDS + 180))
  while :; do
    has="$(kubectl -n vault-demo get secret hello -o go-template='{{with .data}}{{if .message}}yes{{end}}{{end}}' 2>/dev/null || true)"
    [ "$has" = yes ] && break
    [ "$SECONDS" -ge "$deadline" ] \
      && fail "Secret vault-demo/hello with key message did not appear after 180s (kubectl -n vault-demo describe vaultstaticsecret; kubectl -n vault get jobs; docs/vault.md)"
    info "Secret vault-demo/hello not synced yet, retrying"
    sleep "$INTERVAL"
  done
  pass "VSO synced Secret vault-demo/hello (key message present, value not shown)"
else
  skip "vault not deployed yet"
fi

# --- 9. monitoring ------------------------------------------------------------
step 9 "monitoring (Prometheus targets up, Grafana Available)"
if kubectl get applications.argoproj.io kube-prometheus-stack -n argocd >/dev/null 2>&1; then
  command -v jq >/dev/null 2>&1 || fail "jq not found on PATH (needed to read the Prometheus targets)"
  kubectl -n monitoring rollout status deployment/kube-prometheus-stack-grafana --timeout=180s >/dev/null \
    || fail "deployment kube-prometheus-stack-grafana in monitoring is not Available (kubectl -n monitoring describe pod -l app.kubernetes.io/name=grafana; Secret monitoring/grafana-admin missing? run ./scripts/bootstrap-secrets.sh)"
  # Prometheus is never exposed and its image is distroless (no shell, no wget), so ask it through
  # `kubectl port-forward`. Like `kubectl exec` it goes through the API server and the kubelet, not the
  # pod network, so the default-deny policy does not apply (the API server's service proxy would be
  # dropped: private GKE connects through konnectivity in kube-system).
  command -v curl >/dev/null 2>&1 || fail "curl not found on PATH (needed to read the Prometheus targets)"
  prom_targets() {
    local port="${PROM_PF_PORT:-19090}" pid out=""
    kubectl -n monitoring port-forward pod/prometheus-kube-prometheus-stack-prometheus-0 "$port:9090" >/dev/null 2>&1 &
    pid=$!
    for _ in 1 2 3 4 5; do
      out="$(curl -fsS -m 5 "http://127.0.0.1:$port/api/v1/targets?state=active" 2>/dev/null)" && break
      out=""
      sleep 1
    done
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    printf '%s' "$out"
  }
  info "waiting up to 300s for Prometheus to scrape its targets"
  deadline=$((SECONDS + 300))
  while :; do
    targets="$(prom_targets)"
    total="$(jq -r '.data.activeTargets | length' <<<"$targets" 2>/dev/null || echo 0)"
    down="$(jq -r '[.data.activeTargets[] | select(.health != "up")] | length' <<<"$targets" 2>/dev/null || echo 1)"
    [ "${total:-0}" -ge 5 ] && [ "${down:-1}" -eq 0 ] && break
    if [ "$SECONDS" -ge "$deadline" ]; then
      jq -r '.data.activeTargets[]? | select(.health != "up") | "    down: \(.scrapePool) \(.lastError)"' <<<"$targets" 2>/dev/null | head -n 10 >&2 || true
      fail "Prometheus has ${total:-0} active targets, ${down:-?} not up after 300s (kubectl -n monitoring get pods; kubectl -n monitoring logs -l app.kubernetes.io/name=prometheus)"
    fi
    info "targets: ${total:-0} active, ${down:-?} not up, retrying"
    sleep "$INTERVAL"
  done
  pass "Prometheus scrapes $total targets, all up; Grafana Available (reached over Tailscale only)"
else
  skip "kube-prometheus-stack not deployed yet"
fi
