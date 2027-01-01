#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

SSO_AUTH_CONFIG_PATH="$SCRIPT_DIR/gcp-secret-manager/.secret-manager-dex"
IMAGE_CHECK_STAMP="$SCRIPT_DIR/gcp-secret-manager/.secret-manager-image-check"
LOCK_PATH="$SCRIPT_DIR/gcp-secret-manager/.secret-manager-lock"
CONTAINER_ENGINE="${CONTAINER_ENGINE:-podman}"
IMAGE="${SECRET_MANAGER_IMAGE:-quay.io/openshift/ci-public:ci_secret-manager_latest}"

# update_image_if_stale pulls IMAGE when its quay.io tag points to a different manifest
# than the local copy. It does nothing for other registries or when quay.io cannot be checked.
update_image_if_stale() {
    local repo="${IMAGE%:*}" tag="${IMAGE##*:}" digest local_digests
    if [[ "$repo" != quay.io/* || "$repo" = *@* || "$tag" = */* ]]; then
        return 0
    fi
    digest="$(curl -fsSI --max-time 5 \
        -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
        "https://quay.io/v2/${repo#quay.io/}/manifests/$tag" 2>/dev/null |
        tr -d '\r' | awk 'tolower($1) == "docker-content-digest:" { print $2 }')" || return 0
    if [[ "$digest" != sha256:* ]]; then
        return 0
    fi
    local_digests="$("$CONTAINER_ENGINE" image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$IMAGE" 2>/dev/null || true)"
    if grep -qxF "$repo@$digest" <<<"$local_digests"; then
        return 0
    fi
    if [[ -z "$local_digests" ]]; then
        echo "The secret-manager image is missing locally, downloading $IMAGE..." >&2
    else
        echo "A newer secret-manager image is available, updating $IMAGE..." >&2
    fi
    if "$CONTAINER_ENGINE" pull "$IMAGE" >/dev/null; then
        echo "The secret-manager image is up to date." >&2
    else
        echo "Warning: failed to pull $IMAGE." >&2
    fi
}

lock_held=""
reclaim_held=""
child_pid=""
browser_pid=""
browser_dir=""

reclaim_stale_symlink_lock() {
    local expected_pid="$1" current_pid
    if ! mkdir "$LOCK_PATH.reclaim.d" 2>/dev/null; then
        if [[ -n "$(find "$LOCK_PATH.reclaim.d" -maxdepth 0 -mmin +1 2>/dev/null)" ]]; then
            rmdir "$LOCK_PATH.reclaim.d" 2>/dev/null || true
        fi
        return 0
    fi
    reclaim_held=1
    current_pid="$(readlink "$LOCK_PATH.link" 2>/dev/null || true)"
    if [[ "$current_pid" = "$expected_pid" ]] && ! kill -0 "$current_pid" 2>/dev/null; then
        rm -f "$LOCK_PATH.link"
    fi
    rmdir "$LOCK_PATH.reclaim.d" 2>/dev/null || true
    reclaim_held=""
}

# Serialize shared state mutations (image pulls, clean, and port-8085 SSO login) across parallel runs.
acquire_lock() {
    local holder_pid
    mkdir -p "$SCRIPT_DIR/gcp-secret-manager"
    # Use one deterministic lock protocol per OS so shells with different PATHs (e.g. Homebrew on macOS) contend on the same lock.
    if [[ "$(uname -s)" != Darwin ]] && command -v flock >/dev/null 2>&1; then
        exec 9>>"$LOCK_PATH"
        lock_held="flock"
        flock 9 &
        child_pid=$!
        wait "$child_pid"
        child_pid=""
        return
    fi
    # Atomic symlink embeds the owner PID in a single syscall, eliminating any PID-less lock window.
    while true; do
        if ln -sn "$$" "$LOCK_PATH.link" 2>/dev/null; then
            lock_held="symlink"
            return
        fi
        holder_pid="$(readlink "$LOCK_PATH.link" 2>/dev/null || true)"
        if [[ -n "$holder_pid" ]] && ! kill -0 "$holder_pid" 2>/dev/null; then
            reclaim_stale_symlink_lock "$holder_pid"
        fi
        sleep 0.1
    done
}

release_lock() {
    case "$lock_held" in
        flock) exec 9>&- ;;
        symlink)
            if [[ "$(readlink "$LOCK_PATH.link" 2>/dev/null || true)" = "$$" ]]; then
                rm -f "$LOCK_PATH.link"
            fi
            ;;
    esac
    lock_held=""
}

cleanup() {
    if [[ -n "$child_pid" ]]; then
        kill "$child_pid" 2>/dev/null || true
        wait "$child_pid" 2>/dev/null || true
        child_pid=""
    fi
    if [[ -n "$browser_pid" ]]; then
        kill "$browser_pid" 2>/dev/null || true
        wait "$browser_pid" 2>/dev/null || true
        browser_pid=""
    fi
    if [[ -n "$browser_dir" ]]; then
        rm -rf "$browser_dir"
        browser_dir=""
    fi
    rm -f "${IMAGE_CHECK_STAMP}.tmp.$$"
    if [[ -n "$reclaim_held" ]]; then
        rmdir "$LOCK_PATH.reclaim.d" 2>/dev/null || true
        reclaim_held=""
    fi
    release_lock
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ "${1:-}" = "clean" ]; then
    acquire_lock
    echo "Removing cached credentials..."
    rm -rf "$SCRIPT_DIR/gcp-secret-manager/.secret-manager-gcloud" "$SSO_AUTH_CONFIG_PATH"
    release_lock
    echo "Done. Run the 'login' command to re-authenticate."
    exit 0
fi

image_check_stale() {
    [[ -f "$IMAGE_CHECK_STAMP" ]] || return 0
    [[ "$(<"$IMAGE_CHECK_STAMP")" = "$CONTAINER_ENGINE $IMAGE" ]] || return 0
    [[ -z "$(find "$IMAGE_CHECK_STAMP" -mmin -1440 2>/dev/null)" ]]
}

image_exists() {
    "$CONTAINER_ENGINE" image inspect "$IMAGE" >/dev/null 2>&1
}

# Check for a newer image on login, or at most once a day for other commands.
if [[ "${1:-}" = "login" ]] || image_check_stale; then
    acquire_lock
    if [[ "${1:-}" = "login" ]] || image_check_stale; then
        update_image_if_stale 9>&-
        if ! image_exists 9>&-; then
            "$CONTAINER_ENGINE" pull "$IMAGE" >/dev/null 9>&-
        fi
        printf '%s\n' "$CONTAINER_ENGINE $IMAGE" > "${IMAGE_CHECK_STAMP}.tmp.$$"
        mv -f "${IMAGE_CHECK_STAMP}.tmp.$$" "$IMAGE_CHECK_STAMP"
    fi
    release_lock
fi

tty_flags=()
if [ -t 0 ] && [ -t 1 ]; then
    # Only allocate a TTY in the foreground process group; backgrounded parallel jobs stop on SIGTTOU with -it.
    case "$(ps -o stat= -p $$ 2>/dev/null || echo +)" in
        *+*) tty_flags=(-it) ;;
    esac
fi

resolve_path() {
    if [[ "$1" = /* ]]; then
        echo "$1"
    else
        echo "$(pwd)/$1"
    fi
}

args=()
file_mount=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        -f|--from-file)
            if [[ -n "${2:-}" ]]; then
                host_path="$(resolve_path "$2")"
                if [[ -f "$host_path" ]]; then
                    container_path="/input/$(basename "$host_path")"
                    file_mount=(-v "$host_path:$container_path:ro,z")
                    args+=("$1" "$container_path")
                else
                    args+=("$1" "$2")
                fi
                shift 2
            else
                args+=("$1")
                shift
            fi
            ;;
        --from-file=*)
            file_arg="${1#--from-file=}"
            host_path="$(resolve_path "$file_arg")"
            if [[ -f "$host_path" ]]; then
                container_path="/input/$(basename "$host_path")"
                file_mount=(-v "$host_path:$container_path:ro,z")
                args+=("--from-file=$container_path")
            else
                args+=("$1")
            fi
            shift
            ;;
        *)
            args+=("$1")
            shift
            ;;
    esac
done

auth_flags=()
mkdir -p "$SSO_AUTH_CONFIG_PATH"
chmod 700 "$SSO_AUTH_CONFIG_PATH"
case "$(basename "$CONTAINER_ENGINE")" in
    docker) auth_flags=(--user "$(id -u):$(id -g)") ;;
    *) auth_flags=("--userns=keep-id:uid=1001,gid=1001") ;;
esac
auth_flags+=(-v "$SSO_AUTH_CONFIG_PATH:/auth:z" -e SM_AUTH_DIR=/auth)

# Check dex-token.json on the host (matching proxy_auth.cached_token) to avoid spawning a second container per call.
has_cached_token() {
    local token_path="$SSO_AUTH_CONFIG_PATH/dex-token.json"
    [[ -f "$token_path" && ! -L "$token_path" ]] || return 1
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$token_path" 9>&- <<'PY'
import base64, json, os, sys, time
try:
    path = sys.argv[1]
    st = os.lstat(path)
    if os.path.islink(path) or (st.st_mode & 0o077):
        sys.exit(1)
    with open(path) as f:
        token = json.load(f)["id_token"]
    parts = token.split(".")
    if len(parts) != 3:
        sys.exit(1)
    header, payload = parts[0], parts[1]
    if not isinstance(json.loads(base64.urlsafe_b64decode(header + "=" * (-len(header) % 4))), dict):
        sys.exit(1)
    claims = json.loads(base64.urlsafe_b64decode(payload + "=" * (-len(payload) % 4)))
    now = time.time()
    valid_until = min(claims["exp"], claims["iat"] + 3600)
    ok = (
        claims.get("iss") == "https://idp.ci.openshift.org"
        and claims.get("aud") == "gsm-cli"
        and claims["iat"] <= now + 60
        and valid_until > now + 180
    )
    sys.exit(0 if ok else 1)
except Exception:
    sys.exit(1)
PY
        return
    fi
    "$CONTAINER_ENGINE" run --rm --network=none "${auth_flags[@]}" \
        --entrypoint python3 "$IMAGE" -c \
        'import sys; import proxy_auth; sys.exit(0 if proxy_auth.cached_token() else 1)' 9>&-
}

needs_login=true
if [[ "${args[0]:-}" != "login" ]] && has_cached_token; then
    needs_login=false
fi
if [[ "$needs_login" = true ]]; then
    acquire_lock
    if [[ "${args[0]:-}" != "login" ]] && has_cached_token; then
        needs_login=false
        release_lock
    fi
fi
if [[ "$needs_login" = true ]]; then
    browser_dir="$(mktemp -d "$SSO_AUTH_CONFIG_PATH/browser.XXXXXX")"
    (
        exec 9>&-
        while true; do
            if [[ -f "$browser_dir/url" ]]; then
                url="$(<"$browser_dir/url")"
                rm -f "$browser_dir/url"
                case "$url" in
                    https://idp.ci.openshift.org/auth\?*)
                        opener=xdg-open
                        if [[ "$(uname -s)" = Darwin ]]; then
                            opener=open
                        fi
                        if ! "$opener" "$url" >/dev/null 2>&1; then
                            printf 'Could not open a browser. To log in, open this URL in a browser on this machine:\n\n    %s\n\n' "$url" >&2
                        fi
                        ;;
                esac
            fi
            sleep 0.2
        done
    ) &
    browser_pid=$!
    auth_flags+=(-p 127.0.0.1:8085:8085
        -v "$browser_dir:/browser:z"
        -e SM_CALLBACK_HOST=0.0.0.0 -e SM_BROWSER_REQUEST=/browser/url)
fi

if [[ ${#tty_flags[@]} -gt 0 ]]; then
    "$CONTAINER_ENGINE" run --rm --init "${tty_flags[@]}" \
        ${auth_flags[@]+"${auth_flags[@]}"} \
        ${file_mount[@]+"${file_mount[@]}"} \
        "$IMAGE" ${args[@]+"${args[@]}"} 9>&-
else
    if { exec 3<&0; } 2>/dev/null; then
        "$CONTAINER_ENGINE" run --rm --init \
            ${auth_flags[@]+"${auth_flags[@]}"} \
            ${file_mount[@]+"${file_mount[@]}"} \
            "$IMAGE" ${args[@]+"${args[@]}"} 9>&- <&3 3<&- &
        child_pid=$!
        exec 3<&-
    else
        "$CONTAINER_ENGINE" run --rm --init \
            ${auth_flags[@]+"${auth_flags[@]}"} \
            ${file_mount[@]+"${file_mount[@]}"} \
            "$IMAGE" ${args[@]+"${args[@]}"} 9>&- &
        child_pid=$!
    fi
    rc=0
    wait "$child_pid" || rc=$?
    child_pid=""
    exit "$rc"
fi
