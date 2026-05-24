#!/usr/bin/env bash
# post-install maas access test suite (runs against external MAAS_URL)
#
# per RHOAI 3.4 docs:
#   curl -H "Authorization: Bearer sk-oai-..." ${MAAS_URL}/v1/models
#   curl -H "Authorization: Bearer sk-oai-..." ${MAAS_URL}/<ns>/<model>/v1/completions
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
cd "${ROOT_DIR}"

# shellcheck source=values.env
set -a
source values.env
set +a

MAAS_URL="${MAAS_URL:-https://maas.${BASE_DOMAIN}}"
MODEL_NS="${MAAS_MODEL_NAMESPACE:-maas-tnb}"
MODEL_NAME="${MAAS_MODEL_NAME:-maas-tnb}"
INFERENCE_PATH="/${MODEL_NS}/${MODEL_NAME}/v1/completions"

CURL="${CURL:-/usr/bin/curl}"
pass=0
fail=0
skip=0

check() {
  local name="$1" expect="$2" actual="$3" body="${4:-}"
  if [[ "$actual" == "$expect" ]]; then
    echo "PASS  $name  (HTTP $actual)"
    pass=$((pass + 1))
  else
    echo "FAIL  $name  (expected HTTP $expect, got $actual)"
    [[ -n "$body" ]] && echo "      body: $(echo "$body" | head -c 300)"
    fail=$((fail + 1))
  fi
}

skip_test() {
  echo "SKIP  $1"
  skip=$((skip + 1))
}

echo "==> maas access test suite"
echo "    MAAS_URL: ${MAAS_URL}"

# ensure gateway auth fix is applied (maas-controller may revert it)
bash "${SCRIPT_DIR}/fix-gateway-auth.sh"

echo "    waiting for external route ..."
i=0
until oc get route maas-default-gateway -n openshift-ingress \
      -o jsonpath='{.status.ingress[0].host}' 2>/dev/null | grep -q .; do
  sleep 5; (( i++ ))
  if (( i > 24 )); then
    echo "error: maas route not ready"; exit 1
  fi
done

route_host="$(oc get route maas-default-gateway -n openshift-ingress -o jsonpath='{.status.ingress[0].host}')"
echo "    route host: ${route_host}"

echo ""
echo "========================================"
echo " MaaS access tests (external)"
echo "========================================"
echo ""

# 1. gateway reachable (no auth)
code=$("${CURL}" -sk -o /tmp/maas-t1.txt -w "%{http_code}" "${MAAS_URL}/v1/models")
check "no auth on /v1/models" "401" "$code" "$(cat /tmp/maas-t1.txt)"

# 2. create api key for tests (internal maas-api; gateway oc token path needs subscription fix)
echo "    creating test api key ..."
API_KEY=""
if oc get deployment maas-api -n redhat-ods-applications &>/dev/null; then
  oc port-forward -n redhat-ods-applications svc/maas-api 18444:8443 >/dev/null 2>&1 &
  pf_pid=$!
  sleep 3
  username="$(oc whoami)"
  resp=$("${CURL}" -sk -X POST "https://127.0.0.1:18444/v1/api-keys" \
    -H "X-MaaS-Username: ${username}" \
    -H 'X-MaaS-Group: ["cluster-admins","system:authenticated"]' \
    -H "Content-Type: application/json" \
    -d "{\"name\":\"install-test-$(date +%s)\",\"subscriptionNamespace\":\"models-as-a-service\",\"subscription\":\"admin-subscription\",\"expiresInDays\":1}" \
    -w "\nHTTP:%{http_code}" 2>/dev/null || true)
  kill "${pf_pid}" 2>/dev/null || true
  wait "${pf_pid}" 2>/dev/null || true
  http_code="${resp##*HTTP:}"
  body="${resp%HTTP:*}"
  if [[ "$http_code" == "201" ]]; then
    API_KEY=$(python3 -c "import json,sys; print(json.loads(sys.argv[1]).get('key',''))" "$body" 2>/dev/null || true)
  fi
fi

if [[ -z "$API_KEY" ]]; then
  echo "error: could not create test api key"
  exit 1
fi
echo "    test key: ${API_KEY:0:24}..."

# 3. valid api key on /v1/models
code=$("${CURL}" -sk -o /tmp/maas-t3.txt -w "%{http_code}" \
  "${MAAS_URL}/v1/models" -H "Authorization: Bearer ${API_KEY}")
check "api key on /v1/models" "200" "$code" "$(cat /tmp/maas-t3.txt)"

# 4. openshift token on /v1/models
TOKEN="$(oc whoami -t)"
code=$("${CURL}" -sk -o /tmp/maas-t4.txt -w "%{http_code}" \
  "${MAAS_URL}/v1/models" -H "Authorization: Bearer ${TOKEN}")
check "oc token on /v1/models" "200" "$code" "$(cat /tmp/maas-t4.txt)"

# 5. invalid api key
code=$("${CURL}" -sk -o /tmp/maas-t5.txt -w "%{http_code}" \
  -X POST "${MAAS_URL}${INFERENCE_PATH}" \
  -H "Authorization: Bearer sk-oai-invalid" \
  -H "Content-Type: application/json" \
  -d "{\"model\":\"${MODEL_NAME}\",\"prompt\":\"hi\",\"max_tokens\":3}")
check "invalid api key on inference" "403" "$code" "$(cat /tmp/maas-t5.txt)"

# 6. inference (only if model is ready and not stopped)
model_ready=false
if oc get llminferenceservice "${MODEL_NAME}" -n "${MODEL_NS}" &>/dev/null; then
  stop_val="$(oc get llminferenceservice "${MODEL_NAME}" -n "${MODEL_NS}" \
    -o jsonpath='{.metadata.annotations.serving\.kserve\.io/stop}' 2>/dev/null || true)"
  ready_val="$(oc get llminferenceservice "${MODEL_NAME}" -n "${MODEL_NS}" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || true)"
  if [[ "$stop_val" != "true" && "$ready_val" == "True" ]]; then
    model_ready=true
  fi
fi

if [[ "$model_ready" == "true" ]]; then
  code=$("${CURL}" -sk -o /tmp/maas-t6.txt -w "%{http_code}" \
    -X POST "${MAAS_URL}${INFERENCE_PATH}" \
    -H "Authorization: Bearer ${API_KEY}" \
    -H "Content-Type: application/json" \
    -d "{\"model\":\"${MODEL_NAME}\",\"prompt\":\"Say hello in one word\",\"max_tokens\":5}")
  check "api key on inference" "200" "$code" "$(cat /tmp/maas-t6.txt)"
  if [[ "$code" == "200" ]]; then
    echo "      response: $(cat /tmp/maas-t6.txt | head -c 200)"
  fi
else
  skip_test "api key on inference (model not ready or still stopped)"
fi

echo ""
echo "Results: ${pass} passed, ${fail} failed, ${skip} skipped"

if (( fail > 0 )); then
  exit 1
fi
