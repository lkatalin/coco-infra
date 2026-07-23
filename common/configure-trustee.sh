#!/bin/bash
set -e

# Configure Trustee for confidential containers.
# Creates TLS certs, TrusteeConfig, route, image signature verification,
# RVPS reference values (via veritas/coco-tools), and initdata.
#
# Works for both ARO and bare metal.
#
# Environment variables:
#   TRUSTEE_ENV      - rhdp or gen (default: gen)
#   TRUSTEE_DIR      - directory for trustee artifacts (default: ./trustee relative to caller)
#   PLATFORM         - azure or baremetal (required)
#   TEE_TYPE         - tdx or snp (default: tdx)
#   OCP_VERSION      - OCP version for baremetal (auto-detected if not set)
#   COCO_TOOLS_IMAGE - coco-tools container (default: coco-tools:latest)
#   XFAM_FEATURES    - space-separated xfam CPU features for TDX (default: x87 sse avx avx512 pkru amx)
#   MAX_CPU_COUNT    - max vCPU count for confidential VM (optional)

source "$(dirname "$0")/../common/helpers.sh"

TRUSTEE_ENV=${TRUSTEE_ENV:-"gen"}
TRUSTEE_DIR=${TRUSTEE_DIR:-"$(pwd)/trustee"}

# force lowercase
TRUSTEE_ENV=$(echo "$TRUSTEE_ENV" | tr '[:upper:]' '[:lower:]')

# validate
case "$TRUSTEE_ENV" in
  rhdp|gen)
    export TRUSTEE_ENV
    ;;
  *)
    echo "ERROR: TRUSTEE_ENV must be one of: rhdp, gen (got '$TRUSTEE_ENV')" >&2
    exit 1
    ;;
esac

if ! command -v podman >/dev/null 2>&1; then
  echo "ERROR: podman is required. Install with: sudo dnf install -y container-tools" >&2
  exit 1
fi

PLATFORM=${PLATFORM:-""}
TEE_TYPE=${TEE_TYPE:-"tdx"}
OCP_VERSION=${OCP_VERSION:-""}
COCO_TOOLS_IMAGE=${COCO_TOOLS_IMAGE:-"quay.io/openshift_sandboxed_containers/coco-tools:latest"}
XFAM_FEATURES=${XFAM_FEATURES:-"x87 sse avx avx512 pkru amx"}
MAX_CPU_COUNT=${MAX_CPU_COUNT:-""}

case "$PLATFORM" in
  azure|baremetal)
    ;;
  *)
    echo "ERROR: PLATFORM must be 'azure' or 'baremetal' (got '$PLATFORM')" >&2
    exit 1
    ;;
esac

if [[ "$PLATFORM" == "baremetal" && -z "$OCP_VERSION" ]]; then
  OCP_VERSION=$(oc get clusterversion version -o jsonpath='{.status.desired.version}')
  echo "  Auto-detected OCP version: $OCP_VERSION"
fi

mkdir -p "$TRUSTEE_DIR"
cd "$TRUSTEE_DIR"

NS=trustee-operator-system
DOMAIN=$(oc get ingress.config/cluster -o jsonpath='{.spec.domain}')
ROUTE_NAME=kbs-service
ROUTE="${ROUTE_NAME}-${NS}.${DOMAIN}"

CN_NAME=kbs-trustee-operator-system
ORG_NAME=my_org

echo "=== Configuring Trustee ==="
echo "  Environment: $TRUSTEE_ENV"
echo "  Platform:    $PLATFORM"
echo "  TEE type:    $TEE_TYPE"
echo "  Artifacts:   $TRUSTEE_DIR"

# Wait for cert-manager webhook to be fully ready (TLS cert may take time after deployment is available)
echo ""
echo "  Waiting for cert-manager webhook..."
for i in $(seq 1 30); do
  if oc apply --dry-run=server -f - <<'PROBE' 2>/dev/null; then
apiVersion: cert-manager.io/v1
kind: Issuer
metadata:
  name: probe-test
  namespace: default
spec:
  selfSigned: {}
PROBE
    oc delete issuer probe-test -n default 2>/dev/null || true
    echo "  cert-manager webhook is ready"
    break
  fi
  echo "  cert-manager webhook not ready yet ($i/30)..."
  sleep 10
done

echo ""
echo "=== Creating TLS certificates ==="

oc apply -f - <<EOF
apiVersion: cert-manager.io/v1
kind: Issuer
metadata:
  name: kbs-issuer
  namespace: trustee-operator-system
spec:
  selfSigned: {}
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: kbs-https
  namespace: trustee-operator-system
spec:
  commonName: ${CN_NAME}
  subject:
    organizations:
      - ${ORG_NAME}
  dnsNames:
    - ${ROUTE}
  privateKey:
    algorithm: RSA
    encoding: PKCS1
    size: 2048
  duration: 8760h
  renewBefore: 360h
  secretName: trustee-tls-cert
  issuerRef:
    name: kbs-issuer
    kind: Issuer
---
apiVersion: cert-manager.io/v1
kind: Certificate
metadata:
  name: kbs-token
  namespace: trustee-operator-system
spec:
  dnsNames:
    - kbs-service
  secretName: trustee-token-cert
  issuerRef:
    name: kbs-issuer
  privateKey:
    algorithm: ECDSA
    encoding: PKCS8
    size: 256
EOF

sleep 5
oc wait deployment cert-manager-webhook -n cert-manager --for=condition=Available=True --timeout=300s
while [[ $(oc get endpoints cert-manager-webhook -n cert-manager -o jsonpath='{.subsets[*].addresses[*].ip}') == "" ]]; do
  echo "  Waiting for cert-manager-webhook endpoints..."
  sleep 5
done
oc wait certificate kbs-https -n trustee-operator-system --for=condition=Ready --timeout=60s
oc wait certificate kbs-token -n trustee-operator-system --for=condition=Ready --timeout=60s

echo ""
echo "=== Creating TrusteeConfig ==="

oc apply -f - <<EOF
apiVersion: confidentialcontainers.org/v1alpha1
kind: TrusteeConfig
metadata:
  labels:
    app.kubernetes.io/name: trusteeconfig
    app.kubernetes.io/instance: trusteeconfig
    app.kubernetes.io/part-of: trustee-operator
    app.kubernetes.io/managed-by: kustomize
    app.kubernetes.io/created-by: trustee-operator
  name: trusteeconfig
  namespace: trustee-operator-system
spec:
  profileType: Restricted
  kbsServiceType: ClusterIP
  httpsSpec:
    tlsSecretName: trustee-tls-cert
  attestationTokenVerificationSpec:
    tlsSecretName: trustee-token-cert
EOF

sleep 2

echo ""
echo "=== Creating Trustee route ==="

TRUSTEE_CERT=$(oc get secret trustee-tls-cert -n trustee-operator-system -o json | jq -r '.data."tls.crt"' | base64 --decode)

oc create route passthrough kbs-service \
  --service=kbs-service \
  --port=kbs-port \
  -n trustee-operator-system 2>/dev/null || echo "  Route already exists"

TRUSTEE_HOST="https://$(oc get route -n trustee-operator-system kbs-service -o jsonpath='{.spec.host}')"
echo "  Trustee URL: $TRUSTEE_HOST"

echo ""
echo "=== Setting up image signature verification ==="

curl -sL https://raw.githubusercontent.com/confidential-devhub/workshop-on-ARO-showroom/refs/heads/showroom/helpers/cosign.pub -o cosign.pub

SIGNATURE_SECRET_NAME=conf-devhub-signature
SIGNATURE_SECRET_FILE=pub-key

oc create secret generic $SIGNATURE_SECRET_NAME \
    --from-file=$SIGNATURE_SECRET_FILE=./cosign.pub \
    -n trustee-operator-system 2>/dev/null || echo "  Signature secret already exists"

SECURITY_POLICY_IMAGE=quay.io/confidential-devhub/signed

cat > verification-policy.json <<EOF
{
  "default": [
      {
      "type": "reject"
      }
  ],
  "transports": {
      "docker": {
          "$SECURITY_POLICY_IMAGE":
          [
              {
                  "type": "sigstoreSigned",
                  "keyPath": "kbs:///default/$SIGNATURE_SECRET_NAME/$SIGNATURE_SECRET_FILE"
              }
          ]
      }
  }
}
EOF

POLICY_SECRET_NAME=trustee-image-policy
POLICY_SECRET_FILE=policy

oc create secret generic $POLICY_SECRET_NAME \
  --from-file=$POLICY_SECRET_FILE=./verification-policy.json \
  -n trustee-operator-system 2>/dev/null || echo "  Policy secret already exists"

echo ""
echo "=== Generating initdata ==="

cat > initdata.toml <<EOF
algorithm = "sha256"
version = "0.1.0"

[data]
"aa.toml" = '''
[token_configs]
[token_configs.coco_as]
url = "${TRUSTEE_HOST}"

[token_configs.kbs]
url = "${TRUSTEE_HOST}"
cert = """
${TRUSTEE_CERT}
"""
'''

"cdh.toml"  = '''
socket = 'unix:///run/confidential-containers/cdh.sock'
credentials = []

[kbc]
name = "cc_kbc"
url = "${TRUSTEE_HOST}"
kbs_cert = """
${TRUSTEE_CERT}
"""

[image]
image_security_policy_uri = 'kbs:///default/$POLICY_SECRET_NAME/$POLICY_SECRET_FILE'
'''

"policy.rego" = '''
package agent_policy

import future.keywords.in
import future.keywords.if

default AddARPNeighborsRequest := true
default AddSwapRequest := true
default CloseStdinRequest := true
default CopyFileRequest := true
default CreateContainerRequest := true
default CreateSandboxRequest := true
default DestroySandboxRequest := true
default GetMetricsRequest := true
default GetOOMEventRequest := true
default GuestDetailsRequest := true
default ListInterfacesRequest := true
default ListRoutesRequest := true
default MemHotplugByProbeRequest := true
default OnlineCPUMemRequest := true
default PauseContainerRequest := true
default PullImageRequest := true
default RemoveContainerRequest := true
default RemoveStaleVirtiofsShareMountsRequest := true
default ReseedRandomDevRequest := true
default ResumeContainerRequest := true
default SetGuestDateTimeRequest := true
default SetPolicyRequest := false
default SignalProcessRequest := true
default StartContainerRequest := true
default StartTracingRequest := true
default StatsContainerRequest := true
default StopTracingRequest := true
default TtyWinResizeRequest := true
default UpdateContainerRequest := true
default UpdateEphemeralMountsRequest := true
default UpdateInterfaceRequest := true
default UpdateRoutesRequest := true
default WaitProcessRequest := true
default WriteStreamRequest := false

# Enable logs
default ReadStreamRequest := true

# Forbid exec
default ExecProcessRequest := false

'''
EOF

echo ""
echo "=== Generating RVPS reference values ==="

oc get -n openshift-config secret/pull-secret -o json \
  | jq -r '.data.".dockerconfigjson"' \
  | base64 -d \
  | jq '.' > cluster-pull-secret.json

VERITAS_ARGS=(
  veritas
  --platform "$PLATFORM"
  --tee "$TEE_TYPE"
  --authfile /pull-secret.json
  --initdata /initdata.toml
  -o /out
)

if [[ "$PLATFORM" == "baremetal" ]]; then
  VERITAS_ARGS+=(--ocp-version "$OCP_VERSION")
  for feature in $XFAM_FEATURES; do
    VERITAS_ARGS+=(--hw-xfam-allow "$feature")
  done
  if [[ -n "$MAX_CPU_COUNT" ]]; then
    VERITAS_ARGS+=(--max-cpu-count "$MAX_CPU_COUNT")
  fi
elif [[ "$PLATFORM" == "azure" ]]; then
  REKOR_SERVER=https://rekor-server-sigstore-rekor-prod.apps.rosa.appsrep11ue1.tgem.p3.openshiftapps.com
  VERITAS_ARGS+=(
    --rekor-url "$REKOR_SERVER"
    --rekor-pub-key-url "${REKOR_SERVER}/api/v1/log/publicKey"
  )
fi

echo "  Running veritas via coco-tools container..."
podman run --rm \
  -v "$PWD":/out:Z \
  -v "$PWD"/cluster-pull-secret.json:/pull-secret.json:z \
  -v "$PWD"/initdata.toml:/initdata.toml:z \
  "$COCO_TOOLS_IMAGE" \
  "${VERITAS_ARGS[@]}"

oc apply -f rvps-reference-values.yaml

oc patch kbsconfig trusteeconfig-kbs-config \
  -n trustee-operator-system \
  --type=json \
  -p="[
    {\"op\": \"add\", \"path\": \"/spec/kbsSecretResources/-\", \"value\": \"$SIGNATURE_SECRET_NAME\"},
    {\"op\": \"add\", \"path\": \"/spec/kbsSecretResources/-\", \"value\": \"$POLICY_SECRET_NAME\"}
  ]"

oc rollout restart deployment/trustee-deployment -n trustee-operator-system

echo ""
echo "=== Trustee configured successfully ==="
echo "  Trustee URL: $TRUSTEE_HOST"
echo "  Initdata:    $TRUSTEE_DIR/initdata.toml"
