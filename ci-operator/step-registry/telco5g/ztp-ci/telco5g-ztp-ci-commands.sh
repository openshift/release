#!/bin/bash
set -euo pipefail

# The ACM Policy Generator and its Kustomize dependency require Go 1.26.
toolchain_root=$(GOSUMDB=sum.golang.org GOTOOLCHAIN=go1.26.0 go env GOROOT)
export PATH="$toolchain_root/bin:$PATH"
go version
make ztp-ci-job
