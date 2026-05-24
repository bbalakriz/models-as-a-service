#!/usr/bin/env bash
# one-click install script for rhoai 3.4 model-as-a-service
# reproduces the full cluster setup from the gitops manifests in this repo
#
# usage:
#   1. edit values.env with your cluster-specific values
#   2. create required secrets before running:
#        01-prereqs/secrets/cert-manager-aws-creds.yaml.example
#        01-prereqs/secrets/cert-manager-zerossl-creds.yaml.example
#        07-keycloak/secrets.yaml.example
#        10-maas-db/secret.yaml.example
#   3. run: ./install.sh
#
# requires: oc (logged in as cluster-admin), envsubst (gettext package), bash >= 4

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# ── load cluster values ──────────────────────────────────────────────────────
if [[ ! -f values.env ]]; then
  echo "error: values.env not found - copy and edit the template"
  exit 1
fi
# shellcheck source=values.env
set -a
source values.env
set +a

# ── pre-flight ────────────────────────────────────────────────────────────────
echo "==> pre-flight checks"
if ! oc whoami &>/dev/null; then
  echo "error: not logged in. run 'oc login' first."
  exit 1
fi
echo "    cluster: $(oc whoami --show-server)"
echo "    user:    $(oc whoami)"

# ── helpers ───────────────────────────────────────────────────────────────────

wait_csv() {
  local ns=$1 csv=$2 i=0
  echo "    waiting for csv $csv in $ns ..."
  until oc get csv "$csv" -n "$ns" -o jsonpath='{.status.phase}' 2>/dev/null | grep -q "^Succeeded$"; do
    sleep 15
    (( i++ ))
    if (( i > 80 )); then
      echo "    timeout waiting for csv $csv"; exit 1
    fi
  done
  echo "    csv $csv ready"
}

approve_install_plans() {
  local ns=$1
  echo "    approving pending install plans in $ns ..."
  for ip in $(oc get installplan -n "$ns" -o jsonpath='{.items[?(@.spec.approved==false)].metadata.name}' 2>/dev/null); do
    oc patch installplan "$ip" -n "$ns" --type=merge -p '{"spec":{"approved":true}}'
    echo "    approved: $ip"
  done
}

wait_deploy() {
  local ns=$1 name=$2
  echo "    waiting for deployment/$name in $ns ..."
  oc rollout status "deployment/$name" -n "$ns" --timeout=10m
}

wait_condition() {
  local resource=$1 name=$2 ns=$3 jsonpath=$4 expected=$5 timeout_loops=${6:-60} i=0
  echo "    waiting for $resource/$name ($expected) ..."
  until oc get "$resource" "$name" -n "$ns" -o jsonpath="$jsonpath" 2>/dev/null | grep -q "$expected"; do
    sleep 15
    (( i++ ))
    if (( i > timeout_loops )); then
      echo "    timeout waiting for $resource/$name"; return 1
    fi
  done
}

check_secret() {
  local ns=$1 name=$2 example=$3
  if ! oc get secret "$name" -n "$ns" &>/dev/null; then
    echo "error: secret '$name' not found in namespace '$ns'"
    echo "       create it from: $example"
    exit 1
  fi
}

# ── step 1 – namespaces ───────────────────────────────────────────────────────
echo ""
echo "==> step 1: creating namespaces"
oc apply -f 01-prereqs/namespaces.yaml

# ── step 2 – secrets prerequisite check ──────────────────────────────────────
echo ""
echo "==> step 2: checking required pre-secrets"
check_secret cert-manager-operator cert-manager-aws-creds     "01-prereqs/secrets/cert-manager-aws-creds.yaml.example"
check_secret cert-manager-operator cert-manager-zerossl-creds "01-prereqs/secrets/cert-manager-zerossl-creds.yaml.example"
echo "    all pre-secrets found"

# ── step 3 – operators ────────────────────────────────────────────────────────
echo ""
echo "==> step 3: installing operators"

oc apply -f 02-operators/cert-manager/operatorgroup.yaml
oc apply -f 02-operators/cert-manager/subscription.yaml

oc apply -f 02-operators/keycloak/operatorgroup.yaml
oc apply -f 02-operators/keycloak/subscription.yaml

oc apply -f 02-operators/nfd/operatorgroup.yaml
oc apply -f 02-operators/nfd/subscription.yaml

oc apply -f 02-operators/nvidia-gpu/operatorgroup.yaml
oc apply -f 02-operators/nvidia-gpu/subscription.yaml

oc apply -f 02-operators/rhoai/operatorgroup.yaml
oc apply -f 02-operators/rhoai/subscription.yaml

oc apply -f 02-operators/rhcl/subscriptions.yaml

# servicemeshoperator3 and rhcl-operator are Manual approval - wait then approve
echo "    waiting 45s for install plans to appear ..."
sleep 45
approve_install_plans openshift-operators

echo "    waiting for all csvs (this takes several minutes) ..."
wait_csv cert-manager-operator cert-manager-operator.v1.19.0
wait_csv keycloak               rhbk-operator.v26.4.12-opr.1
wait_csv openshift-nfd          nfd.4.20.0-202605111726
wait_csv nvidia-gpu-operator    gpu-operator-certified.v26.3.1
wait_csv redhat-ods-operator    rhods-operator.3.4.0
wait_csv openshift-operators    servicemeshoperator3.v3.3.3
wait_csv openshift-operators    rhcl-operator.v1.3.3
wait_csv openshift-operators    authorino-operator.v1.3.0
wait_csv openshift-operators    limitador-operator.v1.3.0

# ── step 4 – cert-manager issuers and certificates ───────────────────────────
echo ""
echo "==> step 4: configuring cert-manager"
envsubst < 03-cert-manager/clusterissuers.yaml | oc apply -f -
envsubst < 03-cert-manager/certificates.yaml   | oc apply -f -

echo "    waiting for wildcard ingress cert ..."
i=0
until oc get certificate cert-manager-ingress-cert -n openshift-ingress \
      -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null \
      | grep -q "^True$"; do
  sleep 20; (( i++ ))
  if (( i > 90 )); then echo "    warning: cert not ready in time - check cert-manager"; break; fi
done

echo "    patching ingress controller to use cert-manager-ingress-cert ..."
oc patch ingresscontroller default -n openshift-ingress-operator \
  --type=merge \
  -p '{"spec":{"defaultCertificate":{"name":"cert-manager-ingress-cert"}}}'

echo "    patching api server to use cert-manager-api-cert ..."
oc patch apiserver cluster --type=merge \
  -p "{\"spec\":{\"servingCerts\":{\"namedCertificates\":[{\"names\":[\"${API_DOMAIN}\"],\"servingCertificate\":{\"name\":\"cert-manager-api-cert\"}}]}}}"

# ── step 5 – node feature discovery ──────────────────────────────────────────
echo ""
echo "==> step 5: creating nfd instance"
oc apply -f 04-nfd/nfd-instance.yaml
wait_condition nodefeaturediscovery nfd-instance openshift-nfd \
  '{.status.conditions[?(@.type=="Available")].status}' "True" 40 || \
  echo "    warning: nfd status check timed out - check manually"

# ── step 6 – gpu cluster policy ───────────────────────────────────────────────
echo ""
echo "==> step 6: creating gpu cluster policy"
oc apply -f 05-gpu/cluster-policy.yaml

# ── step 7 – rhoai ────────────────────────────────────────────────────────────
echo ""
echo "==> step 7: configuring rhoai"

oc apply -f 06-rhoai/dsci.yaml
echo "    waiting for dsci ..."
i=0
until oc get dscinitializations default-dsci \
      -o jsonpath='{.status.phase}' 2>/dev/null | grep -q "^Ready$"; do
  sleep 15; (( i++ ))
  if (( i > 60 )); then echo "timeout waiting for dsci"; exit 1; fi
done

oc apply -f 06-rhoai/dsc.yaml
echo "    waiting for dsc/kserve to be ready (up to 15 minutes) ..."
i=0
until oc get datasciencecluster default-dsc \
      -o jsonpath='{.status.conditions[?(@.type=="KserveReady")].status}' 2>/dev/null \
      | grep -q "^True$"; do
  sleep 20; (( i++ ))
  if (( i > 60 )); then echo "timeout waiting for dsc/kserve"; exit 1; fi
done

envsubst < 06-rhoai/hardware-profiles.yaml | oc apply -f -
oc apply -f 06-rhoai/odhdashboardconfig.yaml

# ── step 8 – keycloak / sso ──────────────────────────────────────────────────
echo ""
echo "==> step 8: deploying keycloak"

check_secret keycloak keycloak-pgsql-user    "07-keycloak/secrets.yaml.example"
check_secret keycloak keycloak-tls           "07-keycloak/secrets.yaml.example"
check_secret keycloak keycloak-initial-admin "07-keycloak/secrets.yaml.example"

oc apply -f 07-keycloak/pvc.yaml
oc apply -f 07-keycloak/pgsql-service.yaml
oc apply -f 07-keycloak/pgsql-deployment.yaml
wait_deploy keycloak keycloak-pgsql

envsubst < 07-keycloak/keycloak.yaml | oc apply -f -
echo "    waiting for keycloak ..."
i=0
until oc get keycloak keycloak -n keycloak \
      -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null \
      | grep -q "^True$"; do
  sleep 20; (( i++ ))
  if (( i > 60 )); then echo "timeout waiting for keycloak"; exit 1; fi
done

# ── step 9 – kuadrant ─────────────────────────────────────────────────────────
echo ""
echo "==> step 9: creating kuadrant instance"
oc apply -f 08-kuadrant/kuadrant.yaml
echo "    waiting for kuadrant (authorino + limitador) ..."
i=0
until oc get kuadrant kuadrant -n kuadrant-system \
      -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null \
      | grep -q "^True$"; do
  sleep 15; (( i++ ))
  if (( i > 60 )); then echo "timeout waiting for kuadrant"; exit 1; fi
done

# ── step 10 – maas inference gateway ──────────────────────────────────────────
echo ""
echo "==> step 10: creating maas inference gateway"
oc apply -f 09-maas-gateway/gw-options-configmap.yaml
envsubst < 09-maas-gateway/gateway.yaml | oc apply -f -
envsubst < 09-maas-gateway/route.yaml | oc apply -f -

echo "    waiting for gateway to be programmed ..."
i=0
until oc get gateway maas-default-gateway -n openshift-ingress \
      -o jsonpath='{.status.conditions[?(@.type=="Programmed")].status}' 2>/dev/null \
      | grep -q "^True$"; do
  sleep 10; (( i++ ))
  if (( i > 60 )); then echo "    warning: gateway not programmed in time - check manually"; break; fi
done

# ── step 11 – maas postgresql api-key database ────────────────────────────────
echo ""
echo "==> step 11: deploying maas postgresql"
check_secret redhat-ods-applications postgresql "10-maas-db/secret.yaml.example"

oc apply -f 10-maas-db/pvc.yaml
oc apply -f 10-maas-db/service.yaml
oc apply -f 10-maas-db/deploymentconfig.yaml

echo "    waiting for postgresql ..."
oc rollout status deploymentconfig/postgresql -n redhat-ods-applications --timeout=5m || \
  echo "    warning: postgresql rollout check timed out - verify manually"

# ── step 12 – maas tenant ─────────────────────────────────────────────────────
echo ""
echo "==> step 12: setting up maas-tnb tenant"
oc apply -f 11-maas-tenant/namespace-labels.yaml
envsubst < 11-maas-tenant/pvc-model.yaml         | oc apply -f -
envsubst < 11-maas-tenant/llminferenceservice.yaml | oc apply -f -

# ── step 13 – authorino tls for maas-api ──────────────────────────────────────
echo ""
echo "==> step 13: configuring authorino tls (required for maas api key auth)"
bash 13-maas-postinstall/setup-authorino-tls.sh

# ── step 14 – maas access policies ────────────────────────────────────────────
echo ""
echo "==> step 14: applying maas access policies (subscription + auth policy)"
oc apply -f 12-maas-access/

echo "    waiting for maas access crs to become active ..."
i=0
until oc get maasauthpolicy maas-tnb-admin-access -n models-as-a-service \
      -o jsonpath='{.status.phase}' 2>/dev/null | grep -q "^Active$"; do
  sleep 10; (( i++ ))
  if (( i > 30 )); then echo "    warning: maas auth policy not active in time"; break; fi
done

# ── step 15 – gateway auth fix ────────────────────────────────────────────────
echo ""
echo "==> step 15: fixing gateway default auth policy"
bash 13-maas-postinstall/fix-gateway-auth.sh

# ── step 16 – maas access tests ─────────────────────────────────────────────────
echo ""
echo "==> step 16: running maas access test suite"
bash 13-maas-postinstall/test-maas-access.sh

# ── done ──────────────────────────────────────────────────────────────────────
echo ""
echo "============================================================"
echo "  installation complete"
echo "============================================================"
echo ""
echo "  rhoai dashboard : https://rh-ai.${BASE_DOMAIN}"
echo "  keycloak sso    : https://sso.${BASE_DOMAIN}"
echo "  maas gateway    : ${MAAS_URL:-https://maas.${BASE_DOMAIN}}"
echo ""
echo "next steps:"
echo "  1. load qwen2-1.5b model weights into maas-pvc (path: qwen2-1-5b/)"
echo "  2. create a data connection in rhoai dashboard for the maas-tnb project"
echo "  3. update the opendatahub.io/connections annotation in"
echo "     11-maas-tenant/llminferenceservice.yaml with the generated secret name"
echo "  4. set serving.kserve.io/stop: \"false\" and re-apply to start the service"
echo "  5. create an api key in rhoai dashboard (gen ai studio > api keys)"
echo "  6. test inference:"
echo "       curl -H \"Authorization: Bearer sk-oai-...\" \\"
echo "         ${MAAS_URL:-https://maas.${BASE_DOMAIN}}/maas-tnb/maas-tnb/v1/completions \\"
echo "         -H \"Content-Type: application/json\" \\"
echo "         -d '{\"model\":\"maas-tnb\",\"prompt\":\"hello\",\"max_tokens\":5}'"
echo ""
