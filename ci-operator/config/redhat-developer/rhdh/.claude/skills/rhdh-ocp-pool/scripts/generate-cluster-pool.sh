#!/usr/bin/env bash
# Generate a new RHDH Hive ClusterPool YAML for a target OCP version.
#
# The imageSetRef is looked up from existing cluster pools across the entire
# openshift/release repository (not just RHDH pools) to ensure alignment.
# If no pool for the target version exists anywhere in the repo, the script
# errors out rather than guessing a patch version.
#
# The version_stream label comes from the ClusterImageSet the imageSetRef points
# at, or from a pool that already uses exactly that imageSetRef, so the new pool
# always follows the stream of its payload (e.g. 4-stable, 4-dev-preview).
#
# Usage:
#   generate-cluster-pool.sh --version 4.23
#   generate-cluster-pool.sh --version 4.23 --reference 4.22
#   generate-cluster-pool.sh --version 4.23 --architecture arm64
#   generate-cluster-pool.sh --version 4.23 --size 1
#   generate-cluster-pool.sh --version 4.23 --size 6 --max-size 25
#   generate-cluster-pool.sh --version 4.23 --pool-dir <path> --all-pools-dir <path>
#
# Defaults: --architecture amd64 and --size 0 (cold, so the first claim installs
# a cluster on demand). --max-size defaults to 2, or to --size when the requested
# size is larger; an explicit --max-size must be at least --size.
#
# Must be run from the root of the openshift/release repository.
# Requires: yq (v4+)

set -euo pipefail

POOL_DIR="clusters/hosted-mgmt/hive-pools-rhdh"
ALL_POOLS_DIR="clusters/hosted-mgmt"
OCP_VERSION=""
REFERENCE_VERSION=""
ARCHITECTURE="amd64"
POOL_SIZE=0
POOL_MAX_SIZE=""
DRY_RUN=false

USAGE="Usage: $0 --version X.Y [--reference X.Y] [--architecture amd64|arm64] [--size N] [--max-size N] [--dry-run] [--pool-dir <path>] [--all-pools-dir <path>]"

# Options that take a value must not be last on the command line, otherwise
# ${2} would trip `set -u` with an unhelpful "unbound variable" message.
need_value() {
  if [[ $# -lt 2 || -z "$2" ]]; then
    echo "ERROR: $1 requires a value" >&2
    echo "$USAGE" >&2
    exit 1
  fi
}

# Latest standard us-east-2 pool matching the given file name glob.
latest_us_east_2_pool() {
  find "$POOL_DIR" -maxdepth 1 -type f -name "$1" | sort -V | tail -1
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --version|-v)
      need_value "$@"
      OCP_VERSION="$2"
      shift 2
      ;;
    --reference|-r)
      need_value "$@"
      REFERENCE_VERSION="$2"
      shift 2
      ;;
    --architecture|-a)
      need_value "$@"
      ARCHITECTURE="$2"
      shift 2
      ;;
    --size|-s)
      need_value "$@"
      POOL_SIZE="$2"
      shift 2
      ;;
    --max-size|-m)
      need_value "$@"
      POOL_MAX_SIZE="$2"
      shift 2
      ;;
    --pool-dir|-d)
      need_value "$@"
      POOL_DIR="$2"
      shift 2
      ;;
    --all-pools-dir)
      need_value "$@"
      ALL_POOLS_DIR="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    *)
      echo "$USAGE" >&2
      exit 1
      ;;
  esac
done

if [[ -z "$OCP_VERSION" ]]; then
  echo "ERROR: --version is required (e.g., --version 4.23)" >&2
  exit 1
fi

if [[ ! "$OCP_VERSION" =~ ^[0-9]+\.[0-9]+$ ]]; then
  echo "ERROR: Version must be in X.Y format (e.g., 4.23), got: ${OCP_VERSION}" >&2
  exit 1
fi

case "$ARCHITECTURE" in
  amd64|arm64) ;;
  *)
    echo "ERROR: Architecture must be amd64 or arm64, got: ${ARCHITECTURE}" >&2
    exit 1
    ;;
esac

if [[ ! "$POOL_SIZE" =~ ^(0|[1-9][0-9]*)$ ]]; then
  echo "ERROR: --size must be a non-negative integer, got: ${POOL_SIZE}" >&2
  exit 1
fi

if (( ${#POOL_SIZE} > 9 )); then
  echo "ERROR: --size is unreasonably large, got: ${POOL_SIZE}" >&2
  exit 1
fi

# --max-size is optional: without it the ceiling is 2, raised to --size when the
# requested size is larger, so a bare "--size 6" still produces a valid pool.
if [[ -z "$POOL_MAX_SIZE" ]]; then
  POOL_MAX_SIZE=2
  if (( POOL_SIZE > POOL_MAX_SIZE )); then
    echo "Note: --max-size not set; raising the ceiling from 2 to ${POOL_SIZE}" >&2
    POOL_MAX_SIZE="$POOL_SIZE"
  fi
else
  if [[ ! "$POOL_MAX_SIZE" =~ ^(0|[1-9][0-9]*)$ ]]; then
    echo "ERROR: --max-size must be a positive integer, got: ${POOL_MAX_SIZE}" >&2
    exit 1
  fi
  if (( ${#POOL_MAX_SIZE} > 9 )); then
    echo "ERROR: --max-size is unreasonably large, got: ${POOL_MAX_SIZE}" >&2
    exit 1
  fi
  if (( POOL_MAX_SIZE < 1 )); then
    echo "ERROR: --max-size must be a positive integer, got: ${POOL_MAX_SIZE}" >&2
    exit 1
  fi
  if (( POOL_SIZE > POOL_MAX_SIZE )); then
    echo "ERROR: --size (${POOL_SIZE}) cannot exceed --max-size (${POOL_MAX_SIZE})" >&2
    exit 1
  fi
fi

if ! command -v yq &>/dev/null; then
  echo "ERROR: yq (v4+) is required but not found" >&2
  exit 1
fi

if [[ ! -d "$POOL_DIR" ]]; then
  echo "ERROR: Pool directory not found: ${POOL_DIR}" >&2
  exit 1
fi

MAJOR="${OCP_VERSION%%.*}"
MINOR="${OCP_VERSION#*.}"
NEXT_MINOR=$((MINOR + 1))
DASH_VER="${MAJOR}-${MINOR}"
TARGET_FILE="${POOL_DIR}/rhdh-ocp-${DASH_VER}-0-${ARCHITECTURE}-aws-us-east-2_clusterpool.yaml"

# amd64 pools reuse the original install-config secret and name, other
# architectures get a dedicated secret and an architecture token in the name
# (e.g. rhdh-arm64-4-22-us-east-2 with rhdh-aws-arm64-us-east-2)
if [[ "$ARCHITECTURE" == "amd64" ]]; then
  INSTALL_CONFIG_SECRET="rhdh-aws-us-east-2"
  POOL_NAME="rhdh-${DASH_VER}-us-east-2"
else
  INSTALL_CONFIG_SECRET="rhdh-aws-${ARCHITECTURE}-us-east-2"
  POOL_NAME="rhdh-${ARCHITECTURE}-${DASH_VER}-us-east-2"
fi

# Check if target already exists. A dry run never writes, so it may be used to
# preview an existing pool (e.g. to verify the checked-in file is reproducible).
if [[ -f "$TARGET_FILE" ]] && ! $DRY_RUN; then
  echo "ERROR: Cluster pool already exists: ${TARGET_FILE}" >&2
  exit 1
fi

# ---------------------------------------------------------------
# 1. Find the imageSetRef from existing pools across the ENTIRE repo
# ---------------------------------------------------------------
echo "Looking up imageSetRef for OCP ${OCP_VERSION} across ${ALL_POOLS_DIR}/ ..." >&2

# Candidate imageSetRefs are the exact .spec.imageSetRef.name of pools targeting
# the requested X.Y. grep only narrows the files; yq reads the field so that a
# version mentioned elsewhere in a pool file cannot be picked up.
POOL_REFS=""
if [[ -d "$ALL_POOLS_DIR" ]]; then
  POOL_REFS=$(
    grep -rlF --include='*_clusterpool.yaml' "ocp-release-${MAJOR}.${MINOR}." "$ALL_POOLS_DIR" 2>/dev/null |
      while IFS= read -r pool_file; do
        yq -r '.spec.imageSetRef.name // ""' "$pool_file" 2>/dev/null || true
      done |
      grep -E "^ocp-release-${MAJOR}\.${MINOR}\." |
      sort -V -u || true
  )
fi

if [[ -z "$POOL_REFS" ]]; then
  echo "ERROR: No existing cluster pool in the repo uses OCP ${OCP_VERSION}." >&2
  echo "Cannot determine the correct imageSetRef. A ClusterImageSet for ${OCP_VERSION}" >&2
  echo "must exist on the cluster before a pool can be created." >&2
  echo "" >&2
  echo "Check if OCP ${OCP_VERSION} has been released and image sets have been" >&2
  echo "added to the repo. You can search with:" >&2
  echo "  grep -r 'ocp-release-${MAJOR}.${MINOR}' ${ALL_POOLS_DIR}/" >&2
  exit 1
fi

# arm64 nodes can only boot a multi-arch payload, so an x86-64/amd64-only image
# set is not a usable candidate even when it carries the highest patch version.
COMPATIBLE_REFS="$POOL_REFS"
if [[ "$ARCHITECTURE" == "arm64" ]]; then
  COMPATIBLE_REFS=$(printf '%s\n' "$POOL_REFS" |
    grep -- '-multi-for-' |
    grep -v -e '-x86-64-' -e '-amd64-' || true)
fi

if [[ -z "$COMPATIBLE_REFS" ]]; then
  echo "ERROR: No pool in the repo uses a multi-arch ClusterImageSet for OCP ${OCP_VERSION}." >&2
  echo "arm64 pools require an image set name containing -multi-for-." >&2
  echo "Pools for ${OCP_VERSION} use:" >&2
  while IFS= read -r ref; do
    echo "  ${ref}" >&2
  done <<< "$POOL_REFS"
  exit 1
fi

IMAGE_SET_REF=$(printf '%s\n' "$COMPATIBLE_REFS" | sort -V | tail -1)

echo "Found imageSetRef: ${IMAGE_SET_REF}" >&2

# ---------------------------------------------------------------
# 1b. Resolve version_stream from the matching ClusterImageSet,
#     falling back to a pool that uses the same imageSetRef
# ---------------------------------------------------------------
# version_stream is a property of the payload: it must come from the
# ClusterImageSet the ref points at, or from a pool already using exactly this
# ref. It must never come from the template pool (which may target another
# stream) or from a hard-coded "<major>-stable".
VERSION_STREAM=""
if [[ -d "$ALL_POOLS_DIR" ]]; then
  while IFS= read -r cis_file; do
    [[ -n "$cis_file" ]] || continue
    cis_name=$(yq -r '.metadata.name // ""' "$cis_file" 2>/dev/null || true)
    [[ "$cis_name" == "$IMAGE_SET_REF" ]] || continue
    cis_stream=$(yq -r '.metadata.annotations.version_stream // ""' "$cis_file" 2>/dev/null || true)
    if [[ -n "$cis_stream" && "$cis_stream" != "null" ]]; then
      VERSION_STREAM="$cis_stream"
      break
    fi
  done < <(grep -rlF --include='*clusterimageset*.yaml' "name: ${IMAGE_SET_REF}" "$ALL_POOLS_DIR" 2>/dev/null || true)
fi

if [[ -z "$VERSION_STREAM" && -d "$ALL_POOLS_DIR" ]]; then
  while IFS= read -r pool_file; do
    [[ -n "$pool_file" ]] || continue
    pool_ref=$(yq -r '.spec.imageSetRef.name // ""' "$pool_file" 2>/dev/null || true)
    [[ "$pool_ref" == "$IMAGE_SET_REF" ]] || continue
    pool_stream=$(yq -r '.metadata.labels.version_stream // ""' "$pool_file" 2>/dev/null || true)
    if [[ -n "$pool_stream" && "$pool_stream" != "null" ]]; then
      VERSION_STREAM="$pool_stream"
      break
    fi
  done < <(grep -rlF --include='*_clusterpool.yaml' "name: ${IMAGE_SET_REF}" "$ALL_POOLS_DIR" 2>/dev/null || true)
fi

if [[ -z "$VERSION_STREAM" ]]; then
  echo "ERROR: Cannot determine version_stream for ${IMAGE_SET_REF}." >&2
  echo "No ClusterImageSet under ${ALL_POOLS_DIR} with that exact metadata.name sets" >&2
  echo "metadata.annotations.version_stream, and no pool using that exact" >&2
  echo "spec.imageSetRef.name sets metadata.labels.version_stream." >&2
  echo "Add the ClusterImageSet (or the pool label) first; guessing the stream" >&2
  echo "could point the new pool at the wrong payload." >&2
  exit 1
fi

echo "Found version_stream: ${VERSION_STREAM}" >&2

# ---------------------------------------------------------------
# 2. Find the reference RHDH pool to use as template
# ---------------------------------------------------------------
if [[ -n "$REFERENCE_VERSION" ]]; then
  REF_MAJOR="${REFERENCE_VERSION%%.*}"
  REF_MINOR="${REFERENCE_VERSION#*.}"
  REF_FILE="${POOL_DIR}/rhdh-ocp-${REF_MAJOR}-${REF_MINOR}-0-${ARCHITECTURE}-aws-us-east-2_clusterpool.yaml"
  if [[ ! -f "$REF_FILE" && "$ARCHITECTURE" != "amd64" ]]; then
    # No pool of this architecture for the reference version yet: fall back to
    # the amd64 pool as the structural template, only the arch-specific fields
    # are rewritten below.
    REF_FILE="${POOL_DIR}/rhdh-ocp-${REF_MAJOR}-${REF_MINOR}-0-amd64-aws-us-east-2_clusterpool.yaml"
  fi
  if [[ ! -f "$REF_FILE" ]]; then
    echo "ERROR: Reference pool not found: ${REF_FILE}" >&2
    exit 1
  fi
else
  # Use the latest standard us-east-2 pool as template. Anchor on us-east-2 so
  # regional (us-east-1) and fips pools are never used, and prefer the requested
  # architecture, falling back to amd64 when it has no pool yet.
  REF_FILE=""
  if [[ "$ARCHITECTURE" != "amd64" ]]; then
    REF_FILE=$(latest_us_east_2_pool "rhdh-ocp-*-0-${ARCHITECTURE}-aws-us-east-2_clusterpool.yaml")
  fi
  if [[ -z "$REF_FILE" ]]; then
    REF_FILE=$(latest_us_east_2_pool "rhdh-ocp-*-0-amd64-aws-us-east-2_clusterpool.yaml")
  fi
  if [[ -z "$REF_FILE" ]]; then
    echo "ERROR: No standard us-east-2 RHDH cluster pool found in ${POOL_DIR}" >&2
    echo "Expected a file matching rhdh-ocp-*-0-<architecture>-aws-us-east-2_clusterpool.yaml" >&2
    exit 1
  fi
  # Extract reference version from the file
  REFERENCE_VERSION=$(yq -r '.metadata.labels.version // ""' "$REF_FILE" 2>/dev/null || true)
fi

echo "Using reference pool: $(basename "$REF_FILE") (OCP ${REFERENCE_VERSION})" >&2

# ---------------------------------------------------------------
# 3. Generate the new pool YAML
# ---------------------------------------------------------------

# Always render into a temporary file and rename it into place only after every
# yq expression succeeded, so a failure never leaves a partial target behind.
if $DRY_RUN; then
  WORK_FILE=$(mktemp "${TMPDIR:-/tmp}/rhdh-cluster-pool.XXXXXX")
else
  WORK_FILE=$(mktemp "${TARGET_FILE}.tmp.XXXXXX")
fi
trap 'rm -f "$WORK_FILE"' EXIT
cp "$REF_FILE" "$WORK_FILE"

# Update version-specific fields. Values are passed through the environment and
# read with strenv()/env(), so a value containing a quote cannot break the program.
OCP_VERSION="$OCP_VERSION" \
VERSION_LOWER="${MAJOR}.${MINOR}.0-0" \
VERSION_UPPER="${MAJOR}.${NEXT_MINOR}.0-0" \
VERSION_STREAM="$VERSION_STREAM" \
ARCHITECTURE="$ARCHITECTURE" \
POOL_NAME="$POOL_NAME" \
IMAGE_SET_REF="$IMAGE_SET_REF" \
INSTALL_CONFIG_SECRET="$INSTALL_CONFIG_SECRET" \
POOL_SIZE="$POOL_SIZE" \
POOL_MAX_SIZE="$POOL_MAX_SIZE" \
yq -i '
  .metadata.labels.version = strenv(OCP_VERSION) |
  .metadata.labels.version_lower = strenv(VERSION_LOWER) |
  .metadata.labels.version_upper = strenv(VERSION_UPPER) |
  .metadata.labels.version_stream = strenv(VERSION_STREAM) |
  .metadata.labels.architecture = strenv(ARCHITECTURE) |
  .metadata.name = strenv(POOL_NAME) |
  .spec.imageSetRef.name = strenv(IMAGE_SET_REF) |
  .spec.installConfigSecretTemplateRef.name = strenv(INSTALL_CONFIG_SECRET) |
  .spec.size = env(POOL_SIZE) |
  .spec.maxSize = env(POOL_MAX_SIZE) |
  del(.spec.runningCount)
' "$WORK_FILE"

echo "" >&2
if $DRY_RUN; then
  echo "Dry-run: showing generated YAML (no file written)" >&2
  echo "Target would be: ${TARGET_FILE}" >&2
  OUTPUT_FILE="$WORK_FILE"
else
  # mktemp creates 0600 files; keep the committed pool readable like its peers
  chmod 0644 "$WORK_FILE"
  mv "$WORK_FILE" "$TARGET_FILE"
  echo "Generated: ${TARGET_FILE}" >&2
  OUTPUT_FILE="$TARGET_FILE"
fi
echo "" >&2
echo "Fields set:" >&2
echo "  metadata.labels.version:      ${OCP_VERSION}" >&2
echo "  metadata.labels.version_lower: ${MAJOR}.${MINOR}.0-0" >&2
echo "  metadata.labels.version_upper: ${MAJOR}.${NEXT_MINOR}.0-0" >&2
echo "  metadata.labels.version_stream: ${VERSION_STREAM}" >&2
echo "  metadata.labels.architecture: ${ARCHITECTURE}" >&2
echo "  metadata.name:                ${POOL_NAME}" >&2
echo "  spec.imageSetRef.name:        ${IMAGE_SET_REF}" >&2
echo "  spec.installConfigSecretTemplateRef.name: ${INSTALL_CONFIG_SECRET}" >&2
echo "  spec.size:                    ${POOL_SIZE}" >&2
echo "  spec.maxSize:                 ${POOL_MAX_SIZE}" >&2
echo "  spec.runningCount:            (removed — lean start)" >&2
echo "" >&2
echo "imageSetRef aligned with other pools in the repo." >&2

# Print the generated YAML to stdout
cat "$OUTPUT_FILE"
