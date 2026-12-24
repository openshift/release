#!/bin/bash

set -euo pipefail

if [[ "${NO_SUSTAINING_REPORTPORTAL,,}" == 'true' ]]; then
  echo "Skip: user chose not to send results to ReportPortal for job: ${JOB_NAME}"
  exit 0
fi

jobspec_found='false'
for (( i=0; i<10; i++ )); do
  if (env | grep -q JOB_SPEC); then
    jobspec_found='true'
    break
  fi
  sleep 1
done
if [[ "$jobspec_found" == 'false' ]]; then
  echo "Skip: no JOB_SPEC defined"
  exit 0
fi

if [[ "$(jq -r '.type' <<< "${JOB_SPEC}")" == 'presubmit' ]]; then
  echo "Skip presubmit jobs"
  exit 0
fi

ALLOWED_REPOS=('openshift/openshift-tests-private')
org="$(jq -r 'if .extra_refs then .extra_refs[0].org
              elif .refs then .refs.org
              else error
              end' <<< "${JOB_SPEC}")"
repo="$(jq -r 'if .extra_refs then .extra_refs[0].repo
               elif .refs then .refs.repo
               else error
               end' <<< "${JOB_SPEC}")"
# shellcheck disable=SC2076
if ! [[ "${ALLOWED_REPOS[*]}" =~ "$org/$repo" ]]; then
  echo "Skip repository: $org/$repo"
  exit 0
fi

RP_HOST="${REPORTPORTAL_HOSTNAME}"
RP_PROJECT="${REPORTPORTAL_PROJECT}"

# Disable tracing due to token handling
[[ $- == *x* ]] && WAS_TRACING=true || WAS_TRACING=false
set +x
RP_TOKEN="$(< /var/run/reportportal-sustaining/api_token)"
$WAS_TRACING && set -x

LOGS_PATH='logs'
DECK_NAME="$(jq -r 'if .decoration_config and .decoration_config.gcs_configuration
                    then .decoration_config.gcs_configuration.bucket
                    else error
                    end' <<< "${JOB_SPEC}")"

if [[ "$DECK_NAME" == 'test-platform-results-public' ]]; then
  PROWCI='https://prow.ci.openshift.org'
elif [[ "$DECK_NAME" == 'qe-private-deck' ]]; then
  PROWCI='https://qe-private-deck-ci.apps.ci.l2s4.p1.openshiftapps.com'
else
  echo "Unknown bucket name: $DECK_NAME"
  exit 1
fi

ROOT_PATH="gs://${DECK_NAME}/${LOGS_PATH}/${JOB_NAME}/${BUILD_ID}"
LOCAL_DIR="/tmp/${JOB_NAME}/${BUILD_ID}"
LOCAL_DIR_ORI="${LOCAL_DIR}/ori"
LOCAL_DIR_RST="${LOCAL_DIR}/rst"
ZIP_DIR="${LOCAL_DIR}/zip"
mkdir -p "$LOCAL_DIR" "$LOCAL_DIR_ORI" "$LOCAL_DIR_RST" "$ZIP_DIR"

# ---------------------------------------------------------------------------
# Download test artifacts from GCS
# ---------------------------------------------------------------------------
function download_logs() {
  export PATH="$PATH:/opt/google-cloud-sdk/bin"
  # Disable tracing due to credential handling
  [[ $- == *x* ]] && WAS_TRACING_DL=true || WAS_TRACING_DL=false
  set +x
  for (( i=1; i<=10; i++ )); do
    if gcloud auth activate-service-account --key-file /var/run/ocp-sustaining/gcs_credentials 2>&1 | grep -q -i 'Activated service account'; then
      break
    fi
    echo "Retry 'gcloud auth' after sleep 2 minutes"
    sleep 2m
  done
  $WAS_TRACING_DL && set -x

  logfile_name="${ARTIFACT_DIR}/rsync.log"
  gsutil -m rsync -r -x '^(?!.*.(finished.json|.xml)$).*' "${ROOT_PATH}/artifacts/${JOB_NAME_SAFE}/" "$LOCAL_DIR_ORI/" &> "$logfile_name"
  gsutil -m rsync -r -x '^(?!.*.(release-images-.*)$).*' "${ROOT_PATH}/artifacts" "$LOCAL_DIR_ORI/" &>> "$logfile_name"
}

# ---------------------------------------------------------------------------
# Attribute generation (for launch update)
# ---------------------------------------------------------------------------
ATTRIBUTES='[]'

function add_attribute() {
  ATTRIBUTES="$(jq --arg k "$1" --arg v "$2" '. + [{"key": $k, "value": $v}]' <<< "$ATTRIBUTES")"
}

function generate_attributes() {
  add_attribute "build_id" "${BUILD_ID}"
  add_attribute "jobname" "${JOB_NAME_SAFE}"
  add_attribute "uploadfrom" "prow-direct"

  # version
  if [[ "$JOB_NAME" =~ release-(4[.][0-9]+)- ]]; then
    add_attribute "version" "${BASH_REMATCH[1]}"
  fi

  # architecture
  architecture="amd64"
  if [[ "$JOB_NAME" =~ amd64|arm64|multi|ppc64le|s390x ]]; then
    architecture="${BASH_REMATCH[0]}"
  fi
  add_attribute "architecture" "$architecture"

  # cloud provider
  if [[ "$JOB_NAME_SAFE" =~ alibaba|aws|azure|baremetal|gcp|ibmcloud|libvirt|nutanix|openstack|powervs|vsphere ]]; then
    add_attribute "cloud_provider" "${BASH_REMATCH[0]}"
  fi

  # install method
  if [[ "$JOB_NAME_SAFE" =~ agent|hypershift|ipi|rosa|upi ]]; then
    add_attribute "install_method" "${BASH_REMATCH[0]}"
  fi

  # disconnected
  if [[ "$JOB_NAME_SAFE" =~ disconnected|-disc- ]]; then
    add_attribute "env_disconnected" "yes"
  else
    add_attribute "env_disconnected" "no"
  fi

  # fips
  if [[ "$JOB_NAME_SAFE" =~ fips ]]; then
    add_attribute "env_fips" "yes"
  else
    add_attribute "env_fips" "no"
  fi

  # install result
  INSTALL_RESULT="fail"
  for keyword in 'cucushift-installer-reportportal-marker' \
                 'idp-htpasswd' \
                 'fips-check-fips-or-die' \
                 'fips-check-node-scan' \
                 'cucushift-pre' \
                 'cucushift-e2e' \
                 'openshift-extended-test' \
                 'openshift-extended-test-longduration' \
                 'openshift-extended-test-supplementary' \
                 'openshift-extended-web-tests' \
                 'openshift-e2e-test-clusterinfra-qe' \
                 'openshift-e2e-test-qe-report' \
                 'cucushift-installer-check-cluster-health'; do
    if [[ -d "$LOCAL_DIR_ORI/$keyword" ]]; then
      INSTALL_RESULT="succeed"
      break
    fi
  done
  add_attribute "install" "$INSTALL_RESULT"
}

# ---------------------------------------------------------------------------
# Collect and fix XML results
# ---------------------------------------------------------------------------
function collect_results() {
  if [[ "$INSTALL_RESULT" == "fail" ]]; then
    cat > "$LOCAL_DIR_RST/junit_reportportal_install.xml" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="Installation" failures="1" errors="0" skipped="0" tests="1">
  <testcase classname="Installation" name="Installation" time="1">
    <failure message="Installation failed" type="failed"/>
  </testcase>
</testsuite>
EOF
    return 0
  fi

  find "$LOCAL_DIR_ORI" -name "*.xml" ! -name 'junit_cypress-*.xml' ! -empty -exec cp {} "$LOCAL_DIR_RST" \;
}

function fix_xmls() {
  xml_files="$(find "$LOCAL_DIR_RST" -name "*.xml")"
  if [[ -z "$xml_files" ]]; then
    echo 'No xml files to process'
    return 1
  fi

  property_xml_files="$(grep -l -r '<property ' $xml_files)" || true
  if [[ -n "$property_xml_files" ]]; then
    sed -i '\;<property.*</property>;d' $property_xml_files
  fi

  large_xml_files="$(find "$LOCAL_DIR_RST" -size +10240k)" || true
  if [[ -n "$large_xml_files" ]]; then
    for file in $large_xml_files; do
      grep -B 10 -A 10 -E '<testcase|</testcase>|<failure|</failure>|<system-out|</system-out>' "$file" > "${file}.tmp"
      mv "${file}.tmp" "$file"
    done
  fi
}

# ---------------------------------------------------------------------------
# Create ZIP and upload directly to ReportPortal
# ---------------------------------------------------------------------------
function upload_to_reportportal() {
  local launch_name="${JOB_NAME}"
  local launch_dir="${ZIP_DIR}/${launch_name}"
  mkdir -p "$launch_dir"

  cp "$LOCAL_DIR_RST"/*.xml "$launch_dir/"

  # Create ZIP archive
  pushd "$ZIP_DIR" > /dev/null
  zip -r "${launch_name}.zip" "${launch_name}/" > /dev/null
  popd > /dev/null

  local zip_file="${ZIP_DIR}/${launch_name}.zip"
  local launch_description="${PROWCI}/view/gs/${DECK_NAME}/${LOGS_PATH}/${JOB_NAME}/${BUILD_ID}"

  # Build the launch import request JSON (RP API >= 5.12)
  local launch_import_rq
  launch_import_rq="$(jq -n \
    --arg name "$launch_name" \
    --arg desc "$launch_description" \
    --argjson attrs "$ATTRIBUTES" \
    '{name: $name, description: $desc, attributes: $attrs, mode: "DEFAULT"}'
  )"

  echo "Uploading to ReportPortal: https://${RP_HOST}/api/v2/${RP_PROJECT}/launch/import"

  # Disable tracing due to token in Authorization header
  [[ $- == *x* ]] && WAS_TRACING_UP=true || WAS_TRACING_UP=false
  set +x

  local response http_code body
  response="$(curl -s -w "\n%{http_code}" \
    -X POST \
    "https://${RP_HOST}/api/v2/${RP_PROJECT}/launch/import" \
    -H "Authorization: Bearer ${RP_TOKEN}" \
    -F "file=@${zip_file};type=application/zip" \
    --form-string "launchImportRq=${launch_import_rq}"
  )"

  http_code="$(tail -1 <<< "$response")"
  body="$(sed '$ d' <<< "$response")"

  $WAS_TRACING_UP && set -x

  if [[ "$http_code" != "200" ]]; then
    echo "Failed to upload to ReportPortal: HTTP ${http_code}"
    echo "$body"
    exit 1
  fi

  # Extract launch UUID — RP may return {"id": "..."} or {"data": {"id": "..."}}
  local launch_uuid
  launch_uuid="$(jq -r 'if .data then .data.id else .id end' <<< "$body")"
  echo "Launch imported successfully. UUID: ${launch_uuid}"

  # Get launch ID for the URL
  set +x
  local id_response
  id_response="$(curl -s \
    "https://${RP_HOST}/api/v1/${RP_PROJECT}/launch?filter.eq.uuid=${launch_uuid}" \
    -H "Authorization: Bearer ${RP_TOKEN}"
  )"
  $WAS_TRACING_UP && set -x

  local launch_id
  launch_id="$(jq -r '.content[0].id // empty' <<< "$id_response")"

  if [[ -n "$launch_id" ]]; then
    echo "Launch URL: https://${RP_HOST}/ui/#${RP_PROJECT}/launches/all/${launch_id}"
  fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
INSTALL_RESULT="fail"
download_logs
generate_attributes
collect_results
if ! fix_xmls; then
  echo "No test results found, nothing to upload"
  exit 0
fi
upload_to_reportportal
echo "Done"
