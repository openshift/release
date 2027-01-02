#!/bin/bash
set -euo pipefail

echo "=== Dynamic pre-pull of external test images ==="

export KUBECONFIG="${SHARED_DIR}/nested_kubeconfig"
if [ ! -f "${KUBECONFIG}" ]; then
    echo "ERROR: nested_kubeconfig not found at ${KUBECONFIG}"
    exit 1
fi

MAX_RETRIES="${MAX_RETRIES:-5}"
RETRY_DELAY="${RETRY_DELAY:-60}"
PRE_PULL_DEADLINE_SECONDS="${PRE_PULL_DEADLINE_SECONDS:-2700}"
START_TIME=$(date +%s)
DEADLINE=$((START_TIME + PRE_PULL_DEADLINE_SECONDS))

remaining_budget() {
    local now
    now=$(date +%s)
    echo $((DEADLINE - now))
}

# --- Step 1: Dynamically discover all images the test suite needs ---
echo "Discovering test images via 'openshift-tests images'..."

# openshift-tests images outputs "source_image" lines (one per image).
# Pass a placeholder --to-repository because newer origin revisions reject an
# empty destination; only column 1 (source image) is read.
# Filter for external registries only — internal/CI images don't
# need pre-pulling.
EXTERNAL_IMAGES=()
while IFS= read -r line; do
    src_image=$(echo "$line" | awk '{print $1}')
    # Keep only images from external registries
    case "$src_image" in
        quay.io/*|docker.io/*|registry.k8s.io/*|gcr.io/*|ghcr.io/*)
            EXTERNAL_IMAGES+=("$src_image")
            ;;
    esac
done < <(openshift-tests images --to-repository example.com/mirror/images || echo "WARNING: openshift-tests images failed; dynamic discovery is unavailable" >&2)

# Deduplicate (same image may appear multiple times with different tags)
UNIQUE_IMAGES=()
if [ ${#EXTERNAL_IMAGES[@]} -gt 0 ]; then
    mapfile -t UNIQUE_IMAGES < <(printf '%s\n' "${EXTERNAL_IMAGES[@]}" | grep -v '^$' | sort -u)
fi

echo "Found ${#UNIQUE_IMAGES[@]} unique external images to pre-pull"

if [ ${#UNIQUE_IMAGES[@]} -eq 0 ]; then
    echo "WARNING: No external images discovered. Falling back to known images."
    # Fallback to the two images historically observed in failures.
    # These are static and may become stale — the dynamic discovery
    # above is preferred.
    UNIQUE_IMAGES=(
        "quay.io/openshifttest/nginx-alpine@sha256:cee6930776b92dc1e93b73f9e5965925d49cff3d2e91e1d071c2f0ff72cbca29"
        "quay.io/openshifttest/httpbin@sha256:cc44fbd857f4148d8aad8359acc03efa719517e01d390b152e4f3830ad871c9f"
    )
    echo "Falling back to ${#UNIQUE_IMAGES[@]} known images"
fi

# --- Step 2: Pre-pull each image onto all hosted cluster nodes via crictl ---
# Pre-pulling directly into CRI-O on each worker node ensures digest-pinned and
# IfNotPresent test pods use the local node cache without hitting external registries.
mapfile -t NODES < <(oc get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' 2>/dev/null | grep -v '^$' || true)

if [ ${#NODES[@]} -eq 0 ]; then
    echo "WARNING: No nodes found in hosted cluster; skipping pre-pull."
    exit 0
fi

echo "Pre-pulling ${#UNIQUE_IMAGES[@]} images across ${#NODES[@]} node(s): ${NODES[*]}"

TOTAL=$((${#UNIQUE_IMAGES[@]} * ${#NODES[@]}))
SUCCESS=0
FAILED=0
FAILED_PULLS=()
BUDGET_EXPIRED=false

for node in "${NODES[@]}"; do
    rem=$(remaining_budget)
    if [ "${rem}" -le 0 ]; then
        echo "WARNING: Pre-pull time budget (${PRE_PULL_DEADLINE_SECONDS}s) expired; stopping early."
        BUDGET_EXPIRED=true
        break
    fi

    echo ""
    echo "=== Node: ${node} (remaining budget: ${rem}s) ==="
    result_file=$(mktemp)
    if ! timeout "${rem}" oc debug -T "node/${node}" --to-namespace=default -- chroot /host bash -s -- \
            "${MAX_RETRIES}" "${RETRY_DELAY}" "${DEADLINE}" "${UNIQUE_IMAGES[@]}" <<'EOF' | tee "${result_file}"; then
        max_retries="$1"
        retry_delay="$2"
        deadline="$3"
        shift 3
        images=("$@")
        total=${#images[@]}
        idx=0
        for img in "${images[@]}"; do
            idx=$((idx + 1))
            now=$(date +%s)
            rem=$((deadline - now))
            if [ "${rem}" -le 0 ]; then
                echo "PREPULL_BUDGET_EXPIRED"
                break
            fi
            echo "--- [${idx}/${total}] Pulling: ${img}"
            pulled=false
            for attempt in $(seq 1 "${max_retries}"); do
                now=$(date +%s)
                rem=$((deadline - now))
                if [ "${rem}" -le 0 ]; then
                    echo "PREPULL_BUDGET_EXPIRED"
                    break 2
                fi
                cmd_timeout=$((rem < 300 ? rem : 300))
                if timeout "${cmd_timeout}" crictl pull "${img}" 2>&1; then
                    echo "    ✓ Pulled on attempt ${attempt}"
                    echo "PREPULL_OK ${img}"
                    pulled=true
                    break
                fi
                now=$(date +%s)
                rem=$((deadline - now))
                if [ "${attempt}" -lt "${max_retries}" ] && [ "${rem}" -gt 0 ]; then
                    sleep_time=$((retry_delay < rem ? retry_delay : rem))
                    echo "    ✗ Attempt ${attempt} failed, retrying in ${sleep_time}s..."
                    sleep "${sleep_time}"
                fi
            done
            if [ "${pulled}" = false ]; then
                echo "    ✗ FAILED after ${max_retries} attempts"
                echo "PREPULL_FAIL ${img}"
            fi
        done
EOF
        echo "WARNING: oc debug on node ${node} exited non-zero or timed out."
    fi

    while IFS= read -r line; do
        case "${line}" in
            PREPULL_OK\ *)
                SUCCESS=$((SUCCESS + 1))
                ;;
            PREPULL_FAIL\ *)
                FAILED=$((FAILED + 1))
                FAILED_PULLS+=("${node}: ${line#PREPULL_FAIL }")
                ;;
            PREPULL_BUDGET_EXPIRED)
                BUDGET_EXPIRED=true
                ;;
        esac
    done < "${result_file}"
    rm -f "${result_file}"

    if [ "${BUDGET_EXPIRED}" = true ]; then
        echo "WARNING: Pre-pull time budget (${PRE_PULL_DEADLINE_SECONDS}s) expired; stopping early."
        break
    fi
done

echo ""
echo "=== Pre-pull summary ==="
echo "  Succeeded: ${SUCCESS}/${TOTAL}"
echo "  Failed:    ${FAILED}/${TOTAL}"
if [ "${BUDGET_EXPIRED}" = true ]; then
    echo "  Status:    Stopped early due to ${PRE_PULL_DEADLINE_SECONDS}s time budget"
fi
if [ ${#FAILED_PULLS[@]} -gt 0 ]; then
    echo "  Failed image pulls:"
    printf '    - %s\n' "${FAILED_PULLS[@]}"
    echo ""
    echo "WARNING: Tests depending on these images may fail."
fi

# Exit 0 — don't block the job for pre-pull failures.
exit 0
