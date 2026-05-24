# rhoai 3.4 model-as-a-service gitops package

one-click reproducible setup for the model-as-a-service (maas) stack on
red hat openshift ai 3.4. all manifests are sourced directly from the
live cluster.

---

## what this installs

| layer | component | namespace |
|-------|-----------|-----------|
| tls | cert-manager + zerossl/letsencrypt clusterissuers | cert-manager-operator |
| auth | red hat build of keycloak (rhbk) + postgres | keycloak |
| gpu | node feature discovery (nfd) | openshift-nfd |
| gpu | nvidia gpu operator + cluster policy | nvidia-gpu-operator |
| ai platform | red hat openshift ai (rhoai) 3.4 | redhat-ods-operator |
| ai platform | dscinitializations + datasciencecluster | redhat-ods-applications |
| ai platform | odhdashboardconfig (maas feature flags) | redhat-ods-applications |
| ai platform | hardware profiles (nvidia-gpu) | redhat-ods-applications |
| connectivity | red hat connectivity link (kuadrant) stack | openshift-operators |
| connectivity | kuadrant cr (authorino + limitador) | kuadrant-system |
| inference gw | maas-default-gateway + gw-options configmap | openshift-ingress |
| maas db | postgresql 16 + api-key store | redhat-ods-applications |
| inference | llminferenceservice (qwen2-1.5b via vllm + llm-d) | maas-tnb |

### resources auto-created by controllers (not in this repo)

these are created automatically once the above is applied - do not manage manually:

- `data-science-gateway-class` GatewayClass - created by rhoai
- `data-science-gateway` Gateway - created by rhoai gatewayconfig
- `GatewayConfig/default-gateway` - created by rhoai dsci
- `Istio/openshift-gateway` - created by rhoai via sailoperator
- `Authorino` cr - created by kuadrant cr
- `Limitador` cr - created by kuadrant cr
- `AuthPolicy/gateway-default-auth` - created by maas-controller
- `TokenRateLimitPolicy/gateway-default-deny` - created by maas-controller
- `HTTPRoute/maas-api-route` - created by maas-controller
- `AuthPolicy/maas-api-auth-policy` - created by maas-controller
- `ConfigMap/payload-processing-plugins` - created by maas-controller
- `AuthConfig` resources in kuadrant-system - created by authorino from authpolicies

---

## prerequisites

1. openshift 4.18+ cluster (aws, with gpu nodes in a dedicated availability zone)
2. `oc` cli logged in as cluster-admin
3. `envsubst` installed (part of the `gettext` package)
4. gpu nodes must exist with the `nvidia.com/gpu` taint and be in the zone
   matching `GPU_ZONE` in `values.env`

---

## quick start

### 1. configure cluster values

```bash
cp values.env values.env  # already exists - edit it
```

edit `values.env`:

```bash
BASE_DOMAIN=apps.ocp.<cluster>.<sandbox>.opentlc.com
API_DOMAIN=api.ocp.<cluster>.<sandbox>.opentlc.com
AWS_REGION=us-east-2
AWS_HOSTED_ZONE_ID=<your-route53-zone-id>
AWS_ACCESS_KEY_ID=<your-aws-access-key-id>
GPU_ZONE=us-east-2c
GPU_STORAGE_CLASS=gp3-zone-2c
```

### 2. create required secrets

these must exist before running install.sh. they contain credentials and are
not stored in this repo.

**cert-manager aws credentials** (in `cert-manager-operator` namespace):
```bash
cp 01-prereqs/secrets/cert-manager-aws-creds.yaml.example /tmp/cert-manager-aws-creds.yaml
# edit /tmp/cert-manager-aws-creds.yaml - fill in aws_secret_access_key
oc apply -f /tmp/cert-manager-aws-creds.yaml
```

**cert-manager zerossl credentials** (in `cert-manager-operator` namespace):
```bash
cp 01-prereqs/secrets/cert-manager-zerossl-creds.yaml.example /tmp/cert-manager-zerossl-creds.yaml
# edit /tmp/cert-manager-zerossl-creds.yaml - fill in zerossl_hmac_key
oc apply -f /tmp/cert-manager-zerossl-creds.yaml
```

**keycloak secrets** (in `keycloak` namespace):
```bash
cp 07-keycloak/secrets.yaml.example /tmp/keycloak-secrets.yaml
# edit /tmp/keycloak-secrets.yaml - fill in passwords and tls cert
oc apply -f /tmp/keycloak-secrets.yaml
```

**maas postgresql secret** (in `redhat-ods-applications` namespace):
```bash
cp 10-maas-db/secret.yaml.example /tmp/maas-db-secret.yaml
# edit /tmp/maas-db-secret.yaml - fill in database-password
oc apply -f /tmp/maas-db-secret.yaml
```

### 3. run the installer

```bash
chmod +x install.sh
./install.sh
```

total install time is approximately 30-45 minutes depending on operator pull times.

---

## post-install: start the inference service

the llminferenceservice is created in a stopped state (`serving.kserve.io/stop: "true"`).
before starting it you need to:

**a. load model weights into the pvc**

```bash
# create a debug pod that mounts the pvc, then copy model weights
oc debug -n maas-tnb --image=registry.redhat.io/ubi9/ubi:latest -- bash
# inside the pod: mkdir -p /mnt/models/qwen2-1-5b and copy weights
```

or use the rhoai dashboard workbench / a data download job.

**b. create a data connection**

in the rhoai dashboard:
- go to Data Science Projects > maas-tnb > Data Connections > Add Data Connection
- note the auto-generated secret name (e.g. `secret-abc123`)

**c. update and start the service**

edit `11-maas-tenant/llminferenceservice.yaml`:
- replace `secret-wre1s7` with the real data connection secret name
- change `serving.kserve.io/stop: "true"` to `"false"`

then re-apply:
```bash
source values.env
envsubst < 11-maas-tenant/llminferenceservice.yaml | oc apply -f -
```

---

## directory structure

```
.
├── values.env                         cluster-specific variables
├── install.sh                         master install script
├── 01-prereqs/
│   ├── namespaces.yaml                all required namespaces
│   └── secrets/
│       ├── cert-manager-aws-creds.yaml.example
│       └── cert-manager-zerossl-creds.yaml.example
├── 02-operators/
│   ├── cert-manager/                  cert-manager operator (stable-v1)
│   ├── keycloak/                      rhbk operator (stable-v26.4)
│   ├── nfd/                           node feature discovery (stable)
│   ├── nvidia-gpu/                    gpu operator certified (v26.3)
│   ├── rhoai/                         rhoai operator (stable-3.4)
│   └── rhcl/                          rhcl + sail + authorino + limitador + dns
├── 03-cert-manager/
│   ├── clusterissuers.yaml            zerossl + letsencrypt clusterissuers
│   └── certificates.yaml             wildcard ingress cert + api server cert
├── 04-nfd/
│   └── nfd-instance.yaml             nfd worker configuration
├── 05-gpu/
│   └── cluster-policy.yaml           nvidia gpu operator cluster policy
├── 06-rhoai/
│   ├── dsci.yaml                      dscinitialization (global platform config)
│   ├── dsc.yaml                       datasciencecluster (component enablement)
│   ├── odhdashboardconfig.yaml        dashboard feature flags (maas ui)
│   └── hardware-profiles.yaml        nvidia-gpu hardware profile
├── 07-keycloak/
│   ├── pvc.yaml                       postgres data pvc (50gi)
│   ├── pgsql-service.yaml             postgres service
│   ├── pgsql-deployment.yaml          postgres 16 deployment
│   ├── keycloak.yaml                  rhbk keycloak cr
│   └── secrets.yaml.example          credential templates
├── 08-kuadrant/
│   └── kuadrant.yaml                 kuadrant cr (spawns authorino + limitador)
├── 09-maas-gateway/
│   ├── gw-options-configmap.yaml     gateway infrastructure options
│   ├── gateway.yaml                  maas-default-gateway (openshift-default class)
│   └── route.yaml                    external route -> MAAS_URL
├── 10-maas-db/
│   ├── pvc.yaml                       postgres data pvc (7gi)
│   ├── service.yaml                   postgres service
│   ├── deploymentconfig.yaml          postgres 16 dc + maas-db-config configmap
│   └── secret.yaml.example           credential template
└── 11-maas-tenant/
    ├── namespace-labels.yaml          rhoai label for maas-tnb namespace
    ├── pvc-model.yaml                 maas-pvc (model weights, zone-pinned) + storage pvc
    └── llminferenceservice.yaml       qwen2-1.5b inference service (stopped by default)
├── 12-maas-access/
    ├── maas-subscription.yaml         token quotas per group (admin-subscription)
    └── maas-auth-policy.yaml          gateway access authorization (matching groups)
└── 13-maas-postinstall/
    ├── setup-authorino-tls.sh         authorino outbound tls to maas-api (required)
    ├── fix-gateway-auth.sh            patch gateway-default-auth deny rule
    └── test-maas-access.sh            post-install access test suite (external MAAS_URL)
```

---

## key design notes

**maas gateway authentication flow**

```
client -> maas-default-gateway (openshift-ingress)
            |
            v authorino (kuadrant-system)
              - Bearer sk-oai-* tokens: validated via maas-api /internal/v1/api-keys/validate
              - openshift tokens: validated via kubernetes tokenreview
            |
            v limitador (kuadrant-system)
              - deny-all-by-default rate limit (0/min) for non-maas paths
              - per-model rate limits applied by AuthPolicy on httproutes
```

**why maas-default-gateway uses openshift-default gatewayclass**

the `openshift-default` gatewayclass (created by rhoai via sail/istio) provides
the backing envoy/istio deployment. the `data-science-gateway-class` is a
separate rhoai-internal class used for the ai dashboard. the maas inference
gateway intentionally uses `openshift-default` to get kuadrant policy attachment.

**cert rotation**

certs are renewed automatically by cert-manager 360h before expiry.
the ingress controller and api server patches (step 4) are one-time operations;
secret updates are picked up automatically by openshift.

**gpu zone pinning**

model pvcs use `${GPU_STORAGE_CLASS}` (default `gp3-zone-2c`) which is an ebs
csi storageclass locked to a single az. this ensures the pvc lands on the same
node as the gpu pod. if your gpu nodes span multiple zones, adjust
`GPU_STORAGE_CLASS` and `GPU_ZONE` accordingly or use a shared storage solution.

**maas access (rhoai 3.4 docs)**

per the [govern llm access with maas](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.4/html/govern_llm_access_with_models-as-a-service/) guide, each model needs both:

1. `MaaSSubscription` in `models-as-a-service` (token quotas, bound to api keys)
2. `MaaSAuthPolicy` with the same `spec.subjects.groups` as the subscription owner groups

api keys (`sk-oai-*`) snapshot group membership at creation time. create keys
via the rhoai dashboard (gen ai studio > api keys), not by calling maas-api directly.

install step 13 configures authorino outbound tls so authorino can call
`maas-api:8443/internal/v1/api-keys/validate`. without this, valid keys return 403.

install step 15 patches `gateway-default-auth` so configured model routes are not
blocked by the default `deny-unconfigured-models` rule.

**external MAAS_URL**

set `MAAS_URL` in `values.env` (default `https://maas.${BASE_DOMAIN}`). install
creates an openshift route at that hostname pointing to `maas-default-gateway`.
step 16 runs `13-maas-postinstall/test-maas-access.sh` against that external url.
