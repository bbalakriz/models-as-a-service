#!/usr/bin/env bash
# configure authorino for outbound tls to maas-api (required for api key validation)
#
# per RHOAI 3.4 docs:
#   https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.4/html/govern_llm_access_with_models-as-a-service/
#
# upstream reference:
#   https://github.com/opendatahub-io/models-as-a-service/blob/main/scripts/setup-authorino-tls.sh
#
set -euo pipefail

NAMESPACE="${AUTHORINO_NAMESPACE:-kuadrant-system}"

echo "==> configuring authorino tls in ${NAMESPACE}"

echo "    annotating authorino service for serving cert ..."
oc annotate service authorino-authorino-authorization \
  -n "${NAMESPACE}" \
  service.beta.openshift.io/serving-cert-secret-name=authorino-server-cert \
  --overwrite

echo "    enabling tls listener on authorino cr ..."
oc patch authorino authorino -n "${NAMESPACE}" --type=merge --patch '
{
  "spec": {
    "listener": {
      "tls": {
        "enabled": true,
        "certSecretRef": {
          "name": "authorino-server-cert"
        }
      }
    }
  }
}'

echo "    setting ssl env vars and mounting openshift service ca ..."
oc -n "${NAMESPACE}" set env deployment/authorino \
  SSL_CERT_FILE=/etc/ssl/certs/openshift-service-ca/service-ca-bundle.crt \
  REQUESTS_CA_BUNDLE=/etc/ssl/certs/openshift-service-ca/service-ca-bundle.crt

# the upstream script only sets env vars; on this cluster the ca bundle path
# also needs a volume mount or authorino cannot validate maas-api tls certs
oc patch deployment authorino -n "${NAMESPACE}" --type=json -p='[
  {"op":"add","path":"/spec/template/spec/containers/0/volumeMounts/-","value":{"name":"openshift-service-ca","mountPath":"/etc/ssl/certs/openshift-service-ca","readOnly":true}},
  {"op":"add","path":"/spec/template/spec/volumes/-","value":{"name":"openshift-service-ca","configMap":{"name":"openshift-service-ca.crt","items":[{"key":"service-ca.crt","path":"service-ca-bundle.crt"}]}}}
]' 2>/dev/null || true

oc rollout status deployment/authorino -n "${NAMESPACE}" --timeout=120s
echo "    authorino tls configured"
