#!/usr/bin/env bash
#
# Apply the Konflux image mirror sets and let OLM settle before the installs
#
# The mirror sets rewrite /etc/containers/registries.conf, so every node
# reboots. That replaces the OLM resolver and every catalog pod in
# openshift-marketplace. OLM resolves a Subscription against all catalogs in
# that namespace, so a Subscription created while they are coming back fails
# with ErrorPreventedResolution and backs off past the install step's timeout.
#
# This step performs the rollout, and the wait for OLM to settle after it, at
# the front of the pre chain, before any Subscription exists. It records that
# in ${SHARED_DIR}/konflux-mirrors-applied so the install steps skip their own
# mirror handling.
#
# Environment Variables:
#   OSC_INSTALL          - "true" when the OSC operator will be installed
#   CATALOG_SOURCE_IMAGE - Pre-GA Konflux catalog image; empty for GA runs
#
# Outputs:
#   ${SHARED_DIR}/konflux-mirrors-applied
#

set -euo pipefail

export SHARED_DIR=${SHARED_DIR:-/tmp}
export KUBECONFIG=${KUBECONFIG:-${SHARED_DIR}/kubeconfig}

OSC_INSTALL=${OSC_INSTALL:-false}
CATALOG_SOURCE_IMAGE=${CATALOG_SOURCE_IMAGE:-}
KONFLUX_MIRRORS_MARKER="${SHARED_DIR}/konflux-mirrors-applied"

# Only Pre-GA connected OSC installs need the Konflux mirrors. GA runs use
# redhat-operators as published, disconnected runs use their own mirror
# catalog, and a re-run must not roll the nodes again.
if [[ "${OSC_INSTALL}" != "true" || -z "${CATALOG_SOURCE_IMAGE}" ]]; then
  echo ">>> Skipping Konflux mirror setup (OSC_INSTALL=${OSC_INSTALL}, CATALOG_SOURCE_IMAGE=${CATALOG_SOURCE_IMAGE:-<empty>})"
  exit 0
fi
if [[ -f "${KONFLUX_MIRRORS_MARKER}" ]]; then
  echo ">>> Konflux mirror sets already applied; nothing to do"
  exit 0
fi
if [[ -f "${SHARED_DIR}/disconnected_catalog_source_name" ]]; then
  echo ">>> Skipping Konflux mirror setup (disconnected run)"
  exit 0
fi

#========================================
# Helpers
#========================================

function apply_mirror_set() {
  local url="$1" attempt
  for attempt in 1 2 3; do
    if oc apply -f "${url}"; then
      return 0
    fi
    if (( attempt < 3 )); then sleep 20; fi
  done
  echo ">>> ERROR: could not apply ${url}" >&2
  return 1
}

# wait_until DESCRIPTION TIMEOUT INTERVAL CONDITION [STABILITY_SECONDS]
# Polls CONDITION until TIMEOUT. With STABILITY_SECONDS > 0 the condition must
# hold for that long, so a transient success does not count.
function wait_until() {
  local description="$1" timeout="$2" interval="$3" condition="$4" stability="${5:-0}"
  local waited=0 held=0
  echo ">>> Waiting for ${description} (up to ${timeout}s)..." >&2
  while (( waited < timeout )); do
    if eval "${condition}" 2>/dev/null; then
      held=$((held + interval))
      if (( held >= stability )); then
        echo ">>> ${description} - OK" >&2
        return 0
      fi
    else
      held=0
    fi
    sleep "${interval}"
    waited=$((waited + interval))
    if (( waited % 60 == 0 )); then
      echo ">>> Still waiting for ${description} (${waited}s)..." >&2
    fi
  done
  echo ">>> ERROR: ${description} - TIMEOUT after ${timeout}s" >&2
  return 1
}

# Every CatalogSource in openshift-marketplace must be healthy. OLM lists
# bundles from all of them when it resolves any Subscription in the cluster.
# IDLE is a normal gRPC state when the catalog-operator's client has no active
# RPCs (observed for community-operators on 5.0); accept it alongside READY and
# let only the failure states block.
function olm_catalogs_ready() {
  local states
  states=$(oc get catalogsource -n openshift-marketplace \
    -o jsonpath='{range .items[*]}{.metadata.name}={.status.connectionState.lastObservedState}{"\n"}{end}' 2>/dev/null) || return 1
  [[ -n "${states}" ]] || return 1
  ! grep -qvE '=(READY|IDLE)$' <<<"${states}"
}

# Every catalog pod must be Ready; an empty list counts as not ready, so the
# poll waits for the marketplace-operator to recreate them after the rollout.
function catalog_pods_ready() {
  local states
  states=$(oc get pods -n openshift-marketplace -l olm.catalogSource \
    -o jsonpath='{range .items[*]}{.status.conditions[?(@.type=="Ready")].status}{"\n"}{end}' 2>/dev/null) || return 1
  [[ -n "${states}" ]] || return 1
  ! grep -qv '^True$' <<<"${states}"
}

#========================================
# Apply the mirror sets and wait for the cluster to settle
#========================================

echo ">>> Applying Konflux image mirror sets"
apply_mirror_set "https://raw.githubusercontent.com/openshift/sandboxed-containers-operator/refs/heads/devel/.tekton/images-mirror-set.yaml"
apply_mirror_set "https://raw.githubusercontent.com/openshift/trustee-fbc/refs/heads/main/.tekton/images-mirror-set.yaml"

# The pools still report Updated=True for a moment after the apply.
sleep 30

if ! wait_until "all MachineConfigPools updated" 1800 30 \
  "oc wait mcp --all --for=condition=Updated --timeout=0s"; then
  oc get mcp || true
  exit 1
fi

# catalog-operator is the resolver; wait for its restarted deployment before
# trusting the catalog status it writes.
if ! oc wait --for=condition=Available --timeout=600s \
  -n openshift-operator-lifecycle-manager deployment/catalog-operator; then
  oc -n openshift-operator-lifecycle-manager get deployment catalog-operator -o yaml || true
  exit 1
fi

if ! wait_until "all catalog pods Ready" 600 10 "catalog_pods_ready"; then
  oc get pods -n openshift-marketplace -o wide || true
  exit 1
fi

# OLM resolves against every catalog in openshift-marketplace, so require all
# of them to be healthy and to stay healthy: a catalog can report READY between
# two restarts and still refuse or time out ListBundles.
if ! wait_until "all CatalogSources healthy and stable (60s)" 900 5 "olm_catalogs_ready" 60; then
  echo ">>> ERROR: CatalogSources did not stay healthy after the rollout" >&2
  oc get catalogsource -n openshift-marketplace \
    -o custom-columns=NAME:.metadata.name,STATE:.status.connectionState.lastObservedState || true
  oc get pods -n openshift-marketplace -o wide || true
  exit 1
fi

touch "${KONFLUX_MIRRORS_MARKER}"
echo ">>> Konflux mirrors applied and OLM catalogs settled"
