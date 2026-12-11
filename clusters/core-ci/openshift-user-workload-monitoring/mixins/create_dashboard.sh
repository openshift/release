#!/usr/bin/env bash

set -euo pipefail

if [ "$#" -ne 5 ]; then
  echo "Usage: $0 DASHBOARD_NAME IMPORT_STRING_PATH OUTPUT_FILE NAMESPACE INSTANCE_LABEL" >&2
  exit 1
fi


sed_cmd="${sed_cmd:-sed}"

DASHBOARD_NAME=$1
readonly DASHBOARD_NAME
IMPORT_STRING_PATH=$2
readonly IMPORT_STRING_PATH
OUTPUT_FILE=$3
readonly OUTPUT_FILE
NAMESPACE=$4
readonly NAMESPACE
INSTANCE_LABEL=$5
readonly INSTANCE_LABEL

SCRIPT_DIR=$( cd -- "$( dirname -- "${BASH_SOURCE[0]}" )" &> /dev/null && pwd )

"${sed_cmd}" \
  -e "s/{{DASHBOARD_NAME}}/${DASHBOARD_NAME}/g" \
  -e "s/{{IMPORT_STRING_PATH}}/${IMPORT_STRING_PATH}/g" \
  -e "s/{{NAMESPACE}}/${NAMESPACE}/g" \
  -e "s/{{INSTANCE_LABEL}}/${INSTANCE_LABEL}/g" \
  "${SCRIPT_DIR}/grafanadashboard.template" > "${OUTPUT_FILE}"
