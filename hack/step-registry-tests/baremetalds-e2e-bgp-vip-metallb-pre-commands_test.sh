#!/usr/bin/env bash
# Focused checks for the authenticated MetalLB fixture.  These exercise the
# real Secret helper (not a stub) with a mocked oc, plus the inline and
# unauthenticated peer rendering.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
commands="$here/../../ci-operator/step-registry/baremetalds/e2e/bgp-vip/metallb/pre/baremetalds-e2e-bgp-vip-metallb-pre-commands.sh"
functions=$(mktemp)
applied=$(mktemp)
peer_out=$(mktemp)
apply_flag=$(mktemp)
annotate_flag=$(mktemp)
apply_args_file=$(mktemp)
trap 'rm -f "$functions" "$applied" "$peer_out" "$apply_flag" "$annotate_flag" "$apply_args_file"' EXIT

for fn in bgp_vip_neighbor copy_bgp_vip_secret peer_spec; do
  sed -n "/^${fn}()/,/^}/p" "$commands" >> "$functions"
done

# shellcheck disable=SC1090
source "$functions"

MARKER=baremetalds-bgp-vip-metallb-fixture
SAMPLE_SECRET='{"apiVersion":"v1","kind":"Secret","metadata":{"name":"bgp-vip-peer-192-168-111-1-test","namespace":"openshift-frr-k8s"},"type":"kubernetes.io/basic-auth","data":{"password":"dGVzdA=="}}'
APPLIED_JSON=$applied
MODE=secret
DEST_MODE=missing
APPLY_FAIL=0

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_contains() {
  local out=$1 want=$2
  grep -Fq -- "$want" <<<"$out" || fail "missing $want in: $out"
}

assert_not_contains() {
  local out=$1 unwanted=$2
  if grep -Fq -- "$unwanted" <<<"$out"; then
    fail "unexpected $unwanted in: $out"
  fi
}

reset_calls() {
  : > "$apply_flag"
  : > "$annotate_flag"
  : > "$apply_args_file"
}

apply_called() { [ -s "$apply_flag" ]; }
annotate_called() { [ -s "$annotate_flag" ]; }

oc() {
  local all="$*" field
  if [ "$1" = get ] && [ "$2" = frrconfiguration ]; then
    field=$(printf '%s' "${*: -1}" | sed 's/.*\]\.//; s/}$//')
    case "${MODE}:${field}" in
      secret:address) printf '%s\n' "192.168.111.1" ;;
      secret:passwordSecret.name) printf '%s\n' "bgp-vip-peer-192-168-111-1-test" ;;
      secret:passwordSecret.namespace) printf '%s\n' "openshift-frr-k8s" ;;
      secret:password) printf '%s\n' "" ;;
      secret:ebgpMultiHop) printf '%s\n' "true" ;;
      secret:holdTime) printf '%s\n' "90s" ;;
      secret:keepaliveTime) printf '%s\n' "30s" ;;
      secret:port) printf '%s\n' "179" ;;
      inline:address) printf '%s\n' "192.168.111.1" ;;
      inline:passwordSecret.name) printf '%s\n' "" ;;
      inline:passwordSecret.namespace) printf '%s\n' "" ;;
      inline:password) printf '%s\n' "fixture-password" ;;
      inline:ebgpMultiHop) printf '%s\n' "true" ;;
      inline:holdTime) printf '%s\n' "90s" ;;
      inline:keepaliveTime) printf '%s\n' "30s" ;;
      inline:port) printf '%s\n' "179" ;;
      unauth:address) printf '%s\n' "192.168.111.1" ;;
      unauth:*) printf '%s\n' "" ;;
      *) echo "unexpected frr call: $field" >&2; return 1 ;;
    esac
    return 0
  fi
  if [ "$1" = get ] && [ "$2" = secret ]; then
    case "$all" in
      *"-n metallb-system"*"-o jsonpath={.metadata.name}"*)
        case "$DEST_MODE" in
          missing|lookup-error) return 1 ;;
          *) return 0 ;;
        esac
        ;;
      *"-n metallb-system"*"-o jsonpath={.metadata.labels"*)
        if [ "$DEST_MODE" = ours ]; then
          printf '%s\n' "$MARKER"
        else
          printf '%s\n' "someone-else"
        fi
        return 0
        ;;
      *"-n metallb-system"*)
        if [ "$DEST_MODE" = lookup-error ]; then
          printf '%s\n' 'Error from server (Forbidden): secrets is forbidden' >&2
        else
          printf '%s\n' 'Error from server (NotFound): secrets "x" not found' >&2
        fi
        return 1
        ;;
      *"-n openshift-frr-k8s"*"-o json"*)
        printf '%s\n' "$SAMPLE_SECRET"
        return 0
        ;;
      *)
        echo "unexpected secret get: $all" >&2
        return 1
        ;;
    esac
  fi
  if [ "$1" = apply ]; then
    printf '1\n' > "$apply_flag"
    printf '%s\n' "$all" > "$apply_args_file"
    cat > "$APPLIED_JSON"
    if [ "$APPLY_FAIL" = 1 ]; then
      return 1
    fi
    return 0
  fi
  if [ "$1" = annotate ]; then
    printf '1\n' > "$annotate_flag"
    return 0
  fi
  echo "unexpected oc: $all" >&2
  return 1
}

# Success: create the missing mirrored Secret and render the peer Secret
# reference.  No client-side last-applied annotation may be present.
reset_calls
: > "$applied"
: > "$peer_out"
if ! peer_spec 192.168.111.1 > "$peer_out" 2>/dev/null; then
  fail "peer_spec failed on the success path"
fi
secret_out=$(cat "$peer_out")
assert_contains "$secret_out" "passwordSecret:"
assert_contains "$secret_out" "name: bgp-vip-peer-192-168-111-1-test"
assert_contains "$secret_out" "namespace: metallb-system"
assert_not_contains "$secret_out" "password: "
apply_called || fail "Secret mirror did not call oc apply"
annotate_called || fail "Secret mirror did not run the annotation cleanup"
apply_args=$(cat "$apply_args_file")
grep -Fq -- '--server-side' <<<"$apply_args" || fail "Secret mirror did not use server-side apply"
grep -Fq -- '--field-manager' <<<"$apply_args" || fail "Secret mirror did not use a field manager"
jq -e '.metadata.annotations["kubectl.kubernetes.io/last-applied-configuration"] == null' "$applied" >/dev/null ||
  fail "Secret mirror created a client-side last-applied annotation"
jq -e '.metadata.annotations["network.operator.openshift.io/bgp-vip-metalb-mirror-source"] != null' "$applied" >/dev/null ||
  fail "Secret mirror lost the ownership source annotation"
jq -e '.metadata.labels["app.kubernetes.io/managed-by"] == "'"$MARKER"'"' "$applied" >/dev/null ||
  fail "Secret mirror lost the ownership label"

# A failed oc apply must return before annotation cleanup and must not emit a
# peer spec.
reset_calls
DEST_MODE=missing
APPLY_FAIL=1
: > "$peer_out"
if peer_spec 192.168.111.1 > "$peer_out" 2>/dev/null; then
  fail "peer_spec succeeded after a failed oc apply"
fi
[ ! -s "$peer_out" ] || fail "peer spec emitted after a failed oc apply"
apply_called || fail "the failed oc apply was not attempted"
annotate_called && fail "annotation cleanup ran after a failed oc apply"

# A destination lookup error that is not NotFound must abort without an
# apply or an overwrite.
reset_calls
DEST_MODE=lookup-error
APPLY_FAIL=0
: > "$peer_out"
if peer_spec 192.168.111.1 > "$peer_out" 2>/dev/null; then
  fail "peer_spec succeeded after a destination lookup error"
fi
[ ! -s "$peer_out" ] || fail "peer spec emitted after a destination lookup error"
apply_called && fail "destination lookup error still applied the Secret"
annotate_called && fail "destination lookup error still ran annotation cleanup"

# An existing Secret without the ownership marker must not be overwritten.
reset_calls
DEST_MODE=unrelated
APPLY_FAIL=0
: > "$peer_out"
if peer_spec 192.168.111.1 > "$peer_out" 2>/dev/null; then
  fail "peer_spec overwrote an unrelated Secret"
fi
[ ! -s "$peer_out" ] || fail "peer spec emitted for an unrelated Secret"
apply_called && fail "unrelated Secret was applied"
annotate_called && fail "unrelated Secret annotation cleanup ran"

# Inline and unauthenticated fallback paths are unchanged.
reset_calls
MODE=inline
DEST_MODE=missing
APPLY_FAIL=0
: > "$peer_out"
if ! peer_spec 192.168.111.1 > "$peer_out" 2>/dev/null; then
  fail "peer_spec failed on the inline-password path"
fi
inline_out=$(cat "$peer_out")
assert_contains "$inline_out" 'password: "fixture-password"'
assert_not_contains "$inline_out" "passwordSecret:"
apply_called && fail "inline path mirrored a Secret"

reset_calls
MODE=unauth
: > "$peer_out"
if ! peer_spec 192.168.111.1 > "$peer_out" 2>/dev/null; then
  fail "peer_spec failed on the unauthenticated path"
fi
unauth_out=$(cat "$peer_out")
assert_not_contains "$unauth_out" "password"
assert_not_contains "$unauth_out" "passwordSecret:"
apply_called && fail "unauthenticated path mirrored a Secret"

# Pin the safety-critical helper shape.
copy_fn=$(sed -n '/^copy_bgp_vip_secret()/,/^}/p' "$commands")
grep -Fq -- '--server-side' <<<"$copy_fn" || fail "helper must use server-side apply"
grep -Fq -- '--field-manager' <<<"$copy_fn" || fail "helper must use a field manager"
grep -Fq -- 'refusing to overwrite Secret' <<<"$copy_fn" || fail "helper must refuse unrelated Secrets"
grep -Fq -- 'failed to look up Secret' <<<"$copy_fn" || fail "helper must reject non-NotFound lookup errors"
grep -Fq -- 'failed to mirror the bgp-vip password Secret' <<<"$copy_fn" || fail "helper must propagate the mirror pipeline failure"

echo "PASS: MetalLB fixture Secret mirror covers success, failed apply, lookup error, unrelated Secret, inline, and unauthenticated paths"
