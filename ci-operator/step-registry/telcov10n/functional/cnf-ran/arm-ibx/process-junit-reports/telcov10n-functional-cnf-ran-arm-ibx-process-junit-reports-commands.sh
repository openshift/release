#!/bin/bash
set +x
set -euo pipefail
umask 077

[[ ! -f "${SHARED_DIR}/skip.txt" ]] || exit 0

# Keep the XML on the bastion. Only the directory and status fit reliably in
# the shared Secret. Never fall back to a previous job's reports.
work=$(mktemp -d /tmp/arm-ibx-junit.XXXXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
printf '%s\n' "$work" > "${SHARED_DIR}/bastion_junit_report_dir"
install -m 600 /var/group_variables/common/all/ansible_ssh_private_key "$work/key"
host=$(<"/var/host_variables/${CLUSTER_NAME}/bastion/ansible_host")
user=$(</var/group_variables/common/all/ansible_user)

opts=(-i "$work/key" -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=15)
bastion="${user}@${host}"

# The other runners already collect their own Prow artifacts.
if [[ -s "${SHARED_DIR}/ibi-rp-seedgen-dir" ]]; then
  scp -qr "${opts[@]}" "$bastion:/tmp/eco_gotests_seedgeneration/report" \
    "${ARTIFACT_DIR}/seedgeneration" 2>/dev/null || echo "Warning: seed artifact collection failed"
fi

# Pass only directories registered by the current run, in suite order.
sources=()
for stage in seedgen upgrade preinstall ibi preinstall_replacement ibbf; do
  marker="${SHARED_DIR}/ibi-rp-${stage}-dir"
  source_dir=missing
  if [[ -s "$marker" ]]; then
    path=$(<"$marker")
    if [[ "$path" =~ ^/tmp/eco_gotests(_[a-z_]+)?(/ibi-[a-z-]+\.[[:alnum:]]+)?/report$ ]]; then
      source_dir=$path
    fi
  fi
  sources+=("${stage}=${source_dir}")
done

# The shared verifier checks failures and saved runner codes after Slack.
# Here we check completeness because an all-skipped suite can exit zero.
rc=0
ssh "${opts[@]}" "$bastion" python3 - "$work" "${sources[@]}" <<'PY' | tee "${ARTIFACT_DIR}/arm-ibx-summary.txt" || rc=$?
import shutil
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

dest = Path(sys.argv[1])
dest.mkdir(mode=0o700)
complete = True
for item in sys.argv[2:]:
    stage, source = item.split("=", 1)
    executed = []
    if source != "missing":
        for path in sorted(Path(source).glob("*_suite_test_junit.xml")):
            try:
                root = ET.parse(path).getroot()
                if root.tag not in ("testsuite", "testsuites"):
                    raise ValueError("invalid JUnit")
                # Both preinstalls produce the same filename.
                shutil.copyfile(path, dest / f"{stage}_{path.name}")
            except (ET.ParseError, OSError, ValueError):
                print(f"{stage}: cannot read or stage JUnit")
                complete = False
                continue
            for case in root.iter("testcase"):
                if case.find("skipped") is None and case.get("status") not in ("skipped", "disabled"):
                    executed.append(case.get("name", ""))
    print(f"{stage}: {len(executed)} tests executed")
    if not executed:
        complete = False
    if stage == "ibbf":
        for spec in ("tests HW replacement via IBBF", "verifies policies are compliant after IBBF"):
            if not any(spec in name for name in executed):
                print(f"Missing IBBF test: {spec}")
                complete = False
sys.exit(0 if complete else 1)
PY
printf '%s\n' "$rc" > "${SHARED_DIR}/arm-ibx-collection-exit-code"
