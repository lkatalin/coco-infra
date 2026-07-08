---
description: Check the status of a CoCo cluster and its components
user_invocable: true
---

Check the status of a CoCo cluster and its components. Supports both ARO and bare metal clusters.

First, determine the target platform. If the user specifies "baremetal" or "bare metal", use the baremetal path. If they specify "aro", use the ARO path. If not specified, ask.

## Bare Metal

1. Set the kubeconfig:
   ```
   export KUBECONFIG=~/.kube/coco-bm
   ```
2. Run the status script:
   ```
   bash baremetal/status.sh
   ```
3. Summarize the results in a table showing component status.

## ARO

1. Log in to the cluster if not already logged in:
   ```
   RESOURCE_GROUP=ifont-coco-rg CLUSTER_NAME=coco-kserve
   PASS=$(az aro list-credentials -g "$RESOURCE_GROUP" -n "$CLUSTER_NAME" --query kubeadminPassword -o tsv)
   API=$(az aro show -g "$RESOURCE_GROUP" -n "$CLUSTER_NAME" --query apiserverProfile.url -o tsv)
   oc login "$API" -u kubeadmin -p "$PASS" --insecure-skip-tls-verify=true
   ```
2. Run the status script:
   ```
   RESOURCE_GROUP=ifont-coco-rg CLUSTER_NAME=coco-kserve bash aro/status.sh
   ```
3. Summarize the results in a table showing component status.
