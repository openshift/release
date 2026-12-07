#!/bin/bash
# Run locally with: bash hack/test-rhdh-osl-rc.sh
set -euo pipefail

step="$(dirname "$0")/../ci-operator/step-registry/redhat-developer/rhdh-plugin-export-overlays/ocp/helm/osl-rc"
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT
export FIXTURE="$fixture" SHARED_DIR="$fixture" JOB_TYPE=periodic
MULTISTAGE_PARAM_OVERRIDE_OSL_IIB="registry-proxy.engineering.redhat.com/rh-osbs/iib@sha256:$(printf '%064d' 1)"
export MULTISTAGE_PARAM_OVERRIDE_OSL_IIB
export MULTISTAGE_PARAM_OVERRIDE_OSL_STARTING_CSV=logic-operator.v1.2.3
export MULTISTAGE_PARAM_OVERRIDE_OSL_CHANNEL=stable MULTISTAGE_PARAM_OVERRIDE_OSL_OPERATOR_DIGEST=
mkdir "$fixture/registry" "$fixture/bin"
export TEST_AUTH='{"auths":{"brew.registry.redhat.io":{"auth":"ZmFrZTpmYWtl"},"registry.stage.redhat.io":{"auth":"ZmFrZTpmYWtl"}}}'
printf '%s' "$TEST_AUTH" > "$fixture/worker-auth.json"
printf '%s\n' '{"user":"fake","password":"fake"}' > "$fixture/registry/registry_brew.json"
cp "$fixture/registry/registry_brew.json" "$fixture/registry/registry_stage.json"
# shellcheck disable=SC2016 # Expand FIXTURE in the step, not in sed.
sed 's|/var/run/vault/mirror-registry|${FIXTURE}/registry|' "$step/"*-commands.sh > "$fixture/step.sh"

cat > "$fixture/bin/oc" <<'MOCK'
#!/bin/bash
set -euo pipefail
case "$*" in
  "version -o json") echo '{"openshiftVersion":"4.22.1"}' ;;
  "image info "*)
    [[ "$LABEL" != unreadable ]] || exit 1
    jq -n --arg label "$LABEL" '{config:{config:{Labels:(if $label == "" then {} else {"com.redhat.index.delivery.version":$label} end)}}}'
    ;;
  "image extract "*)
    for arg in "$@"; do
      if [[ "$arg" == /configs/:* ]]; then
        echo '{"schema":"olm.bundle","package":"logic-operator","name":"logic-operator.v1.2.3","relatedImages":[{"image":"registry.redhat.io/openshift-serverless-1/logic-rhel9-operator@sha256:abcd"}]}' > "${arg#/configs/:}/bundle.json"
      fi
    done
    ;;
  *"get secret pull-secret "*)
    printf '%s' "$TEST_AUTH" | base64 -w0
    ;;
  "get mcp worker -o json")
    if [[ ! -e "$FIXTURE/mutations" ]]; then READY=1; fi
    jq -n --arg ready "$READY" '{spec:{configuration:{name:"rendered-worker-same"}},status:{configuration:{name:"rendered-worker-same"},conditions:[{type:"Updated",status:"True"},{type:"Updating",status:"False"}],machineCount:1,updatedMachineCount:1,readyMachineCount:($ready|tonumber),unavailableMachineCount:0,degradedMachineCount:0}}'
    ;;
  "get mc rendered-worker-same "*)
    jq -n --rawfile mirrors "$FIXTURE/registries.conf" --rawfile auth "$FIXTURE/worker-auth.json" '
      def file($path; $data): {path:$path,contents:{source:("data:;base64," + ($data | @base64))}};
      {spec:{config:{storage:{files:[file("/etc/containers/registries.conf"; $mirrors), file("/var/lib/kubelet/config.json"; $auth)]}}}}'
    ;;
  *"delete catalogsource "*|*"apply -f -"*)
    printf '%s\n' "$*" >> "$FIXTURE/mutations"
    if [[ "$*" == *"apply -f -" ]]; then cat > /dev/null; fi
    ;;
  *) echo "Unexpected oc call: $*" >&2; exit 2 ;;
esac
MOCK
printf '#!/bin/bash\nexit 0\n' > "$fixture/bin/sleep"
chmod +x "$fixture/bin/"*
export PATH="$fixture/bin:$PATH"
cat > "$fixture/registries.conf" <<'CONF'
[[registry]]
location = "registry-proxy.engineering.redhat.com"
[[registry.mirror]]
location = "brew.registry.redhat.io"
[[registry]]
location = "registry.stage.redhat.io"
[[registry.mirror]]
location = "brew.registry.redhat.io"
[[registry]]
location = "registry.redhat.io/openshift-serverless-1/logic-rhel9-operator"
[[registry.mirror]]
location = "brew.registry.redhat.io/rh-osbs/openshift-serverless-1-logic-rhel9-operator"
CONF

run() {
  local label="$1" override="$2" ready="$3" expected="$4" status=0
  rm -f "$fixture/mutations" "$fixture/osl-rc.env"
  LABEL="$label" MULTISTAGE_PARAM_OVERRIDE_OSL_OCP_VERSION="$override" READY="$ready" \
    bash "$fixture/step.sh" > "$fixture/log" 2>&1 || status=$?
  if [[ "$expected" == success ]]; then
    if [[ "$status" == 0 && -s "$fixture/osl-rc.env" ]]; then return 0; fi
  elif [[ "$status" == 1 && ! -e "$fixture/osl-rc.env" ]] && grep -Fq "$expected" "$fixture/log"; then
    if [[ "$expected" == *"OSL image mirror"* ]]; then
      if [[ -s "$fixture/mutations" ]] && ! grep -q 'catalogsource' "$fixture/mutations"; then return 0; fi
    elif [[ ! -e "$fixture/mutations" ]]; then
      return 0
    fi
  fi
  cat "$fixture/log" >&2
  echo "FAIL: label='$label' override='$override' ready=$ready expected='$expected' exit=$status" >&2
  return 1
}
case "${1:-all}" in
  mirror|all)
    run v4.22 '' 1 success
    printf '{}' > "$fixture/worker-auth.json"
    run v4.22 '' 1 'MachineConfigPool did not apply the registry credentials'
    printf '%s' "$TEST_AUTH" > "$fixture/worker-auth.json"
    run v4.22 '' 0 'MachineConfigPool did not apply the OSL image mirror'
    mv "$fixture/registries.conf" "$fixture/registries.full"
    head -n -1 "$fixture/registries.full" > "$fixture/registries.conf"
    run v4.22 '' 1 'MachineConfigPool did not apply the OSL image mirror'
    mv "$fixture/registries.full" "$fixture/registries.conf"
    ;;
esac
case "${1:-all}" in
  minor|all)
    run v4.21 '' 1 'catalog targets OCP 4.21'
    run v4.21 4.22 1 'catalog targets OCP 4.21'
    run '' '' 1 'set OSL_OCP_VERSION'
    run '' 4.22 1 success
    run bogus 4.22 1 'invalid OCP minor label'
    run unreadable 4.22 1 'unable to read the candidate catalog'
    ;;
esac
echo 'PASS: OSL RC fixture checks'
