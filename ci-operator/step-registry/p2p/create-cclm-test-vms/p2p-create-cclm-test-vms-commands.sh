#!/bin/bash
#
# Create multiple CNV test VMs on the ACM hub and on a spoke cluster for hubspoke MTV live
# migration testing.
#
# Creates P2P__HS__VM_COUNT VMs on the hub (prefix P2P__HS__HUB_VM_PREFIX, using KUBECONFIG)
# and P2P__HS__VM_COUNT VMs on the spoke (prefix P2P__HS__SPOKE_VM_PREFIX, using SHARED_DIR
# kubeconfig). Hub VMs will be migrated hub’spoke; spoke VMs will be migrated spoke’hub.
#
# Both sets use ODF RWX block storage. RHEL DataSource clones require cloneStrategy=copy
# and cdi.kubevirt.io/storage.usePopulator=false to avoid prime-* ClaimMisbound failures.
#
# Requires CNV (KubeVirt/HCO) and ODF installed on both the hub and the spoke.
#
set -Eeuxo pipefail; shopt -s inherit_errexit

eval "$(
    typeset -a _fURL=()
    type -t wget 1>/dev/null && _fURL=(wget -nv -O-) || _fURL=(curl -fsSL)
    "${_fURL[@]}" https://raw.githubusercontent.com/RedHatQE/OpenShift-LP-QE--Tools/f63f1f606b1d76f6ef2a3e78b4ec1ad7362d4fac/libs/bash/common/EnsureReqs.sh
)"; EnsureReqs jq yq

if [[ -n "${SHARED_DIR}" && -s "${SHARED_DIR}/proxy-conf.sh" ]]; then
    [[ $- == *x* ]] && _wasTracing=true || _wasTracing=false
    set +x
    # shellcheck disable=SC1090
    source "${SHARED_DIR}/proxy-conf.sh"
    [[ "${_wasTracing}" == "true" ]] && set -x
fi

[[ -n "${KUBECONFIG}" ]]
[[ -r "${KUBECONFIG}" ]]


# Backward-compatible env var resolution 
# New P2P__HS__* vars take priority; fall back to old CNV_TEST_VM_* names
# so spoke-to-spoke workflows work without CI config changes (Option A).
typeset P2P__HS__VM_COUNT="${P2P__HS__VM_COUNT:-2}"
typeset P2P__HS__VM_CPUS="${P2P__HS__VM_CPUS:-2}"
typeset P2P__HS__VM_MEMORY="${P2P__HS__VM_MEMORY:-2Gi}"
typeset P2P__HS__HUB_VM_PREFIX="${P2P__HS__HUB_VM_PREFIX:-hub-vm}"
typeset P2P__HS__SPOKE_VM_PREFIX="${P2P__HS__SPOKE_VM_PREFIX:-test-vm}"
typeset P2P__HS__CREATE_HUB_VMS="${P2P__HS__CREATE_HUB_VMS:-false}"
# ^ spoke-only workflows don't set this ’ defaults to false ’ no hub VMs created
typeset -i vmCount="${P2P__HS__VM_COUNT}"
typeset cclmDebugMode="${P2P__CCLM__DEBUG_MODE:-false}"
typeset spokeKubeconfig=""
typeset diagDir=""

# RedactOutput — mask URLs, IPv4 addresses, AWS node hostnames (ip-A-B-C-D.*), and
# remaining dotted hostnames (api.cluster.example) in oc/ssh error text and artifacts.
# Bare hostnames must be last: URL/IP substitutions run first so they are not
# double-matched. Example: "lookup api.ci.l2s4.p1.openshiftapps.com on 172.30.0.10:53"
# becomes "lookup <REDACTED-HOST> on <REDACTED-IP>:53".
function RedactOutput () {
    sed -E -e 's#https?://[^[:space:]]+#<REDACTED-URL>#g' \
        -e 's#ip-[0-9]+-[0-9]+-[0-9]+-[0-9]+[.a-z0-9-]*#<REDACTED-NODE>#g' \
        -e 's#[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+#<REDACTED-IP>#g' \
        -e 's#([a-z0-9]([a-z0-9-]*[a-z0-9])?\.){2,}[a-z]+#<REDACTED-HOST>#g'
}

# OcWithRedactedStderr — run a command with stdout unchanged and stderr passed through
# RedactOutput. Always uses /tmp (never TMPDIR/ARTIFACT_DIR) so unredacted oc errors
# cannot be collected as CI artifacts. xtrace is disabled so kubeconfig paths and
# command lines are not logged. A temp file is used instead of 2> >(RedactOutput >&2)
# because process substitution races under command substitution ($(...)).
function OcWithRedactedStderr () {
    typeset _wasTracing=''
    [[ $- == *x* ]] && _wasTracing=true || _wasTracing=false
    set +x

    typeset _errFile
    _errFile="$(mktemp /tmp/oc-stderr.XXXXXX)"
    typeset -i _rc=0
    "$@" 2>"${_errFile}" || _rc=$?
    if [[ -s "${_errFile}" ]]; then
        RedactOutput < "${_errFile}" >&2 || true
    fi
    rm -f "${_errFile}"

    if [[ "${_wasTracing}" == "true" ]]; then
        set -x
    fi
    return "${_rc}"
}

# ResolveSpokeKubeconfig resolve spoke kubeconfig from explicit env or SHARED_DIR index.
ResolveSpokeKubeconfig() {
    [[ -n "${SHARED_DIR}" ]] || return 1

    if [[ -n "${P2P__HS__SPOKE_KUBECONFIG}" ]]; then
        spokeKubeconfig="${P2P__HS__SPOKE_KUBECONFIG}"
    elif [[ -r "${SHARED_DIR}/managed-cluster-kubeconfig-${P2P__HS__SPOKE_INDEX}" ]]; then
        spokeKubeconfig="${SHARED_DIR}/managed-cluster-kubeconfig-${P2P__HS__SPOKE_INDEX}"
    elif [[ "${P2P__HS__SPOKE_INDEX}" == "1" && -r "${SHARED_DIR}/managed-cluster-kubeconfig" ]]; then
        spokeKubeconfig="${SHARED_DIR}/managed-cluster-kubeconfig"
    else
        printf 'ERROR: Spoke kubeconfig not found for index %s\n' "${P2P__HS__SPOKE_INDEX}" >&2
        return 1
    fi
    [[ -r "${spokeKubeconfig}" ]]
}

# EnsureVmSshKey generate (once) the SSH key pair authorized on RHEL VMs via cloud-init.
# The verify steps read it back from SHARED_DIR to log in with virtctl ssh.
EnsureVmSshKey() {
    typeset keyFile="${SHARED_DIR}/${P2P__HS__VM_SSH_KEY_NAME}"
    [[ -s "${keyFile}" && -s "${keyFile}.pub" ]] && return 0

    # ssh-keygen refuses to run when the pod's random UID has no passwd entry.
    if ! whoami 1>/dev/null; then
        [[ -w /etc/passwd ]] || {
            printf 'ERROR: no passwd entry for uid %s and /etc/passwd is not writable\n' "$(id -u)" >&2
            return 1
        }
        printf '%s:x:%s:0:%s user:%s:/sbin/nologin\n' \
            "${USER_NAME:-default}" "$(id -u)" "${USER_NAME:-default}" "${HOME}" >> /etc/passwd
    fi

    typeset tmpKey="${TMPDIR:-/tmp}/cclm-vm-ssh-key"
    rm -f "${tmpKey}" "${tmpKey}.pub"
    ssh-keygen -q -t ed25519 -N '' -C cclm-verify -f "${tmpKey}"
    cp "${tmpKey}" "${keyFile}"
    cp "${tmpKey}.pub" "${keyFile}.pub"
}

# EnsureNamespace idempotently create the test VM namespace on a cluster.
EnsureNamespace() {
    typeset kc="${1:?}"
    typeset ns="${2:?}"

    NS_NAME="${ns}" yq e '.metadata.name = strenv(NS_NAME)' - <<'YAML' | oc --kubeconfig="${kc}" apply -f -
apiVersion: v1
kind: Namespace
metadata:
  name: placeholder
  labels:
    app.kubernetes.io/part-of: vm-migration-test
YAML
}

# EnsureStorageProfileCloneStrategyCopy ODF virt SC needs host-assisted copy for RHEL clones.
EnsureStorageProfileCloneStrategyCopy() {
    typeset kc="${1:?}"
    typeset sc="${2:?}"
    typeset spName profileCloneStrategy

    if ! oc --kubeconfig="${kc}" get "storageclass/${sc}" 1>/dev/null; then
        : "StorageClass ${sc} not found — spoke/hub ODF must be Ready with virt SC before VM create"
        return 1
    fi
    oc --kubeconfig="${kc}" annotate "storageclass/${sc}" \
        cdi.kubevirt.io/clone-strategy=copy --overwrite 1>/dev/null

    spName="storageprofile.cdi.kubevirt.io/${sc}"
    if ! oc --kubeconfig="${kc}" get "${spName}" 1>/dev/null; then
        return 0
    fi

    profileCloneStrategy="$(oc --kubeconfig="${kc}" get "${spName}" \
        -o jsonpath='{.spec.cloneStrategy}' || true)"
    if [[ "${profileCloneStrategy}" != "copy" ]]; then
        oc --kubeconfig="${kc}" patch "${spName}" --type merge -p '{"spec":{"cloneStrategy":"copy"}}'
    fi
}

# CleanupVm remove stale VM/DV/prime-* PVCs before recreate.
CleanupVm() {
    typeset kc="${1:?}"
    typeset vmName="${2:?}"
    typeset ns="${3:?}"
    typeset dvName="${vmName}-rootdisk"
    typeset pvcName

    oc --kubeconfig="${kc}" delete "virtualmachine/${vmName}" \
        -n "${ns}" --ignore-not-found --wait=false
    oc --kubeconfig="${kc}" delete "virtualmachineinstance/${vmName}" \
        -n "${ns}" --ignore-not-found --wait=false
    oc --kubeconfig="${kc}" delete "datavolume/${dvName}" \
        -n "${ns}" --ignore-not-found --wait=false

    while read -r pvcName; do
        [[ -n "${pvcName}" ]] || continue
        oc --kubeconfig="${kc}" patch "persistentvolumeclaim/${pvcName}" \
            -n "${ns}" --type merge \
            -p '{"metadata":{"finalizers":null}}' 1>/dev/null || true
        oc --kubeconfig="${kc}" delete "persistentvolumeclaim/${pvcName}" \
            -n "${ns}" --ignore-not-found --wait=false
    done < <(oc --kubeconfig="${kc}" get pvc -n "${ns}" -o json \
        | jq -r --arg dv "${dvName}" \
            '.items[].metadata.name | select(. == $dv or . == ("prime-" + $dv))' || true)

    oc --kubeconfig="${kc}" wait --for=delete "datavolume/${dvName}" \
        -n "${ns}" --timeout=5m 1>/dev/null || true
}

# ApplyCirrosDataVolume HTTP import (no DataSource clone; fast and reliable).
ApplyCirrosDataVolume() {
    typeset kc="${1:?}"
    typeset vmName="${2:?}"
    typeset dvName="${3:?}"
    typeset ns="${4:?}"
    typeset sc="${5:?}"

    vmName="${vmName}" DV_NAME="${dvName}" VM_NS="${ns}" VM_SC="${sc}" yq e '
        .metadata.name                              = strenv(DV_NAME) |
        .metadata.namespace                         = strenv(VM_NS) |
        .metadata.labels["app.kubernetes.io/name"]  = strenv(vmName) |
        .spec.source.http.url                       = strenv(P2P__HS__VM_CIRROS_IMAGE_URL) |
        .spec.storage.resources.requests.storage    = strenv(P2P__HS__VM_DISK_SIZE) |
        .spec.storage.storageClassName               = strenv(VM_SC)
    ' - <<'YAML' | oc --kubeconfig="${kc}" apply -f -
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataVolume
metadata:
  name: placeholder
  namespace: placeholder
  labels:
    app.kubernetes.io/name: placeholder
    vm.kubevirt.io/image: cirros
  annotations:
    cdi.kubevirt.io/storage.usePopulator: "false"
spec:
  source:
    http:
      url: placeholder
  storage:
    accessModes:
    - ReadWriteMany
    volumeMode: Block
    resources:
      requests:
        storage: placeholder
    storageClassName: placeholder
YAML
}

# ApplyRhelDataVolume clone from CNV DataSource (requires cloneStrategy=copy on ODF).
ApplyRhelDataVolume() {
    typeset kc="${1:?}"
    typeset vmName="${2:?}"
    typeset dvName="${3:?}"
    typeset ns="${4:?}"
    typeset sc="${5:?}"
    typeset dsName="${6:?}"
    typeset dsNs="${7:?}"

    oc --kubeconfig="${kc}" get "datasource/${dsName}" -n "${dsNs}" 1>/dev/null
    EnsureStorageProfileCloneStrategyCopy "${kc}" "${sc}"

    vmName="${vmName}" DV_NAME="${dvName}" VM_NS="${ns}" VM_SC="${sc}" \
    DS_NAME="${dsName}" DS_NS="${dsNs}" \
    yq e '
        .metadata.name                              = strenv(DV_NAME) |
        .metadata.namespace                         = strenv(VM_NS) |
        .metadata.labels["app.kubernetes.io/name"]  = strenv(vmName) |
        .spec.sourceRef.name                        = strenv(DS_NAME) |
        .spec.sourceRef.namespace                   = strenv(DS_NS) |
        .spec.storage.resources.requests.storage    = strenv(P2P__HS__VM_DISK_SIZE) |
        .spec.storage.storageClassName               = strenv(VM_SC)
    ' - <<'YAML' | oc --kubeconfig="${kc}" apply -f -
apiVersion: cdi.kubevirt.io/v1beta1
kind: DataVolume
metadata:
  name: placeholder
  namespace: placeholder
  labels:
    app.kubernetes.io/name: placeholder
    vm.kubevirt.io/image: rhel
  annotations:
    cdi.kubevirt.io/storage.usePopulator: "false"
spec:
  sourceRef:
    kind: DataSource
    name: placeholder
    namespace: placeholder
  storage:
    accessModes:
    - ReadWriteMany
    volumeMode: Block
    resources:
      requests:
        storage: placeholder
    storageClassName: placeholder
YAML
}

# ApplyCirrosVirtualMachine minimal VM without cloud-init disk.
ApplyCirrosVirtualMachine() {
    typeset kc="${1:?}"
    typeset vmName="${2:?}"
    typeset dvName="${3:?}"
    typeset ns="${4:?}"

    vmName="${vmName}" DV_NAME="${dvName}" VM_NS="${ns}" yq e '
        .metadata.name                                        = strenv(vmName) |
        .metadata.namespace                                   = strenv(VM_NS) |
        .metadata.labels["app.kubernetes.io/name"]            = strenv(vmName) |
        .metadata.labels["vm.kubevirt.io/name"]               = strenv(vmName) |
        .spec.template.metadata.labels["vm.kubevirt.io/name"] = strenv(vmName) |
        .spec.template.spec.domain.cpu.cores                  = (strenv(P2P__HS__VM_CPUS) | tonumber) |
        .spec.template.spec.domain.memory.guest               = strenv(P2P__HS__VM_MEMORY) |
        .spec.template.spec.volumes[0].dataVolume.name        = strenv(DV_NAME)
    ' - <<'YAML' | oc --kubeconfig="${kc}" apply -f -
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: placeholder
  namespace: placeholder
  labels:
    app.kubernetes.io/name: placeholder
    vm.kubevirt.io/name: placeholder
spec:
  runStrategy: Always
  template:
    metadata:
      labels:
        vm.kubevirt.io/name: placeholder
    spec:
      domain:
        cpu:
          cores: 1
        memory:
          guest: placeholder
        devices:
          disks:
          - name: rootdisk
            bootOrder: 1
            disk:
              bus: virtio
          interfaces:
          - name: default
            masquerade: {}
        machine:
          type: pc-q35-rhel9.4.0
      networks:
      - name: default
        pod: {}
      volumes:
      - name: rootdisk
        dataVolume:
          name: placeholder
      terminationGracePeriodSeconds: 180
      evictionStrategy: LiveMigrate
YAML
    # oc apply exits 0 even for certain client-side validation errors (e.g. empty name).
    # Verify the VirtualMachine CR actually exists after apply to catch silent failures.
    oc --kubeconfig="${kc}" get "virtualmachine/${vmName}" -n "${ns}" > /dev/null
}

# ApplyRhelVirtualMachine RHEL VM with cloud-init (password not logged).
ApplyRhelVirtualMachine() {
    typeset kc="${1:?}"
    typeset vmName="${2:?}"
    typeset dvName="${3:?}"
    typeset ns="${4:?}"
    typeset _wasTracing=false
    [[ $- == *x* ]] && _wasTracing=true
    set +x
    typeset _vmPwd
    _vmPwd="$(openssl rand -base64 16)"
    typeset _sshPubKey
    _sshPubKey="$(<"${SHARED_DIR}/${P2P__HS__VM_SSH_KEY_NAME}.pub")"
    typeset _userData
    _userData="$(printf '#cloud-config\nuser: cloud-user\npassword: %s\nchpasswd:\n  expire: false\nssh_pwauth: true\nssh_authorized_keys:\n- %s\nruncmd:\n- echo %s > /home/cloud-user/migration-marker.txt\n- chown cloud-user:cloud-user /home/cloud-user/migration-marker.txt\n- chmod 0644 /home/cloud-user/migration-marker.txt\n- dnf install -y qemu-guest-agent\n- systemctl enable --now qemu-guest-agent\n- echo "VM %s is ready for migration testing" > /tmp/vm-ready.txt\n' \
        "${_vmPwd}" "${_sshPubKey}" "${vmName}" "${vmName}")"

    vmName="${vmName}" DV_NAME="${dvName}" VM_NS="${ns}" \
    CLOUD_INIT_USERDATA="${_userData}" \
    yq e '
        .metadata.name                                        = strenv(vmName) |
        .metadata.namespace                                   = strenv(VM_NS) |
        .metadata.labels["app.kubernetes.io/name"]            = strenv(vmName) |
        .metadata.labels["vm.kubevirt.io/name"]               = strenv(vmName) |
        .spec.template.metadata.labels["vm.kubevirt.io/name"] = strenv(vmName) |
        .spec.template.spec.domain.cpu.cores                  = (strenv(P2P__HS__VM_CPUS) | tonumber) |
        .spec.template.spec.domain.memory.guest               = strenv(P2P__HS__VM_MEMORY) |
        .spec.template.spec.volumes[0].dataVolume.name        = strenv(DV_NAME) |
        .spec.template.spec.volumes[1].cloudInitNoCloud.userData = strenv(CLOUD_INIT_USERDATA)
    ' - <<'YAML' | oc --kubeconfig="${kc}" apply -f -
apiVersion: kubevirt.io/v1
kind: VirtualMachine
metadata:
  name: placeholder
  namespace: placeholder
  labels:
    app.kubernetes.io/name: placeholder
    vm.kubevirt.io/name: placeholder
spec:
  runStrategy: Always
  template:
    metadata:
      labels:
        vm.kubevirt.io/name: placeholder
    spec:
      domain:
        cpu:
          cores: 1
          sockets: 1
          threads: 1
        memory:
          guest: placeholder
        devices:
          disks:
          - name: rootdisk
            bootOrder: 1
            disk:
              bus: virtio
          - name: cloudinit
            disk:
              bus: virtio
          interfaces:
          - name: default
            masquerade: {}
        features:
          acpi: {}
        machine:
          type: pc-q35-rhel9.4.0
      networks:
      - name: default
        pod: {}
      volumes:
      - name: rootdisk
        dataVolume:
          name: placeholder
      - name: cloudinit
        cloudInitNoCloud:
          userData: placeholder
      terminationGracePeriodSeconds: 180
      evictionStrategy: LiveMigrate
YAML
    [[ "${_wasTracing}" == "true" ]] && set -x
    # oc apply exits 0 even for certain client-side validation errors (e.g. empty name).
    # Verify the VirtualMachine CR actually exists after apply to catch silent failures.
    oc --kubeconfig="${kc}" get "virtualmachine/${vmName}" -n "${ns}" > /dev/null
}

# WaitVmiRunning wait for VMI object to exist then Running phase.
WaitVmiRunning() {
    typeset kc="${1:?}"
    typeset vmName="${2:?}"
    typeset ns="${3:?}"

    (
        SECONDS=0
        while (( SECONDS < 120 )); do
            oc --kubeconfig="${kc}" get "virtualmachineinstance/${vmName}" \
                -n "${ns}" 1>/dev/null && exit 0
            sleep 2
        done
        printf 'ERROR: VMI %s not found in %s after 120s\n' "${vmName}" "${ns}" >&2
        exit 1
    )

    oc --kubeconfig="${kc}" wait "virtualmachineinstance/${vmName}" \
        -n "${ns}" \
        --for=jsonpath='{.status.phase}'=Running \
        --timeout="${P2P__HS__VM_VMI_WAIT_TIMEOUT}"
}

# CreateOneVm create DataVolume + VirtualMachine for a single test VM.
# Explicit `|| return 1` on hard steps so a failed DV wait cannot be masked when
# this helper is invoked under a context that suppresses errexit.
CreateOneVm() {
    typeset kc="${1:?}"
    typeset vmName="${2:?}"
    typeset ns="${3:?}"
    typeset sc="${4:?}"
    typeset dsName="${5:?}"
    typeset dsNs="${6:?}"
    typeset dvName="${vmName}-rootdisk"

    EnsureNamespace "${kc}" "${ns}" || return 1

    if [[ "${P2P__HS__VM_CLEAN}" == "true" ]] || \
        OcWithRedactedStderr oc --kubeconfig="${kc}" get "datavolume/${dvName}" -n "${ns}" \
            -o jsonpath='{.status.phase}' | grep -qE 'Failed|Lost'; then
        CleanupVm "${kc}" "${vmName}" "${ns}" || return 1
    fi

    case "${P2P__HS__VM_IMAGE_TYPE}" in
        cirros) ApplyCirrosDataVolume "${kc}" "${vmName}" "${dvName}" "${ns}" "${sc}" || return 1 ;;
        rhel)   ApplyRhelDataVolume   "${kc}" "${vmName}" "${dvName}" "${ns}" "${sc}" "${dsName}" "${dsNs}" || return 1 ;;
        *) : "Unknown P2P__HS__VM_IMAGE_TYPE=${P2P__HS__VM_IMAGE_TYPE}" >&2; return 1 ;;
    esac

    oc --kubeconfig="${kc}" wait "datavolume/${dvName}" -n "${ns}" \
        --for=condition=Ready --timeout="${P2P__HS__VM_DATAVOLUME_WAIT_TIMEOUT}" || return 1

    case "${P2P__HS__VM_IMAGE_TYPE}" in
        cirros) ApplyCirrosVirtualMachine "${kc}" "${vmName}" "${dvName}" "${ns}" || return 1 ;;
        rhel)   ApplyRhelVirtualMachine   "${kc}" "${vmName}" "${dvName}" "${ns}" || return 1 ;;
        *) return 1 ;;
    esac

    WaitVmiRunning "${kc}" "${vmName}" "${ns}" || return 1
}

# CreateClusterVms create all VMs for one cluster (hub or spoke).
CreateClusterVms() {
    typeset kc="${1:?}"
    typeset vmPrefix="${2:?}"
    typeset ns="${3:?}"
    typeset sc="${4:?}"
    typeset dsName="${5:?}"
    typeset dsNs="${6:?}"
    typeset clusterLabel="${7:?}"
    typeset -i i

    oc --kubeconfig="${kc}" get crd virtualmachines.kubevirt.io 1>/dev/null || return 1
    # Fail fast: missing virt SC means ODF never reached Ready (or CNV not detected).
    # Do not create DataVolumes that will Pending for 30m×N.
    oc --kubeconfig="${kc}" get "storageclass/${sc}" 1>/dev/null || {
        : "StorageClass ${sc} not found on ${clusterLabel} — refusing VM create (fix ODF/CNV first)"
        return 1
    }

    for ((i = 1; i <= vmCount; i++)); do
        typeset vmName="${vmPrefix}-${i}"
        : "Creating ${clusterLabel} VM ${i}/${vmCount}: ${vmName}"
        # Stop on first VM failure so a later success cannot mask it.
        CreateOneVm "${kc}" "${vmName}" "${ns}" "${sc}" "${dsName}" "${dsNs}" || return 1
    done
}

# DumpDiagnostics write VM/DV state on failure.
DumpDiagnostics() {
    [[ -n "${ARTIFACT_DIR}" ]] || return 0
    diagDir="${ARTIFACT_DIR}/hub-spoke-vm-create-diagnostics"
    mkdir -p "${diagDir}"
    typeset -i i

    if [[ "${P2P__HS__CREATE_HUB_VMS}" != "false" ]]; then
        for ((i = 1; i <= vmCount; i++)); do
            {
                set +x
                OcWithRedactedStderr oc --kubeconfig="${KUBECONFIG}" get \
                    "datavolume/${P2P__HS__HUB_VM_PREFIX}-${i}-rootdisk" \
                    -n "${P2P__HS__VM_NAMESPACE}" -o json \
                    | jq '{name: .metadata.name, kind: .kind,
                           phase: (.status.phase // null),
                           progress: (.status.progress // null),
                           created: .metadata.creationTimestamp}' || true
                OcWithRedactedStderr oc --kubeconfig="${KUBECONFIG}" get \
                    "persistentvolumeclaim/${P2P__HS__HUB_VM_PREFIX}-${i}-rootdisk" \
                    -n "${P2P__HS__VM_NAMESPACE}" -o json \
                    | jq '{name: .metadata.name, kind: .kind,
                           phase: (.status.phase // null),
                           capacity: (.status.capacity.storage // null),
                           accessModes: .status.accessModes,
                           storageClassName: .spec.storageClassName}' || true
                set -x
            } > "${diagDir}/hub-vm-${i}-storage.txt" 2>&1 || true
        done
        set +x
        oc --kubeconfig="${KUBECONFIG}" get events -n "${P2P__HS__VM_NAMESPACE}" \
            --sort-by='.lastTimestamp' -o json \
            | jq '[.items[]? | {type, reason, regarding: (.regarding.name // .involvedObject.name), message: (.message | gsub("\\b[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+\\b"; "<REDACTED-IP>") | gsub("https?://[^\\s\\"]+"; "<REDACTED-URL>") | gsub("token=[^&\\s]+"; "token=<REDACTED>"))}]' \
            > "${diagDir}/hub-events.json" 2>&1 || true
        set -x
    fi
    for ((i = 1; i <= vmCount; i++)); do
            {
                set +x
                OcWithRedactedStderr oc --kubeconfig="${spokeKubeconfig}" get \
                    "datavolume/${P2P__HS__SPOKE_VM_PREFIX}-${i}-rootdisk" \
                    -n "${P2P__HS__VM_NAMESPACE}" -o json \
                    | jq '{name: .metadata.name, kind: .kind,
                           phase: (.status.phase // null),
                           progress: (.status.progress // null),
                           created: .metadata.creationTimestamp}' || true
                OcWithRedactedStderr oc --kubeconfig="${spokeKubeconfig}" get \
                    "persistentvolumeclaim/${P2P__HS__SPOKE_VM_PREFIX}-${i}-rootdisk" \
                    -n "${P2P__HS__VM_NAMESPACE}" -o json \
                    | jq '{name: .metadata.name, kind: .kind,
                           phase: (.status.phase // null),
                           capacity: (.status.capacity.storage // null),
                           accessModes: .status.accessModes,
                           storageClassName: .spec.storageClassName}' || true
                set -x
            } > "${diagDir}/spoke-vm-${i}-storage.txt" 2>&1 || true
        done
            set +x
        oc --kubeconfig="${spokeKubeconfig}" get events -n "${P2P__HS__VM_NAMESPACE}" \
            --sort-by='.lastTimestamp' -o json \
            | jq '[.items[]? | {type, reason, regarding: (.regarding.name // .involvedObject.name), message: (.message | gsub("\\b[0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+\\b"; "<REDACTED-IP>") | gsub("https?://[^\\s\\"]+"; "<REDACTED-URL>") | gsub("token=[^&\\s]+"; "token=<REDACTED>"))}]' \
            > "${diagDir}/spoke-events.json" 2>&1 || true
        set -x
}

trap - ERR

typeset -i cclmStepRc=0

[[ "${P2P__HS__VM_IMAGE_TYPE}" == "cirros" || "${P2P__HS__VM_IMAGE_TYPE}" == "rhel" ]]
(( vmCount >= 1 ))

ResolveSpokeKubeconfig || cclmStepRc=$?

if (( cclmStepRc == 0 )) && [[ "${P2P__HS__VM_IMAGE_TYPE}" == "rhel" ]]; then
    set +e
    ( set -e; EnsureVmSshKey )
    cclmStepRc=$?
    set -e
fi

# Do NOT put CreateClusterVms on the LHS of `||` or inside `if !` — both disable
# errexit inside the function (same false-PASS class as the old ODF install).
# `set +e` alone also disables it, so run it in a subshell that re-enables set -e.
if (( cclmStepRc == 0 )) && [[ "${P2P__HS__CREATE_HUB_VMS}" != "false" ]]; then
    set +e
    ( set -e; CreateClusterVms "${KUBECONFIG}" "${P2P__HS__HUB_VM_PREFIX}" \
        "${P2P__HS__VM_NAMESPACE}" "${P2P__HS__HUB_STORAGE_CLASS}" \
        "${P2P__HS__VM_DATA_SOURCE_NAME}" "${P2P__HS__VM_DATA_SOURCE_NAMESPACE}" \
        "hub" )
    cclmStepRc=$?
    set -e
fi

if (( cclmStepRc == 0 )); then
    set +e
    ( set -e; CreateClusterVms "${spokeKubeconfig}" "${P2P__HS__SPOKE_VM_PREFIX}" \
        "${P2P__HS__VM_NAMESPACE}" "${P2P__HS__SPOKE_STORAGE_CLASS}" \
        "${P2P__HS__VM_DATA_SOURCE_NAME}" "${P2P__HS__VM_DATA_SOURCE_NAMESPACE}" \
        "spoke" )
    cclmStepRc=$?
    set -e
fi

# Status dump (non-fatal, always runs regardless of cclmStepRc)
if [[ -n "${ARTIFACT_DIR}" ]]; then
    mkdir -p "${ARTIFACT_DIR}"
    set +x
    {
        typeset -i i
        if [[ "${P2P__HS__CREATE_HUB_VMS}" != "false" ]]; then
            for ((i = 1; i <= vmCount; i++)); do
                typeset vmName="${P2P__HS__HUB_VM_PREFIX}-${i}"
                OcWithRedactedStderr oc --kubeconfig="${KUBECONFIG}" get "virtualmachine/${vmName}" \
                    -n "${P2P__HS__VM_NAMESPACE}" -o json \
                    | jq '{name: .metadata.name, kind: .kind, phase: (.status.phase // null), ready: (.status.ready // null), created: .metadata.creationTimestamp}' || true
                OcWithRedactedStderr oc --kubeconfig="${KUBECONFIG}" get "virtualmachineinstance/${vmName}" \
                    -n "${P2P__HS__VM_NAMESPACE}" -o json \
                    | jq '{name: .metadata.name, kind: .kind, phase: (.status.phase // null), nodeName: "<REDACTED>", created: .metadata.creationTimestamp}' || true
            done
        fi
        if [[ -n "${spokeKubeconfig:-}" ]]; then
            for ((i = 1; i <= vmCount; i++)); do
                typeset vmName="${P2P__HS__SPOKE_VM_PREFIX}-${i}"
                OcWithRedactedStderr oc --kubeconfig="${spokeKubeconfig}" get "virtualmachine/${vmName}" \
                    -n "${P2P__HS__VM_NAMESPACE}" -o json \
                    | jq '{name: .metadata.name, kind: .kind, phase: (.status.phase // null), ready: (.status.ready // null), created: .metadata.creationTimestamp}' || true
                OcWithRedactedStderr oc --kubeconfig="${spokeKubeconfig}" get "virtualmachineinstance/${vmName}" \
                    -n "${P2P__HS__VM_NAMESPACE}" -o json \
                    | jq '{name: .metadata.name, kind: .kind, phase: (.status.phase // null), nodeName: "<REDACTED>", created: .metadata.creationTimestamp}' || true
            done
        fi
    } > "${ARTIFACT_DIR}/hub-spoke-vm-create-status.txt" 2>&1 || true
    set -x
fi

# Error handling (unchanged)
if (( cclmStepRc != 0 )); then
    DumpDiagnostics
    if [[ "${cclmDebugMode}" == "true" ]]; then
        printf 'WARNING: p2p-create-cclm-test-vms failed (rc=%s); not failing job (debug mode)\n' "${cclmStepRc}" >&2
    else
        exit "${cclmStepRc}"
    fi
fi

true