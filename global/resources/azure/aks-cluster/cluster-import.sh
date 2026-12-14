#!/usr/bin/env bash
# Version: 2026.12.13
# LICENSEURI https://yuruna.link/license
# Copyright (c) 2019-2026 by Alisson Sol et al.
# GUID: 42941b83-711c-4580-9279-b5706767ff47
#
# --- REGION: https://yuruna.link/42fa6f45-000f
# tofu local-exec hook: import the AKS cluster context into ~/.kube/config under the project's destination context.
set -euo pipefail

: "${RESOURCE_GROUP:?RESOURCE_GROUP env var required}"
: "${CLUSTER_NAME:?CLUSTER_NAME env var required}"
: "${DESTINATION_CONTEXT:?DESTINATION_CONTEXT env var required}"

az aks get-credentials --resource-group "$RESOURCE_GROUP" --name "$CLUSTER_NAME" \
    --context "$DESTINATION_CONTEXT" --overwrite-existing
kubectl config use-context "$DESTINATION_CONTEXT"
