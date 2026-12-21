#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# Keep tag selection in sync with the gather-must-gather step. The image must
# be resolved before mirroring so the later post step uses the same build.
resolve_must_gather_image() {
    local image="$1"
    local repository="quay.io/redhat-user-workloads/ose-osc-tenant/osc-must-gather"
    local api_url="https://quay.io/api/v1/repository/redhat-user-workloads/ose-osc-tenant/osc-must-gather/tag/"
    local page=1 response candidate epoch best_tag="" best_epoch=0 additional

    if [[ "${image}" != "${repository}:latest" ]]; then
        printf '%s\n' "${image}"
        return
    fi

    while (( page <= 100 )); do
        if ! response=$(curl -fsS --retry 3 --max-time 30 "${api_url}?limit=100&page=${page}&onlyActiveTags=true"); then
            echo "ERROR: Could not query Quay for must-gather build tags (page ${page})" >&2
            return 1
        fi
        if ! grep -qE '"tags"[[:space:]]*:[[:space:]]*\[' <<< "${response}" ||
           ! grep -qE '"has_additional"[[:space:]]*:[[:space:]]*(true|false)' <<< "${response}"; then
            echo "ERROR: Invalid Quay tag response (page ${page})" >&2
            return 1
        fi
        # Keep parsing compatible with the gather step's cli image (no jq).
        candidate=$(grep -oE '"name"[[:space:]]*:[[:space:]]*"[0-9]+\.[0-9]+(\.[0-9]+)?-[0-9]+"' <<< "${response}" |
            sed -E 's/.*"([0-9]+\.[0-9]+(\.[0-9]+)?-([0-9]+))"/\3 \1/' |
            sort -n -k1,1 | tail -n 1 | cut -d ' ' -f 2 || true)
        if [[ -n "${candidate}" ]]; then
            epoch="${candidate##*-}"
            if (( 10#${epoch} > best_epoch )); then
                best_epoch=$((10#${epoch}))
                best_tag="${candidate}"
            fi
        fi
        additional=$(grep -oE '"has_additional"[[:space:]]*:[[:space:]]*(true|false)' <<< "${response}" | sed -E 's/.*:[[:space:]]*//')
        if [[ "${additional}" == "false" ]]; then
            if [[ -z "${best_tag}" ]]; then
                echo "ERROR: No active version-epoch must-gather build tag found" >&2
                return 1
            fi
            printf '%s:%s\n' "${repository}" "${best_tag}"
            return
        fi
        page=$((page + 1))
    done
    echo "ERROR: Exceeded 100 pages while searching for must-gather build tags" >&2
    return 1
}

if test -s "${SHARED_DIR}/proxy-conf.sh"; then
    source "${SHARED_DIR}/proxy-conf.sh"
fi

# Repositories a mirror set does not list, derived from the naming it does use.
#
# The repository published by each product repository's mirror set is
# incomplete: the Trustee catalog's console plugin and the s390x dm-verity image
# are built and published to Konflux, but neither is listed, so a lookup
# restricted to the set silently leaves them out of the mirror.
#
# The conventions below are the set's own, not invented: registry.redhat.io
# <name>-rhel9 is published as <name> under the tenant, with trustee images
# under a trustee/ sub-namespace and a release image carrying a -vN-M suffix.
# Release suffixes are read from the mirror set rather than assumed, so a new
# release line needs no change here.
#
# Args: $1 source repository, $2 mirror set
function fallback_konflux_repositories() {
    local source_repo="$1"
    local mirror_set="$2"
    local tenant="quay.io/redhat-user-workloads/ose-osc-tenant"
    local base suffix

    base="${source_repo##*/}"
    base="${base%-rhel9}"

    case "${source_repo}" in
        registry.redhat.io/build-of-trustee/*|registry.redhat.io/confidential-compute-attestation-tech-preview/*)
            printf '%s\n' "${tenant}/trustee/${base}"
            ;;
        registry.redhat.io/openshift-sandboxed-containers/*)
            printf '%s\n' "${tenant}/${base}"
            for suffix in $(grep -oE '\-v[0-9]+-[0-9]+' "${mirror_set}" 2>/dev/null | sort -u); do
                printf '%s\n' "${tenant}/${base}${suffix}"
            done
            ;;
    esac
}

# Print the Konflux repository that actually carries the requested digest, for
# a source repository listed in a mirror set.
#
# A mirror set lists several Konflux repositories per source, in priority order,
# because a given build is only pushed to some of them: the catalog's digests
# typically live in the versioned repository (osc-caa-v1-14) and not in the
# unversioned one that comes first. Picking the first entry blindly, as this
# step used to, makes every copy fail with "manifest unknown".
#
# Args: $1 source repository, $2 digest reference (@sha256:...), $3 mirror set
# Prints the repository, or returns 1 when no mirror carries the digest.
function konflux_mirror_for() {
    local source_repo="$1"
    local digest_ref="$2"
    local mirror_set="$3"
    local candidate

    while IFS= read -r candidate; do
        [[ -z "${candidate}" ]] && continue
        # No TLS switch: these are public Konflux repositories with valid
        # certificates, and skopeo inspect does not take the copy-only
        # --dest-tls-verify/--src-tls-verify flags at all. Passing them makes
        # every probe fail on argument parsing, which reads as "no mirror
        # carries the digest" and fails the step with no clue why.
        if skopeo inspect "docker://${candidate}${digest_ref}" &>/dev/null; then
            printf '%s\n' "${candidate}"
            return 0
        fi
    # Mirror-set entries first, so an image the set does list resolves exactly as
    # before; the fallback only adds candidates for the ones it omits.
    done < <({ awk -v src="${source_repo}" '
        /^[[:space:]]*- mirrors:/ { inblock=1; mirrors=""; next }
        inblock && /^[[:space:]]*- quay\.io/ {
            line=$0
            sub(/^[[:space:]]*- /, "", line)
            sub(/[[:space:]]+$/, "", line)
            mirrors = (mirrors == "" ? line : mirrors " " line)
            next
        }
        inblock && /^[[:space:]]*source:/ {
            line=$0
            sub(/^[[:space:]]*source:[[:space:]]*/, "", line)
            sub(/[[:space:]]+$/, "", line)
            if (line == src) {
                n = split(mirrors, a, " ")
                for (i = 1; i <= n; i++) print a[i]
            }
            inblock=0; mirrors=""; next
        }
    ' "${mirror_set}"
      fallback_konflux_repositories "${source_repo}" "${mirror_set}"
    } | awk '!seen[$0]++')

    return 1
}

MIRROR_REGISTRY_HOST=$(head -n 1 "${SHARED_DIR}/mirror_registry_url")
echo "MIRROR_REGISTRY_HOST: ${MIRROR_REGISTRY_HOST}"

OCP_VERSION=$(oc get clusterversion version -o jsonpath='{.status.desired.version}' | cut -d. -f1,2)
echo "OCP_VERSION: ${OCP_VERSION}"

if [[ -n "${CATALOG_SOURCE_IMAGE:-}" ]]; then
    OPERATOR_INDEX="${CATALOG_SOURCE_IMAGE}"
    echo "Using Pre-GA catalog: ${OPERATOR_INDEX}"
else
    OPERATOR_INDEX="registry.redhat.io/redhat/redhat-operator-index:v${OCP_VERSION}"
fi
echo "OPERATOR_INDEX: ${OPERATOR_INDEX}"

if [[ -f "${SHARED_DIR}/acr_registry_creds" ]]; then
    mirror_registry_user=$(cut -d: -f1 < "${SHARED_DIR}/acr_registry_creds")
    mirror_registry_password=$(cut -d: -f2 < "${SHARED_DIR}/acr_registry_creds")
    USE_ACR=true
else
    mirror_registry_cred_file="/var/run/vault/mirror-registry/registry_creds"
    mirror_registry_user=$(cut -d: -f1 < "$mirror_registry_cred_file")
    mirror_registry_password=$(cut -d: -f2 < "$mirror_registry_cred_file")
    USE_ACR=false
fi

redhat_auth_user=$(jq -r '.user' /var/run/vault/mirror-registry/registry_redhat.json)
redhat_auth_password=$(jq -r '.password' /var/run/vault/mirror-registry/registry_redhat.json)

work_dir="/tmp/mirror-operator"
mkdir -p "${work_dir}"
export XDG_RUNTIME_DIR="${work_dir}"
export REGISTRY_AUTH_FILE="${XDG_RUNTIME_DIR}/containers/auth.json"
mkdir -p "$(dirname "${REGISTRY_AUTH_FILE}")"

echo "Logging into registries..."
if [[ "${USE_ACR}" == "true" ]]; then
    printf '%s' "${mirror_registry_password}" | skopeo login "${MIRROR_REGISTRY_HOST}" -u "${mirror_registry_user}" --password-stdin
else
    printf '%s' "${mirror_registry_password}" | skopeo login "${MIRROR_REGISTRY_HOST}" -u "${mirror_registry_user}" --password-stdin --tls-verify=false
fi
printf '%s' "${redhat_auth_password}" | skopeo login registry.redhat.io -u "${redhat_auth_user}" --password-stdin

# Peer-pod workloads pull images inside the pod VM (guest pull), which only
# receives credentials through the pod's imagePullSecrets: the cluster-wide
# pull secret used by the nodes does not apply there. Publish the mirror
# credentials as a dockerconfigjson Secret in the default namespace and link
# it to the default ServiceAccount, so workloads running with that
# ServiceAccount can pull mirrored images inside their pod VMs. Harnesses
# that create their own namespaces must deliver the secret there too (the
# osc e2e suite does; see the testsuites/osc step).
oc create secret docker-registry osc-mirror-pull-secret \
    --docker-server="${MIRROR_REGISTRY_HOST}" \
    --docker-username="${mirror_registry_user}" \
    --docker-password="${mirror_registry_password}" \
    -n default --dry-run=client -o yaml | oc apply -f -
oc secrets link default osc-mirror-pull-secret --for=pull -n default

OPERATORS_TO_MIRROR="${OPERATORS_TO_MIRROR:-sandboxed-containers-operator}"

cat > "${work_dir}/imageset-config.yaml" <<EOF
kind: ImageSetConfiguration
apiVersion: mirror.openshift.io/v2alpha1
mirror:
  operators:
  - catalog: ${OPERATOR_INDEX}
    packages:
EOF

for op in $(echo "${OPERATORS_TO_MIRROR}" | tr ',' ' '); do
    cat >> "${work_dir}/imageset-config.yaml" <<EOF
    - name: ${op}
      channels:
      - name: ${OPERATOR_UPDATE_CHANNEL:-stable}
EOF
done

echo "ImageSetConfiguration:"
cat "${work_dir}/imageset-config.yaml"

DEST_TLS_ARGS=()
if [[ "${USE_ACR}" != "true" ]]; then
    DEST_TLS_ARGS=(--dest-tls-verify=false --src-tls-verify=false)
fi

# skopeo inspect spells the TLS switch differently from skopeo copy: it has only
# --tls-verify and rejects --dest-tls-verify/--src-tls-verify as unknown flags,
# aborting before it looks at the image. Probes of the mirror registry, whose
# certificate may be self-signed, need this form; probes of a public registry
# need none, its certificate being valid.
INSPECT_TLS_ARGS=()
if [[ "${USE_ACR}" != "true" ]]; then
    INSPECT_TLS_ARGS=(--tls-verify=false)
fi

if [[ "${ENABLE_MUST_GATHER:-false}" == "true" ]]; then
    must_gather_source=$(resolve_must_gather_image "${MUST_GATHER_IMAGE}")
    must_gather_mirror="${MIRROR_REGISTRY_HOST}/extra/osc-must-gather:ci-must-gather"
    echo "Mirroring must-gather image ${must_gather_source}"
    # Retry: these copies stream large blobs out of quay's CDN, which
    # intermittently returns EOF mid-transfer. Without a retry a single drop
    # fails the whole step, as happened in the first azure-ipi-coco-disconnected
    # rehearsal (unexpected EOF while copying the must-gather image to ACR).
    skopeo copy --retry-times 3 --retry-delay 10s --all \
        "docker://${must_gather_source}" \
        "docker://${must_gather_mirror}" \
        "${DEST_TLS_ARGS[@]}"
    printf '%s\n' "${must_gather_source}" > "${SHARED_DIR}/must-gather-source-image"
    printf '%s\n' "${must_gather_mirror}" > "${SHARED_DIR}/must-gather-mirrored-image"
fi

EXTRA_IMAGES="${EXTRA_IMAGES_TO_MIRROR:-ghcr.io/nginxinc/nginx-unprivileged:alpine}"
# Mirror repositories are recorded while copying so the redirect objects are
# generated from what was actually mirrored. Tag references need an ITMS,
# digest references (which CoCo image security policies pin) need an IDMS.
EXTRA_TAG_MIRRORS=()
EXTRA_DIGEST_MIRRORS=()
# Record what each image was mirrored to, and whether its cosign signature came
# along. Later steps need both: the sanity step to pull the mirrored copy, and
# install-trustee-operator to decide whether the image policy can require a
# signature for it or has to accept it unverified.
MIRRORED_IMAGES_MAP="${SHARED_DIR}/mirrored_images"
: > "${MIRRORED_IMAGES_MAP}"
if [[ -n "${EXTRA_IMAGES}" ]]; then
    echo "Mirroring extra images..."
    for img in $(echo "${EXTRA_IMAGES}" | tr ',' ' '); do
        # Split the reference into repository and tag/digest.
        if [[ "${img}" == *@* ]]; then
            src_repo="${img%%@*}"
            src_ref="@${img#*@}"
            mirror_kind=digest
        else
            last_path="${img##*/}"
            if [[ "${last_path}" == *:* ]]; then
                src_repo="${img%:*}"
                src_ref=":${img##*:}"
            else
                src_repo="${img}"
                src_ref=""
            fi
            mirror_kind=tag
        fi
        dest_path="${src_repo##*/}"
        dest_repo="${MIRROR_REGISTRY_HOST}/extra/${dest_path}"
        # Resolve the digest first and copy that digest, not the tag. The
        # signature is named after the digest, so resolving it afterwards would
        # pair the mirrored image with the signature of whatever build the tag
        # had moved to in between, and the guest would then reject the image it
        # pulled.
        img_digest=$(skopeo inspect --format '{{.Digest}}' "docker://${img}" 2>/dev/null || true)
        if [[ "${img_digest}" != sha256:* ]]; then
            echo "ERROR: could not resolve the digest of ${img}" >&2
            exit 1
        fi
        echo "  Copying ${img} -> ${dest_repo}${src_ref}"
        skopeo copy --retry-times 3 --retry-delay 10s --all \
            "docker://${src_repo}@${img_digest}" \
            "docker://${dest_repo}${src_ref}" \
            "${DEST_TLS_ARGS[@]}" || { echo "ERROR: failed to copy ${img}" >&2; exit 1; }

        # Mirror the cosign signature when the source carries one. A sigstore
        # signature is a separate tag in the same repository, named after the
        # image digest, and copying the image does not bring it along. image-rs
        # looks for it beside the image it pulled, so it has to land in the
        # mirrored repository too. The tag is derived here rather than listed in
        # the job configuration: it changes whenever the source tag is moved to a
        # new build, and a stale one fails verification inside the guest.
        #
        # Absent and unreachable are not the same thing. An image with no
        # signature is mirrored unverified, but one whose signature exists and
        # cannot be fetched must not quietly lose its verification: that is a
        # failure, not a fallback.
        #
        # Only a manifest-unknown answer, the distribution error for a manifest
        # that does not exist, proves the image carries no signature. A looser
        # match such as "not found" would also accept a registry that hides
        # existence behind a generic 404, or an authentication failure phrased
        # that way, and would then admit the image unverified on a guess.
        sig_state=unsigned
        sig_tag="sha256-${img_digest#sha256:}.sig"
        if sig_err=$(skopeo inspect --raw "docker://${src_repo}:${sig_tag}" 2>&1 >/dev/null); then
            # --insecure-policy: a signature artifact is not itself signed, and a
            # registry like registry.redhat.io requires a signature on everything
            # it serves, so the default policy rejects copying the signature
            # with "A signature was required, but no signature exists". What the
            # artifact attests is checked by cosign in the guest against the KBS
            # key, not by the registry policy, so the policy adds nothing here.
            if ! skopeo --insecure-policy copy --retry-times 3 --retry-delay 10s --all \
                "docker://${src_repo}:${sig_tag}" \
                "docker://${dest_repo}:${sig_tag}" \
                "${DEST_TLS_ARGS[@]}" >/dev/null; then
                echo "ERROR: could not mirror the signature ${src_repo}:${sig_tag}" >&2
                exit 1
            fi
            echo "    mirrored cosign signature ${sig_tag}"
            sig_state=signed
        elif ! grep -qiE 'manifest unknown' <<<"${sig_err}"; then
            echo "ERROR: could not determine whether ${src_repo}:${sig_tag} exists: ${sig_err}" >&2
            exit 1
        fi
        printf '%s %s %s\n' "${src_repo}" "${dest_repo}" "${sig_state}" >> "${MIRRORED_IMAGES_MAP}"

        if [[ "${mirror_kind}" == "digest" ]]; then
            EXTRA_DIGEST_MIRRORS+=("${src_repo}|${dest_repo}")
        else
            EXTRA_TAG_MIRRORS+=("${src_repo}|${dest_repo}")
        fi
    done
fi

# Apply a mirror set or catalog source and stop the step if that fails. Copying
# the images is only half the job: without the redirect that points at them the
# cluster keeps pulling from the original registry, which a restricted network
# cannot reach. Reporting success on a failed apply leaves the failure to appear
# later, as an image pull error inside a workload.
#
# Reads the object on stdin, so it takes the place of `oc apply -f -`.
function apply_required() {
    local what="$1"

    if ! oc apply -f -; then
        echo "ERROR: failed to apply ${what}" >&2
        exit 1
    fi
}

if [[ -n "${CATALOG_SOURCE_IMAGE:-}" ]]; then
    echo "Mirroring Pre-GA catalog image to local registry..."
    catalog_repo=$(echo "${CATALOG_SOURCE_IMAGE}" | sed 's|:[^/]*$||' | sed 's|@.*||')
    catalog_tag=$(echo "${CATALOG_SOURCE_IMAGE}" | grep -o ':[^/]*$' | sed 's|:||' || echo "latest")
    catalog_dest="${MIRROR_REGISTRY_HOST}/$(echo "${catalog_repo}" | sed 's|[^/]*/||')"
    # Always copy: the tag (e.g. latest) moves to a new build, so an existing
    # tag in the mirror may be stale.
    echo "  Copying ${CATALOG_SOURCE_IMAGE} -> ${catalog_dest}:${catalog_tag}"
    skopeo copy --retry-times 3 --retry-delay 10s --all \
        "docker://${CATALOG_SOURCE_IMAGE}" \
        "docker://${catalog_dest}:${catalog_tag}" \
        "${DEST_TLS_ARGS[@]}" || { echo "ERROR: failed to copy catalog image" >&2; exit 1; }

    echo "Creating ITMS for catalog image..."
    cat <<EOFITMS | apply_required "the catalog tag mirror set"
apiVersion: config.openshift.io/v1
kind: ImageTagMirrorSet
metadata:
  name: pre-ga-catalog-mirror
spec:
  imageTagMirrors:
  - mirrors:
    - ${catalog_dest}
    source: ${catalog_repo}
EOFITMS
fi

if [[ -n "${CATALOG_SOURCE_IMAGE:-}" ]]; then
    # Pre-GA: images exist only in Konflux workspace (quay.io/redhat-user-workloads),
    # not in registry.redhat.io. Use skopeo to copy from Konflux and create IDMS.
    echo "Pre-GA mode: mirroring operator images from Konflux workspace..."

    # Download Konflux ImageMirrorSet to get source->mirror mappings
    konflux_mirror_url="https://raw.githubusercontent.com/openshift/sandboxed-containers-operator/refs/heads/devel/.tekton/images-mirror-set.yaml"
    curl -fsSL "${konflux_mirror_url}" -o "${work_dir}/konflux-mirror-set.yaml"

    # Get amd64 digest of the FBC image
    echo "Extracting image references from FBC catalog..."
    catalog_arch_digest=$(skopeo inspect --raw "docker://${CATALOG_SOURCE_IMAGE}" | \
        python3 -c "import sys,json; d=json.load(sys.stdin); [print(m['digest']) for m in d.get('manifests',[]) if m['platform']['architecture']=='amd64']")
    catalog_amd64="${CATALOG_SOURCE_IMAGE%%@*}"
    catalog_amd64="${catalog_amd64%%:*}@${catalog_arch_digest}"

    # Pull FBC image to OCI dir and extract catalog.json
    skopeo copy --retry-times 3 --retry-delay 10s "docker://${catalog_amd64}" "oci:${work_dir}/fbc-oci" "${DEST_TLS_ARGS[@]}"
    mkdir -p "${work_dir}/fbc-extracted"
    for blob in "${work_dir}"/fbc-oci/blobs/sha256/*; do
        if file "$blob" | grep -q "gzip"; then
            tar -xzf "$blob" -C "${work_dir}/fbc-extracted" 2>/dev/null || true
        fi
    done

    fbc_images=$(grep -rh '"image"' "${work_dir}/fbc-extracted/" 2>/dev/null | \
        grep -o '"image": *"[^"]*"' | sed 's/"image": *"//;s/"//' | grep -v "image/png" | sort -u || true)

    if [[ -z "${fbc_images}" ]]; then
        echo "ERROR: Could not extract images from FBC"
        exit 1
    fi

    echo "Images to mirror from Konflux:"
    echo "${fbc_images}"

    # For each image, find the Konflux source and copy to mirror
    # A copy that fails is recorded rather than swallowed: the count below only
    # has to be non-zero, so one failed image among several successful ones used
    # to let the step report success with an image missing from the mirror. The
    # operator then failed to pull it, hours later, as ImagePullBackOff.
    mirrored_count=0
    mirrored_failed=()
    for img in ${fbc_images}; do
        img_repo=$(echo "${img}" | sed 's|@.*||')
        img_digest=$(echo "${img}" | grep -o '@sha256:.*' || echo "")

        if [[ -z "${img_digest}" ]]; then
            continue
        fi

        # Find a Konflux mirror that carries this digest.
        if ! konflux_src=$(konflux_mirror_for "${img_repo}" "${img_digest}" "${work_dir}/konflux-mirror-set.yaml"); then
            echo "  ERROR: no Konflux repository carries ${img_repo}${img_digest}" >&2
            mirrored_failed+=("${img_repo}${img_digest}")
            continue
        fi

        dest_path=$(echo "${img_repo}" | sed 's|[^/]*/||')
        dest="docker://${MIRROR_REGISTRY_HOST}/${dest_path}"
        if skopeo inspect "${dest}${img_digest}" "${INSPECT_TLS_ARGS[@]}" &>/dev/null; then
            echo "  ${dest_path}${img_digest} already mirrored, skipping"
            mirrored_count=$((mirrored_count + 1))
            continue
        fi
        echo "  ${konflux_src}${img_digest} -> ${MIRROR_REGISTRY_HOST}/${dest_path}"
        if ! skopeo copy --retry-times 3 --retry-delay 10s --all \
            "docker://${konflux_src}${img_digest}" \
            "${dest}" \
            "${DEST_TLS_ARGS[@]}"; then
            echo "  ERROR: failed to copy ${img_repo}${img_digest}" >&2
            mirrored_failed+=("${img_repo}${img_digest}")
            continue
        fi
        mirrored_count=$((mirrored_count + 1))
    done

    if [[ ${#mirrored_failed[@]} -gt 0 ]]; then
        echo "ERROR: ${#mirrored_failed[@]} operator image(s) could not be mirrored:" >&2
        printf '  %s\n' "${mirrored_failed[@]}" >&2
        exit 1
    fi

    if [[ "${mirrored_count}" -eq 0 ]]; then
        echo "ERROR: no operator image was mirrored from Konflux" >&2
        exit 1
    fi

    echo "Creating IDMS for operator images..."
    cat <<EOFIDMS | apply_required "the Konflux operator IDMS"
apiVersion: config.openshift.io/v1
kind: ImageDigestMirrorSet
metadata:
  name: konflux-pre-ga
spec:
  imageDigestMirrors:
  - mirrors:
    - ${MIRROR_REGISTRY_HOST}/openshift-sandboxed-containers
    source: registry.redhat.io/openshift-sandboxed-containers
EOFIDMS

    cs_name="osc-pre-ga"
    echo "${cs_name}" > "${SHARED_DIR}/disconnected_catalog_source_name"

    echo "Creating CatalogSource ${cs_name}..."
    cat <<EOFCS | apply_required "the ${cs_name} CatalogSource"
apiVersion: operators.coreos.com/v1alpha1
kind: CatalogSource
metadata:
  name: ${cs_name}
  namespace: openshift-marketplace
spec:
  displayName: OSC Pre-GA
  image: ${catalog_dest}:${catalog_tag}
  publisher: QE
  sourceType: grpc
EOFCS

else
    # GA: use oc-mirror to mirror from official catalog
    echo "oc-mirror version:"
    oc-mirror version --v2 || oc-mirror --v2 version || echo "cannot get version"

    auth_file="${work_dir}/containers/auth.json"
    echo "Running oc-mirror v2 (mirror to mirror)..."
    unset REGISTRY_AUTH_FILE
    oc_mirror_args=(
        -c "${work_dir}/imageset-config.yaml"
        --workspace "file://${work_dir}/workspace"
        --authfile "${auth_file}"
        "docker://${MIRROR_REGISTRY_HOST}"
        --v2
    )
    if [[ "${USE_ACR}" != "true" ]]; then
        oc_mirror_args+=(--dest-tls-verify=false --src-tls-verify=false)
    fi
    oc-mirror "${oc_mirror_args[@]}"

    echo "oc-mirror completed successfully"

    results_dir="${work_dir}/workspace/working-dir/cluster-resources"
    if [[ ! -d "${results_dir}" ]]; then
        results_dir=$(find "${work_dir}" -type d -name "cluster-resources" 2>/dev/null | head -1 || true)
    fi

    echo "Applying generated cluster resources..."
    if [[ -n "${results_dir}" && -d "${results_dir}" ]]; then
        echo "Found cluster-resources at: ${results_dir}"
        ls -la "${results_dir}/"
        for f in "${results_dir}"/*.yaml; do
            if [[ -f "$f" ]]; then
                echo "=== Applying: $f ==="
                cat "$f"
                oc apply -f "$f"
            fi
        done
        cs_name=$(grep -l "kind: CatalogSource" "${results_dir}"/*.yaml 2>/dev/null | head -1 | xargs grep "name:" 2>/dev/null | head -1 | awk '{print $2}' || true)
        if [[ -n "${cs_name}" ]]; then
            echo "CatalogSource name: ${cs_name}"
            echo "${cs_name}" > "${SHARED_DIR}/disconnected_catalog_source_name"
        fi
    else
        echo "ERROR: No cluster-resources directory found"
        find "${work_dir}" -type f -name "*.yaml" 2>/dev/null
        exit 1
    fi
fi

# Trustee operator catalog and images. CoCo workloads need Trustee, which is
# not part of the OSC catalog, so it has to be mirrored separately: the catalog
# image itself, plus the operator images the catalog references (published to
# Konflux and listed in the trustee-fbc mirror set, since the catalog points at
# registry.redhat.io names that are only populated for GA releases).
TRUSTEE_CATALOG_SOURCE_IMAGE="${TRUSTEE_CATALOG_SOURCE_IMAGE:-}"
if [[ -n "${TRUSTEE_CATALOG_SOURCE_IMAGE}" ]]; then
    echo "Mirroring Trustee catalog ${TRUSTEE_CATALOG_SOURCE_IMAGE}..."

    trustee_catalog_src="${TRUSTEE_CATALOG_SOURCE_IMAGE}"
    if [[ "${trustee_catalog_src}" == *@* ]]; then
        trustee_catalog_repo="${trustee_catalog_src%%@*}"
        trustee_catalog_ref="@${trustee_catalog_src#*@}"
    else
        trustee_catalog_repo="${trustee_catalog_src%:*}"
        trustee_catalog_ref=":${trustee_catalog_src##*:}"
    fi
    trustee_catalog_dest="${MIRROR_REGISTRY_HOST}/${trustee_catalog_repo#*/}${trustee_catalog_ref}"
    echo "  Copying ${trustee_catalog_src} -> docker://${trustee_catalog_dest}"
    skopeo copy --retry-times 3 --retry-delay 10s --all \
        "docker://${trustee_catalog_src}" \
        "docker://${trustee_catalog_dest}" \
        "${DEST_TLS_ARGS[@]}" || { echo "ERROR: failed to copy trustee catalog image" >&2; exit 1; }
    # install-trustee-operator prefers this reference over the upstream image.
    printf '%s\n' "${trustee_catalog_dest}" > "${SHARED_DIR}/trustee_catalog_source_image"

    echo "Pre-GA Trustee mode: mirroring operator images from Konflux workspace..."
    trustee_mirror_set="${work_dir}/trustee-mirror-set.yaml"
    curl -fsSL "https://raw.githubusercontent.com/openshift/trustee-fbc/refs/heads/main/.tekton/images-mirror-set.yaml" \
        -o "${trustee_mirror_set}"

    echo "Extracting image references from the Trustee FBC..."
    trustee_arch_digest=$(skopeo inspect --raw "docker://${trustee_catalog_src}" | \
        python3 -c "import sys,json; d=json.load(sys.stdin); [print(m['digest']) for m in d.get('manifests',[]) if m['platform']['architecture']=='amd64']")
    trustee_catalog_amd64="${trustee_catalog_repo}@${trustee_arch_digest}"

    skopeo copy --retry-times 3 --retry-delay 10s "docker://${trustee_catalog_amd64}" "oci:${work_dir}/trustee-fbc-oci" "${DEST_TLS_ARGS[@]}"
    mkdir -p "${work_dir}/trustee-fbc-extracted"
    for blob in "${work_dir}"/trustee-fbc-oci/blobs/sha256/*; do
        if file "$blob" | grep -q "gzip"; then
            tar -xzf "$blob" -C "${work_dir}/trustee-fbc-extracted" 2>/dev/null || true
        fi
    done

    trustee_images=$(grep -rh '"image"' "${work_dir}/trustee-fbc-extracted/" 2>/dev/null | \
        grep -o '"image": *"[^"]*"' | sed 's/"image": *"//;s/"//' | grep -v "image/png" | sort -u || true)

    if [[ -z "${trustee_images}" ]]; then
        echo "ERROR: Could not extract images from the Trustee FBC" >&2
        exit 1
    fi

    echo "Images to mirror from Konflux:"
    echo "${trustee_images}"

    # As above: record failed copies so a partial mirror cannot pass the
    # non-zero count and let install-trustee skip its own mirror sets.
    trustee_mirrored_count=0
    trustee_failed=()
    for img in ${trustee_images}; do
        img_repo="${img%%@*}"
        img_digest=""
        [[ "${img}" == *@* ]] && img_digest="@${img#*@}"

        if [[ -z "${img_digest}" ]]; then
            continue
        fi

        if ! konflux_src=$(konflux_mirror_for "${img_repo}" "${img_digest}" "${trustee_mirror_set}"); then
            echo "  ERROR: no Konflux repository carries ${img_repo}${img_digest}" >&2
            trustee_failed+=("${img_repo}${img_digest}")
            continue
        fi

        dest_path="${img_repo#*/}"
        dest="docker://${MIRROR_REGISTRY_HOST}/${dest_path}"
        if skopeo inspect "${dest}${img_digest}" "${INSPECT_TLS_ARGS[@]}" &>/dev/null; then
            echo "  ${dest_path}${img_digest} already mirrored, skipping"
            trustee_mirrored_count=$((trustee_mirrored_count + 1))
            continue
        fi
        echo "  ${konflux_src}${img_digest} -> ${MIRROR_REGISTRY_HOST}/${dest_path}"
        if ! skopeo copy --retry-times 3 --retry-delay 10s --all \
            "docker://${konflux_src}${img_digest}" \
            "${dest}" \
            "${DEST_TLS_ARGS[@]}"; then
            echo "  ERROR: failed to copy ${img_repo}${img_digest}" >&2
            trustee_failed+=("${img_repo}${img_digest}")
            continue
        fi
        trustee_mirrored_count=$((trustee_mirrored_count + 1))
    done

    if [[ ${#trustee_failed[@]} -gt 0 ]]; then
        echo "ERROR: ${#trustee_failed[@]} Trustee image(s) could not be mirrored:" >&2
        printf '  %s\n' "${trustee_failed[@]}" >&2
        exit 1
    fi

    if [[ "${trustee_mirrored_count}" -eq 0 ]]; then
        echo "ERROR: no Trustee operator image was mirrored from Konflux" >&2
        exit 1
    fi

    trustee_namespaces=$(echo "${trustee_images}" | sed 's|@.*||' | \
        grep '^registry\.redhat\.io/' | sed 's|^registry\.redhat\.io/||' | \
        cut -d/ -f1 | sort -u || true)
    if [[ -n "${trustee_namespaces}" ]]; then
        echo "Creating IDMS for Trustee operator images..."
        {
            echo "apiVersion: config.openshift.io/v1"
            echo "kind: ImageDigestMirrorSet"
            echo "metadata:"
            echo "  name: trustee-pre-ga"
            echo "spec:"
            echo "  imageDigestMirrors:"
            for ns in ${trustee_namespaces}; do
                echo "  - mirrors:"
                echo "    - ${MIRROR_REGISTRY_HOST}/${ns}"
                echo "    source: registry.redhat.io/${ns}"
            done
        } | apply_required "the Trustee operator IDMS"
    fi
fi

if [[ ${#EXTRA_TAG_MIRRORS[@]} -gt 0 ]]; then
    echo "Creating ITMS for extra images..."
    {
        echo "apiVersion: config.openshift.io/v1"
        echo "kind: ImageTagMirrorSet"
        echo "metadata:"
        echo "  name: extra-images-mirror"
        echo "spec:"
        echo "  imageTagMirrors:"
        for entry in "${EXTRA_TAG_MIRRORS[@]}"; do
            echo "  - mirrors:"
            echo "    - ${entry##*|}"
            echo "    source: ${entry%%|*}"
        done
    } | apply_required "the extra image tag mirror set"
fi

if [[ ${#EXTRA_DIGEST_MIRRORS[@]} -gt 0 ]]; then
    echo "Creating IDMS for digest-pinned extra images..."
    {
        echo "apiVersion: config.openshift.io/v1"
        echo "kind: ImageDigestMirrorSet"
        echo "metadata:"
        echo "  name: extra-images-digest-mirror"
        echo "spec:"
        echo "  imageDigestMirrors:"
        for entry in "${EXTRA_DIGEST_MIRRORS[@]}"; do
            echo "  - mirrors:"
            echo "    - ${entry##*|}"
            echo "    source: ${entry%%|*}"
        done
    } | apply_required "the extra image digest mirror set"
fi

if [[ "${USE_ACR}" == "true" ]]; then
    echo "Using ACR with valid TLS certs, skipping additionalTrustedCA configuration"
else
    echo "Configuring additional trusted CA for mirror registry..."
    ca_name=$(oc get image.config.openshift.io/cluster -o=jsonpath="{.spec.additionalTrustedCA.name}" 2>/dev/null || echo "")
    if [[ -z "${ca_name}" || "${ca_name}" != "registry-config" ]]; then
        REGISTRY_HOST=$(echo "${MIRROR_REGISTRY_HOST}" | cut -d: -f1)
        QE_ADDITIONAL_CA_FILE="/var/run/vault/mirror-registry/client_ca.crt"

        oc create configmap registry-config \
            --from-file="${REGISTRY_HOST}..5000=${QE_ADDITIONAL_CA_FILE}" \
            -n openshift-config 2>/dev/null || echo "registry-config already exists"

        oc patch image.config.openshift.io/cluster \
            --patch '{"spec":{"additionalTrustedCA":{"name":"registry-config"}}}' \
            --type=merge
        echo "CA trust configured"
    else
        echo "CA trust already configured"
    fi
fi

echo "Disabling default CatalogSources (not mirrored)..."
oc patch operatorhub cluster --type=merge -p '{"spec":{"disableAllDefaultSources":true}}' || true

echo "Waiting for MCP to stabilize..."
sleep 30
if ! oc wait mcp --all --for=condition=Updated --timeout=1200s; then
    echo "ERROR: machine config pools did not finish updating; the image redirects are not live on every node" >&2
    oc get mcp || true
    exit 1
fi

# Recorded only now: the marker tells install-trustee-operator that the mirrored
# catalog and its redirects are authoritative and that it can skip applying and
# waiting for its own, so it has to mean "applied and rolled out", not "applied".
if [[ -n "${TRUSTEE_CATALOG_SOURCE_IMAGE:-}" ]]; then
    touch "${SHARED_DIR}/trustee-catalog-mirrored"
fi

if [[ -n "${cs_name}" ]]; then
    echo "Waiting for CatalogSource ${cs_name} to be READY..."
    for i in $(seq 1 30); do
        state=$(oc get catalogsource -n openshift-marketplace "${cs_name}" -o jsonpath='{.status.connectionState.lastObservedState}' 2>/dev/null || echo "")
        if [[ "${state}" == "READY" ]]; then
            echo "CatalogSource ${cs_name} is READY"
            break
        fi
        echo "  waiting... (${i}/30, state: ${state})"
        sleep 10
    done
    if [[ "${state}" != "READY" ]]; then
        echo "ERROR: CatalogSource ${cs_name} not READY after 5min"
        oc get catalogsource -n openshift-marketplace "${cs_name}" -o yaml || true
        oc get pods -n openshift-marketplace -l "olm.catalogSource=${cs_name}" -o yaml || true
        exit 1
    fi
fi

echo "CatalogSources status:"
oc get catalogsource -n openshift-marketplace || true

echo "Mirror operator step completed successfully"
