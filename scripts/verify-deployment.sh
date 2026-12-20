#!/usr/bin/env bash
#
# Post-install verification for EKS deployments. Checks the things that fail
# SILENTLY — a NativeLink install can report "deployed" and still be broken, so
# each check targets a concrete failure mode rather than just counting pods.
#
#   ./scripts/verify-deployment.sh [namespace]
#
# Requires KUBECONFIG to point at the cluster, or --context passed through
# KUBECTL_ARGS. Optional env var for S3 write verification (tier "full"):
#   S3_BUCKET=$(terraform output -json s3 | jq -r .bucket) ../../scripts/verify-deployment.sh  # in examples/full

set -uo pipefail

NS="${1:-nativelink}"
extra_args=()
read -r -a extra_args <<<"${KUBECTL_ARGS:-}"
KUBECTL=(kubectl ${extra_args[@]+"${extra_args[@]}"} --namespace "$NS")

pass=0 fail=0 warn=0
ok()   { printf '  \033[32mPASS\033[0m  %s\n' "$1"; pass=$((pass+1)); }
bad()  { printf '  \033[31mFAIL\033[0m  %s\n' "$1"; fail=$((fail+1)); }
note() { printf '  \033[33mWARN\033[0m  %s\n' "$1"; warn=$((warn+1)); }
hdr()  { printf '\n\033[1m%s\033[0m\n' "$1"; }

hdr "Pods"
notready="$("${KUBECTL[@]}" get pods --no-headers 2>/dev/null \
  | awk '$3!="Running" && $3!="Completed" && $3!="Succeeded" {print $1" ("$3")"}')"
if [[ -z "$notready" ]]; then
  ok "every pod is Running or Completed"
else
  bad "pods not running:"; printf '        %s\n' $notready
fi

# CAS and the provisioner restarting a few times on a cold cluster is a known
# Redis DNS race and is benign (slow volume attach can stretch it to ~5);
# anything still climbing minutes later is not.
restarted=0
while read -r name restarts; do
  [[ -z "$name" ]] && continue
  (( restarts > 0 )) && restarted=1
  if   (( restarts == 0 )); then :
  elif (( restarts <= 5 )); then note "$name restarted ${restarts}x (cold-start Redis DNS race is expected here)"
  else bad "$name restarted ${restarts}x — not a cold-start race"
  fi
done < <("${KUBECTL[@]}" get pods --no-headers 2>/dev/null | awk '{print $1, $4}')
(( restarted == 0 )) && ok "no pod restarts"

hdr "CAS reachable over gRPC"
# An NLB publishes a DNS name, not an IP.
CAS_IP="$("${KUBECTL[@]}" get svc -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.status.loadBalancer.ingress[0].hostname}{"\n"}{end}' 2>/dev/null | awk '/-cas-lb /{print $2}')"
if [[ -n "$CAS_IP" ]]; then
  ok "CAS load balancer has an address: $CAS_IP"
  if command -v grpcurl >/dev/null 2>&1; then
    if grpcurl -plaintext -max-time 10 "$CAS_IP:50051" list >/dev/null 2>&1; then
      ok "CAS answers gRPC reflection on :50051"
    else
      note "CAS did not answer gRPC reflection (reflection may be off or LB is internal; not conclusive)"
    fi
  fi
else
  note "CAS Service has no load balancer address (expected when cas_load_balancer = \"none\" / ingress-only)"
fi

hdr "S3 is actually being written"
# A CAS whose IRSA role is wrong looks completely healthy until the first blob
# reaches S3.
if command -v aws >/dev/null 2>&1 && [[ -n "${S3_BUCKET:-}" ]]; then
  n="$(aws s3api list-objects-v2 --bucket "$S3_BUCKET" --max-keys 10 --no-paginate --query 'KeyCount' --output text 2>/dev/null || true)"
  if [[ "${n:-0}" =~ ^[0-9]+$ ]] && (( n > 0 )); then
    ok "bucket $S3_BUCKET holds objects (sampled $n)"
  else
    note "bucket $S3_BUCKET is empty (or these credentials cannot list it) — expected until a build runs"
  fi
else
  note "set S3_BUCKET (and have the AWS CLI authenticated) to check S3 writes"
fi

hdr "CAS store provider and IRSA"
cascm="$("${KUBECTL[@]}" get cm -o name 2>/dev/null | grep -- '-cas-config$' | head -1)"
if [[ -n "$cascm" ]]; then
  cfg="$("${KUBECTL[@]}" get "$cascm" -o jsonpath='{.data.cas\.json}' 2>/dev/null)"
  s3_n="$(grep -c 'NATIVE_LINK_AWS_S3_CAS_BUCKET' <<<"$cfg" || true)"
  if (( s3_n > 0 )); then
    ok "CAS config uses S3 ($s3_n store blocks)"
  else
    note "CAS config has no S3 store (filesystem tier, expected for tier mvp)"
  fi
else
  bad "no -cas-config ConfigMap found"
fi

role_arn="$("${KUBECTL[@]}" get sa nativelink -o jsonpath='{.metadata.annotations.eks\.amazonaws\.com/role-arn}' 2>/dev/null || true)"
if [[ -n "$role_arn" ]]; then
  ok "ServiceAccount nativelink assumes $role_arn"
  # EKS injects the web identity token only into pods created after the
  # annotation; a CAS pod without it fails every S3 call.
  token_file="$("${KUBECTL[@]}" get pods -l app.kubernetes.io/component=cas -o jsonpath='{.items[0].spec.containers[0].env[?(@.name=="AWS_WEB_IDENTITY_TOKEN_FILE")].value}' 2>/dev/null || true)"
  if [[ -n "$token_file" ]]; then
    ok "CAS pod has an IRSA web identity token"
  else
    bad "ServiceAccount has a role ARN, but the CAS pod has no AWS_WEB_IDENTITY_TOKEN_FILE — restart the CAS"
  fi
else
  note "ServiceAccount nativelink has no IRSA role (expected for tier mvp)"
fi

hdr "CAS log — the failures that do not crash the pod"
logs="$("${KUBECTL[@]}" logs -l app.kubernetes.io/component=cas --tail=400 --all-containers 2>/dev/null)"
s3_errors="AccessDenied|NoSuchBucket|InvalidAccessKeyId|ExpiredToken|WebIdentityErr|InvalidIdentityToken|UnknownIssuer"
if grep -qiE "$s3_errors" <<<"$logs"; then
  bad "CAS log contains $(grep -oiE "$s3_errors" <<<"$logs" | sort -u | tr '\n' ' ')— S3 access or IRSA is misconfigured"
else
  ok "no S3 auth errors in the CAS log"
fi

hdr "Scheduler and workers"
wp="$("${KUBECTL[@]}" get deploy -o name 2>/dev/null | grep -c worker-provisioner)"
if (( wp > 0 )); then
  ok "worker-provisioner is deployed"
  plog="$("${KUBECTL[@]}" logs -l app.kubernetes.io/component=worker-provisioner --tail=200 2>/dev/null)"
  if grep -qi "password missing\|invalid configuration\|connection refused" <<<"$plog"; then
    bad "provisioner cannot reach Postgres or Redis"
  else
    ok "provisioner has no connection errors"
  fi
  n="$("${KUBECTL[@]}" get pods -l app=nativelink-worker --no-headers 2>/dev/null | wc -l | tr -d ' ')"
  note "provisioned workers right now: $n (0 is correct while nothing is queued)"
else
  n="$("${KUBECTL[@]}" get pods -l app.kubernetes.io/component=worker --no-headers 2>/dev/null | wc -l | tr -d ' ')"
  (( n > 0 )) && ok "$n static worker pod(s)" || bad "no worker pods"
fi

hdr "Web stack"
webn="$("${KUBECTL[@]}" get deploy --no-headers 2>/dev/null | grep -c -- '-onprem' || true)"
if (( webn == 0 )); then
  note "no web stack deployed (tier mvp, or webOnPrem.enabled false)"
else
  for c in ui-onprem api-onprem etl-onprem; do
    d="$("${KUBECTL[@]}" get deploy --no-headers 2>/dev/null | awk -v c="$c" '$1 ~ c {print $1" "$2}')"
    [[ -n "$d" ]] && ok "$d" || bad "$c not found"
  done
fi

hdr "Monitoring"
apires="$(kubectl ${extra_args[@]+"${extra_args[@]}"} api-resources 2>/dev/null || true)"
if grep -q '^servicemonitors' <<<"$apires"; then
  sm="$(kubectl ${extra_args[@]+"${extra_args[@]}"} get servicemonitors.monitoring.coreos.com -A --no-headers 2>/dev/null | wc -l | tr -d ' ')"
  (( sm > 0 )) && ok "$sm ServiceMonitors registered" || bad "operator CRDs present but no ServiceMonitors rendered — features.monitoring off?"
else
  note "no ServiceMonitor CRD on this cluster (cluster_addons.monitoring off, or tier mvp)"
fi

hpa="$("${KUBECTL[@]}" get hpa --no-headers 2>/dev/null)"
if [[ -n "$hpa" ]]; then
  if grep -q "<unknown>" <<<"$hpa"; then
    bad "HPA targets read <unknown> — metrics-server is not serving metrics.k8s.io (cluster_addons.metrics_server off?)"
  else
    ok "HPA has live metrics: $(awk '{print $1}' <<<"$hpa" | tr '\n' ' ')"
  fi
else
  note "no HPA objects"
fi

printf '\n\033[1mSummary\033[0m  %d passed, %d failed, %d warnings\n' "$pass" "$fail" "$warn"
exit $(( fail > 0 ? 1 : 0 ))
