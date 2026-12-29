#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

# Generates a dummy self-signed CA into ${SHARED_DIR}/bundle_file for the
# proxy row of the ROSAENG-308 provision x validate matrix (ROSAENG-63352).
# rosa-cluster-provision passes it to `rosa create cluster
# --additional-trust-bundle-file` when the file exists; the validation tail
# asserts the bundle's in-cluster delivery. The CA is deliberately dummy —
# the bastion's squid does no TLS interception, so no request uses it — the
# point is the plumbing from OCM into the cluster trust store.

BUNDLE="${SHARED_DIR}/bundle_file"

if [[ -s "${BUNDLE}" ]]; then
  echo "Using existing trust bundle from ${BUNDLE}"
else
  echo "Generating a self-signed CA into ${BUNDLE}"
  openssl req -x509 -newkey rsa:2048 -nodes -days 7 \
    -subj "/CN=rosa-e2e-proxy-test" \
    -addext "basicConstraints=critical,CA:TRUE" \
    -keyout /dev/null -out "${BUNDLE}" 2>/dev/null
  chmod 0644 "${BUNDLE}"
fi

# Record the SHA-256 fingerprint for the validation tail's contract: the
# certificate itself may not be printed (it is a CA, but keeping bundle
# contents out of logs is cheap hygiene), and a fingerprint lets the specs
# compare the OCM bundle and the in-cluster bundle against what was supplied.
openssl x509 -in "${BUNDLE}" -noout -fingerprint -sha256 2>/dev/null \
  | sed 's/^.*=//' > "${SHARED_DIR}/proxy_trust_bundle_fingerprint"
chmod 0644 "${SHARED_DIR}/proxy_trust_bundle_fingerprint"
echo "Trust bundle ready (fingerprint recorded in proxy_trust_bundle_fingerprint)"
