#!/bin/bash
set -euo pipefail
umask 077
[[ $DPF_DEBUG_NOT_AFTER =~ ^[0-9]{10}$ && $DPF_DEBUG_NOT_AFTER -gt $(date +%s) ]]
[[ $DPF_DEBUG_SSH_PUB =~ ^ssh-ed25519[[:space:]][A-Za-z0-9+/=]+$ ]]
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
printf '%s' "$DPF_DEBUG_RECEIPT_PUB" | base64 -d >"$work/receipt.pub"
openssl pkey -pubin -in "$work/receipt.pub" -noout
cat >"${SHARED_DIR}/interactive-key-action.sh" <<'ACTION'
#!/bin/bash
set -euo pipefail
umask 077
mode=$1
[[ $mode == add || $mode == remove ]]
marker=dpf-ci-interactive-90949
if [[ $mode == remove && ! -e ~/.ssh/authorized_keys ]]; then exit 0; fi
install -d -m 0700 ~/.ssh
exec 9>~/.ssh/dpf-ci-interactive.lock
flock -x 9
work=$(mktemp ~/.ssh/dpf-interactive.XXXXXX)
trap 'rm -f -- "$work"' EXIT
if [[ -f ~/.ssh/authorized_keys ]]; then
  awk -v marker="$marker" '$NF != marker' ~/.ssh/authorized_keys >"$work"
fi
if [[ $mode == add ]]; then
  deadline=$3
  now=$(date +%s)
  (( deadline > now ))
  expiry=$((now + 26 * 60))
  (( expiry < deadline )) || expiry=$deadline
  date_arg=$(date -u -d "@$expiry" +%Y%m%d%H%M%SZ)
  read -r algorithm material _ </etc/ssh/ssh_host_ed25519_key.pub
  [[ $algorithm == ssh-ed25519 && $material =~ ^[A-Za-z0-9+/=]+$ ]]
  printf 'restrict,pty,expiry-time="%s" %s %s\n' "$date_arg" "$2" "$marker" >>"$work"
fi
cat "$work" >~/.ssh/authorized_keys
chmod 0600 ~/.ssh/authorized_keys
if [[ $mode == add ]]; then printf '%s %s\n' "$algorithm" "$material"; fi
ACTION
cat >"${SHARED_DIR}/interactive-hosts.sh" <<'HOSTS'
#!/bin/bash
set -euo pipefail
umask 077
mode=$1
[[ $mode == add || $mode == remove ]]
if [[ ! -f ${SHARED_DIR}/interactive-key-action.sh && $mode == remove ]]; then exit 0; fi
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
if ! whoami >/dev/null 2>&1; then
  [[ -w /etc/passwd ]]
  printf 'dpf-ci:x:%s:0:DPF CI SSH user:%s:/sbin/nologin\n' "$(id -u)" "${HOME:-/tmp}" >>/etc/passwd
fi
install -m 0600 "${CLUSTER_PROFILE_DIR}/packet-ssh-key" "$work/ci-ssh"
rc=0
for role in x86 arm; do
  prefix=''
  [[ $role != arm ]] || prefix=arm-
  if [[ ! -s ${SHARED_DIR}/${prefix}server-ip ]]; then
    [[ $mode == remove ]] || rc=1
    continue
  fi
  ip=$(<"${SHARED_DIR}/${prefix}server-ip")
  port=22
  if [[ -s ${SHARED_DIR}/${prefix}server-sshport ]]; then port=$(<"${SHARED_DIR}/${prefix}server-sshport"); fi
  if [[ ! $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ || ! $port =~ ^[0-9]{1,5}$ ]]; then
    rc=1
    continue
  fi
  printf -v remote '%q ' bash -s -- "$@"
  if ! host_key=$(timeout 25 ssh -p "$port" -i "$work/ci-ssh" \
      -o BatchMode=yes -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=$work/known_hosts" \
      -o ConnectTimeout=8 "root@$ip" "$remote" <"${SHARED_DIR}/interactive-key-action.sh" 2>/dev/null); then
    echo "Interactive SSH: $mode failed on $role." >&2
    rc=1
    continue
  fi
  if [[ $mode == add ]]; then
    if [[ ! $host_key =~ ^ssh-ed25519[[:space:]][A-Za-z0-9+/=]+$ ]]; then rc=1; continue; fi
    printf '%s %s %s %s\n' "$role" "$ip" "$port" "$host_key"
  else
    echo "Interactive SSH: key removed on $role."
  fi
done
exit "$rc"
HOSTS
if ! bash "${SHARED_DIR}/interactive-hosts.sh" add "$DPF_DEBUG_SSH_PUB" "$DPF_DEBUG_NOT_AFTER" >"$work/receipt" ||
   ! openssl pkeyutl -encrypt -pubin -inkey "$work/receipt.pub" -pkeyopt rsa_padding_mode:oaep \
       -pkeyopt rsa_oaep_md:sha256 -in "$work/receipt" -out "${ARTIFACT_DIR}/interactive-endpoints.encrypted"; then
  bash "${SHARED_DIR}/interactive-hosts.sh" remove >/dev/null || true
  exit 1
fi
printf '%s\n' 'Interactive SSH key installed on both leased hosts; encrypted connection receipt ready.'
