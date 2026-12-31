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

# --- Step 1: Dynamically discover all images the test suite needs ---
echo "Discovering test images via 'openshift-tests images'..."

# openshift-tests images outputs "source_image" lines (one per image).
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
done < <(openshift-tests images 2>/dev/null || true)

# Deduplicate (same image may appear multiple times with different tags)
mapfile -t UNIQUE_IMAGES < <(printf '%s\n' "${EXTERNAL_IMAGES[@]}" | sort -u)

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

# --- Step 2: Pre-pull each image with retries ---
oc create namespace pre-pull-images --dry-run=client -o yaml \
    | oc apply -f - 2>/dev/null || true

TOTAL=${#UNIQUE_IMAGES[@]}
SUCCESS=0
FAILED=0
FAILED_IMAGES=()

for img in "${UNIQUE_IMAGES[@]}"; do
    # Derive a safe imagestream name
    is_name=$(echo "$img" | sed 's|.*/||; s|@.*||; s|:.*||')
    echo ""
    echo "--- [$((SUCCESS + FAILED + 1))/${TOTAL}] Importing: ${img}"
    imported=false
    for attempt in $(seq 1 "${MAX_RETRIES}"); do
        if oc import-image "${is_name}" \
             --from="${img}" \
             --confirm \
             --reference-policy=local \
             -n pre-pull-images 2>&1; then
            echo "    ✓ Imported on attempt ${attempt}"
            imported=true
            SUCCESS=$((SUCCESS + 1))
            break
        fi
        if [ "${attempt}" -lt "${MAX_RETRIES}" ]; then
            echo "    ✗ Attempt ${attempt} failed, retrying in ${RETRY_DELAY}s..."
            sleep "${RETRY_DELAY}"
        fi
    done

    if [ "${imported}" = false ]; then
        echo "    ✗ FAILED after ${MAX_RETRIES} attempts"
        FAILED=$((FAILED + 1))
        FAILED_IMAGES+=("$img")
    fi
done

echo ""
echo "=== Pre-pull summary ==="
echo "  Succeeded: ${SUCCESS}/${TOTAL}"
echo "  Failed:    ${FAILED}/${TOTAL}"
if [ ${#FAILED_IMAGES[@]} -gt 0 ]; then
    echo "  Failed images:"
    printf '    - %s\n' "${FAILED_IMAGES[@]}"
    echo ""
    echo "WARNING: Tests depending on these images may fail."
fi

# Exit 0 — don't block the job for pre-pull failures.
exit 0
