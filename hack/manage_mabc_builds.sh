#!/bin/bash

set -o errexit
set -o nounset
set -o pipefail
shopt -s nullglob

recipe_dir=${1:?expected a cluster-specific supplemental-ci-images directory}

if [[ ! -d "$recipe_dir" ]]; then
	echo "Missing MABC directory: $recipe_dir" >&2
	exit 1
fi

for mabc_path in "$recipe_dir"/*_mabc.yaml; do
	mabc_name=$(basename "$mabc_path" _mabc.yaml)
	resource="mabc/$mabc_name"
	state=$(oc -n ci get "$resource" --ignore-not-found -o json | jq -r 'if (.status.state // "") == "" then "running" else .status.state end')

	if [[ "$state" == success || "$state" == failure ]]; then
		# Foreground deletion waits for every architecture build owned by the MABC.
		oc -n ci delete --cascade=foreground --wait=true "$resource"
	fi

	if [[ "$state" == running ]]; then
		echo "Waiting for the active build of $resource"
	else
		oc -n ci apply -f "$mabc_path"
	fi
	oc -n ci wait --for=jsonpath='{.status.state}'=success --timeout=1h "$resource"
done
