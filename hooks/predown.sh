#!/usr/bin/env bash
set -euo pipefail

echo "[predown] Enumerating dynamic tenant Azure Deployment Stacks (staff-matching-managed=true)..."
SUB_ID="${AZURE_SUBSCRIPTION_ID:-$(az account show --query id -o tsv 2>/dev/null || true)}"

if [ -n "${SUB_ID}" ]; then
  STACKS=$(az stack sub list --subscription "${SUB_ID}" \
    --query "[?tags.\"staff-matching-managed\"=='true'].name" -o tsv 2>/dev/null || true)
  for STACK_NAME in ${STACKS}; do
    echo "[predown] Purging Tenant Deployment Stack: ${STACK_NAME} (actionOnUnmanage=deleteAll)..."
    az stack sub delete \
      --name "${STACK_NAME}" \
      --subscription "${SUB_ID}" \
      --action-on-unmanage deleteAll \
      --yes || true
  done
fi

echo "[predown] Dynamic tenant stacks clean-up completed."
