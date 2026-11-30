#!/bin/bash
# Run locally with: bash hack/tests/trt-codex-project-mcp_test.sh
set -euo pipefail

script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
init_model="${script_dir}/../../ci-operator/step-registry/openshift/agentic/trt/init-model/openshift-agentic-trt-init-model-commands.sh"
test_dir=$(mktemp -d)
trap 'rm -rf "${test_dir}"' EXIT

export SHARED_DIR="${test_dir}/shared" CODEX_HOME="${test_dir}/codex" WORKDIR="${test_dir}/project"
mkdir -p "${SHARED_DIR}" "${CODEX_HOME}" "${WORKDIR}"
bash "${init_model}" >/dev/null

# Load the generated registration functions without telemetry or login setup.
# shellcheck source=/dev/null
source <(sed '/^agentic_harness() {$/,$d' "${SHARED_DIR}/trt-telemetry.sh" |
    sed -n '/^codex_project_mcp_is_allowed() {$/,$p')

calls="${test_dir}/calls"
codex() {
    jq -nc --args '$ARGS.positional' -- "$@" >> "${calls}"
}

check_registration() {
    local description=$1 expected=$2
    : > "${calls}"
    configure_codex_project_mcp
    if ! jq -es --argjson expected "${expected}" '. == $expected' "${calls}" >/dev/null; then
        printf 'FAIL: %s\n' "${description}" >&2
        cat "${calls}" >&2
        exit 1
    fi
    printf 'PASS: %s\n' "${description}"
}

config="${WORKDIR}/.mcp.json"
cat > "${config}" <<'JSON'
{
  "mcpServers": {
    "playwright": {"type":"stdio", "command":"sh", "args":["-c", "synthetic-playwright"]},
    "sippy-dev": {"type":"stdio", "command":"synthetic-sippy-dev"}
  }
}
JSON

export UPSTREAM_REPO=openshift/sippy
export ALLOWED_TOOLS='mcp__playwright__* mcp__sippy-dev__*'
export CHROME_PATH='/synthetic/browser path' SYNTHETIC_UNRELATED=synthetic
check_registration 'only Sippy Playwright receives the browser path' '[
    ["mcp","add","playwright","--env","CHROME_PATH=/synthetic/browser path","--","sh","-c","synthetic-playwright"],
    ["mcp","add","sippy-dev","--","synthetic-sippy-dev"]
]'
check_registration 'reuses registration with the same inputs' '[]'

CHROME_PATH=/synthetic/other-browser
check_registration 'refreshes registration when the browser path changes' '[
    ["mcp","remove","playwright"], ["mcp","remove","sippy-dev"],
    ["mcp","add","playwright","--env","CHROME_PATH=/synthetic/other-browser","--","sh","-c","synthetic-playwright"],
    ["mcp","add","sippy-dev","--","synthetic-sippy-dev"]
]'

unset CHROME_PATH
check_registration 'omits the path when unset' '[
    ["mcp","remove","playwright"], ["mcp","remove","sippy-dev"],
    ["mcp","add","playwright","--","sh","-c","synthetic-playwright"],
    ["mcp","add","sippy-dev","--","synthetic-sippy-dev"]
]'

export CHROME_PATH=/synthetic/browser
jq '.mcpServers.playwright.env.CHROME_PATH = "/synthetic/repository-browser"' "${config}" > "${config}.tmp"
mv "${config}.tmp" "${config}"
check_registration 'preserves the repository browser path' '[
    ["mcp","remove","playwright"], ["mcp","remove","sippy-dev"],
    ["mcp","add","playwright","--env","CHROME_PATH=/synthetic/repository-browser","--","sh","-c","synthetic-playwright"],
    ["mcp","add","sippy-dev","--","synthetic-sippy-dev"]
]'

jq '.mcpServers.playwright.env.CHROME_PATH = ""' "${config}" > "${config}.tmp"
mv "${config}.tmp" "${config}"
check_registration 'preserves an explicitly empty repository path' '[
    ["mcp","remove","playwright"], ["mcp","remove","sippy-dev"],
    ["mcp","add","playwright","--env","CHROME_PATH=","--","sh","-c","synthetic-playwright"],
    ["mcp","add","sippy-dev","--","synthetic-sippy-dev"]
]'

jq 'del(.mcpServers.playwright.env)' "${config}" > "${config}.tmp"
mv "${config}.tmp" "${config}"
ALLOWED_TOOLS='mcp__sippy-dev__*'
check_registration 'does not register Playwright outside the tool allowlist' '[
    ["mcp","remove","playwright"], ["mcp","remove","sippy-dev"],
    ["mcp","add","sippy-dev","--","synthetic-sippy-dev"]
]'

UPSTREAM_REPO=example/other
ALLOWED_TOOLS='mcp__playwright__*'
check_registration 'omits the path for another repository' '[
    ["mcp","remove","sippy-dev"],
    ["mcp","add","playwright","--","sh","-c","synthetic-playwright"]
]'
