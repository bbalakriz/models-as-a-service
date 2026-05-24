#!/usr/bin/env bash
# fix gateway-default-auth deny rule that blocks configured model routes
#
# maas-controller creates gateway-default-auth with a deny-unconfigured-models rule
# using operator "eq" on method __deny_unconfigured_models__. authorino requires
# all merged authorization rules to pass, so normal POST/GET requests fail with 403
# even when subscription and auth policy are correct.
#
# replace with neq so configured routes (normal http methods) are allowed.
# unconfigured routes still get method rewritten to the sentinel by the gateway.
#
set -euo pipefail

GATEWAY_NS="${MAAS_GATEWAY_NS:-openshift-ingress}"

if ! oc get authpolicy gateway-default-auth -n "${GATEWAY_NS}" &>/dev/null; then
  echo "    gateway-default-auth not found yet, skipping"
  exit 0
fi

echo "==> patching gateway-default-auth authorization rule"
oc patch authpolicy gateway-default-auth -n "${GATEWAY_NS}" --type=json -p='[
  {"op":"replace","path":"/spec/defaults/rules/authorization","value":{"allow-configured-models":{"metrics":false,"patternMatching":{"patterns":[{"operator":"neq","selector":"context.request.http.method","value":"__deny_unconfigured_models__"}]},"priority":0}}}
]'
echo "    gateway auth patched"
