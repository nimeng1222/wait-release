#!/bin/bash
set -euo pipefail

# ============================================================
#  Wait Monitor — Installer & Manager
# ============================================================

# ── Color definitions ──────────────────────────────────────
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

# ── Global variables ───────────────────────────────────────
# [S-H2] Keep the root-owned executable (/usr/local/bin/wait-monitor, 0755)
# completely outside the wait-monitor-writable state directory (/opt/wait-monitor,
# 0750) so a compromised service process cannot overwrite its own binary or plant
# symlinks for root to follow during upgrades.
BINARY_DIR="/usr/local/bin"
BINARY_PATH="${BINARY_DIR}/wait-monitor"
DATA_DIR="/opt/wait-monitor"
LEGACY_BINARY_PATH="${DATA_DIR}/wait-monitor"
SERVICE_NAME="wait-monitor"
DEFAULT_PORT="25774"
LISTEN_PORT=""
DEFAULT_RELEASE_REPO_URL="https://github.com/nimeng1222/wait-release/releases"
RELEASE_REPO_URL="${WAIT_MAIN_RELEASE_REPO_URL:-$DEFAULT_RELEASE_REPO_URL}"
RELEASE_VERSION="${WAIT_MAIN_RELEASE_VERSION:-}"
RELEASE_PUBKEY_DER_SHA256="fd23f7753c6f9865adaeed9178ed222fbf1f6e173d89334783dcacb4915c3166"
RELEASE_PUBKEY_PEM='-----BEGIN PUBLIC KEY-----
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE29f9FZIEMzvfTiaJGd6zPgpOZnIL
jndWyXnh3jM+TWNVvBarlcPGAEDxmIQAAYel8QIDJgzIs7xSKE9oLtvmmg==
-----END PUBLIC KEY-----'
SYSTEMD_UNIT_DIR="/etc/systemd/system"
SERVICE_USER="wait-monitor"
SERVICE_GROUP="wait-monitor"
RUNTIME_USER="root"
RUNTIME_GROUP="root"
SERVICE_DATA_DIR="${DATA_DIR}/data"
TMP_DOWNLOAD_PATH=""
TMP_FILES=()
TMP_DIRS=()

# ── CLI / prompt state ─────────────────────────────────────
# 没有任何参数时行为与旧版完全一致（root 检查 + 交互菜单）。
ASSUME_YES=0
NON_INTERACTIVE=0
CLI_ACTION=""
CLI_RP_TYPE=""
RP_DOMAIN=""
RP_EMAIL=""
RP_PORT=""
RP_TYPE=""
RP_BIND_LOCALHOST="ask"       # ask | yes | no
RP_RESTORE_PUBLIC_PORT="ask"  # ask | yes | no
RP_RUN_CERTBOT="ask"          # ask | yes | no
KEEP_REVERSE_PROXY=0
RP_REMOVED_CADDY=0
RP_REMOVED_NGINX=0
RESET_PASSWORD_USER="admin"
PURGE_DATA="ask"              # ask | yes | no（仅 --uninstall 使用）

# 已是 root 时提示命令无需 sudo（部分最小化系统没有安装 sudo）；非 root 才提示 sudo。
if [ "${EUID:-$(id -u)}" -eq 0 ]; then
    ROOT_CMD_PREFIX=""
else
    ROOT_CMD_PREFIX="sudo "
fi

# ── Reverse proxy paths (optional feature) ─────────────────
# 所有路径都是变量，测试在 source 之后覆盖它们即可在临时目录里跑完整流程。
RP_MARKER="# Managed by install-wait.sh (wait-monitor reverse proxy). DO NOT EDIT."
RP_CADDY_IMPORT_COMMENT="# wait-monitor: import added by install-wait.sh"
RP_CADDY_IMPORT_LINE="import conf.d/*.caddy"
RP_STATE_DIR="/etc/wait-monitor"
RP_STATE_FILE="${RP_STATE_DIR}/reverse-proxy.state"
NGINX_CONF_DIR="/etc/nginx"
CADDY_CONF_DIR="/etc/caddy"
LETSENCRYPT_LIVE_DIR="/etc/letsencrypt/live"
CADDY_APT_KEYRING="/usr/share/keyrings/caddy-stable-archive-keyring.gpg"
CADDY_APT_LIST="/etc/apt/sources.list.d/caddy-stable.list"

cleanup() {
    if [ -n "$TMP_DOWNLOAD_PATH" ] && [ -f "$TMP_DOWNLOAD_PATH" ]; then
        rm -f "$TMP_DOWNLOAD_PATH"
    fi
    local tmp_path
    for tmp_path in "${TMP_FILES[@]+"${TMP_FILES[@]}"}"; do
        if [ -n "$tmp_path" ] && [ -f "$tmp_path" ]; then
            rm -f "$tmp_path"
        fi
    done
    for tmp_path in "${TMP_DIRS[@]+"${TMP_DIRS[@]}"}"; do
        if [ -n "$tmp_path" ] && [ -d "$tmp_path" ]; then
            rm -rf "$tmp_path"
        fi
    done
}
trap cleanup EXIT

# ── Logging helpers ────────────────────────────────────────
info()    { echo -e "${NC}$1${NC}"; }
ok()      { echo -e "${GREEN}  ✓  $1${NC}"; }
warn()    { echo -e "${YELLOW}  ⚠  $1${NC}"; }
err()     { echo -e "${RED}  ✗  $1${NC}" >&2; }
step()    { echo -e "${CYAN}${BOLD}▸${NC} ${BOLD}$1${NC}"; }
divider() { echo -e "${CYAN}──────────────────────────────────────────────────────${NC}"; }

# ── Yes/no prompt ──────────────────────────────────────────
rp_trim() {
    local value="$1"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    printf '%s' "$value"
}

# prompt_yes_no <问题> <默认 Y|N> [颜色]
#   --yes            → 一律视为 yes
#   非交互且无 --yes → 采用默认值（调用方负责把破坏性操作的默认值设为 N）
#   交互             → 循环询问，回车采用默认值，EOF 采用默认值
prompt_yes_no() {
    local question="$1" default="${2:-Y}" color="${3:-$CYAN}" hint reply
    if [ "$default" = "Y" ]; then hint="Y/n"; else hint="y/N"; fi
    if [ "$ASSUME_YES" = "1" ]; then
        return 0
    fi
    if [ "$NON_INTERACTIVE" = "1" ]; then
        [ "$default" = "Y" ]
        return
    fi
    while true; do
        printf '  %b%s%b (%s): ' "$color" "$question" "$NC" "$hint"
        if ! read -r reply; then
            reply=""
        fi
        reply="$(rp_trim "$reply")"
        case "$reply" in
            [Yy]|[Yy][Ee][Ss]) return 0 ;;
            [Nn]|[Nn][Oo]) return 1 ;;
            "") if [ "$default" = "Y" ]; then return 0; else return 1; fi ;;
            *) err "请输入 y 或 n" ;;
        esac
    done
}

# ── Startup config validation ([S-M2]) ─────────────────────
validate_release_config() {
    if [[ ! "$RELEASE_REPO_URL" =~ ^https://[A-Za-z0-9._/-]+$ ]]; then
        err "WAIT_MAIN_RELEASE_REPO_URL 格式无效（仅允许 https://[A-Za-z0-9._/-]+）: ${RELEASE_REPO_URL}"
        return 1
    fi
    RELEASE_REPO_URL="${RELEASE_REPO_URL%/}"
    if [ -n "$RELEASE_VERSION" ] && [[ ! "$RELEASE_VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        err "WAIT_MAIN_RELEASE_VERSION 格式无效（需为空或 vX.Y.Z）: ${RELEASE_VERSION}"
        return 1
    fi
}

validate_release_config

if [ -n "$RELEASE_VERSION" ]; then
    RELEASE_LABEL="$RELEASE_VERSION"
else
    RELEASE_LABEL="latest"
fi

make_private_temp_dir() {
    local prefix="${1:-wait-monitor}"
    local old_umask dir
    old_umask="$(umask)"
    umask 077
    dir="$(mktemp -d "${TMPDIR:-/tmp}/${prefix}.XXXXXX")"
    umask "$old_umask"
    if command -v chmod >/dev/null 2>&1; then
        chmod 700 "$dir"
    fi
    printf '%s\n' "$dir"
}

make_private_temp_file() {
    local prefix="${1:-wait-monitor}"
    local old_umask path
    old_umask="$(umask)"
    umask 077
    path="$(mktemp "${TMPDIR:-/tmp}/${prefix}.XXXXXX")"
    umask "$old_umask"
    printf '%s\n' "$path"
}

# ── Spinner for long-running tasks ─────────────────────────
spinner() {
    local pid=$1
    local msg=$2
    local spin='⣾⣽⣻⢿⡿⣟⣯⣷'
    local i=0
    while kill -0 "$pid" 2>/dev/null; do
        i=$(( (i+1) % 8 ))
        printf '\r  %b%s%b  %s' "$CYAN" "${spin:$i:1}" "$NC" "$msg"
        sleep 0.1
    done
    wait "$pid"
    local ret=$?
    printf "\r"
    return $ret
}

# ── Banner ─────────────────────────────────────────────────
show_banner() {
    clear
    echo
    echo -e "${CYAN}${BOLD}"
    echo "   ██╗    ██╗███████╗██╗      ██████╗ ██████╗ ██████╗ ███████╗██████╗ "
    echo "   ██║    ██║██╔════╝██║     ██╔═══██╗██╔══██╗██╔══██╗██╔════╝██╔══██╗"
    echo "   ██║ █╗ ██║█████╗  ██║     ██║   ██║██████╔╝██║  ██║█████╗  ██████╔╝"
    echo "   ██║███╗██║██╔══╝  ██║     ██║   ██║██╔═══╝ ██║  ██║██╔══╝  ██╔══██╗"
    echo "   ╚███╔███╔╝███████╗███████╗╚██████╔╝██║     ██████╔╝███████╗██║  ██║"
    echo "    ╚══╝╚══╝ ╚══════╝╚══════╝ ╚═════╝ ╚═╝     ╚═════╝ ╚══════╝╚═╝  ╚═╝"
    echo
    echo -e "   ${GREEN}${BOLD}Infrastructure Monitor  •  ${RELEASE_LABEL}${NC}"
    echo
    divider
    echo
}

build_download_url() {
    local file_name="$1"
    if [ -n "$RELEASE_VERSION" ]; then
        echo "${RELEASE_REPO_URL}/download/${RELEASE_VERSION}/${file_name}"
    else
        echo "${RELEASE_REPO_URL}/latest/download/${file_name}"
    fi
}

download_release_asset() {
    local url="$1"
    local output_path="$2"
    local max_bytes="${3:-209715200}"
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 \
        --connect-timeout 15 --max-time 300 --max-filesize "$max_bytes" \
        -fL -o "$output_path" "$url"
}

sha256_file() {
    local file_path="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file_path" | awk '{print $1}'
        return
    fi
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file_path" | awk '{print $1}'
        return
    fi
    if command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 "$file_path" | awk '{print $NF}'
        return
    fi
    err "未找到 sha256 校验工具"
    exit 1
}

download_release_checksums() {
    local checksum_url
    local checksums_path="$1"
    checksum_url="$(build_download_url "SHA256SUMS.txt")"
    download_release_asset "$checksum_url" "$checksums_path" 262144
}

download_release_signature_sidecar() {
    local file_name="$1"
    local signature_path="$2"
    local signature_url
    signature_url="$(build_download_url "${file_name}.sig")"
    download_release_asset "$signature_url" "$signature_path" 65536
}

verify_file_with_local_signature() {
    local file_path="$1"
    local signature_path="$2"
    local label="$3"
    local public_key_path

    if [ ! -f "$signature_path" ] || [ -L "$signature_path" ]; then
        err "缺少有效签名文件: ${signature_path}"
        return 1
    fi
    public_key_path="$(make_private_temp_file "wait-pubkey")"
    TMP_FILES+=("$public_key_path")
    printf '%s\n' "$RELEASE_PUBKEY_PEM" > "$public_key_path"
    if ! openssl dgst -sha256 -verify "$public_key_path" -signature "$signature_path" "$file_path" >/dev/null 2>&1; then
        rm -f "$public_key_path"
        err "签名校验失败: ${label}"
        return 1
    fi
    rm -f "$public_key_path"
    ok "ECDSA 签名校验通过 (${label})"
}

verify_release_signature() {
    local file_path="$1"
    local file_name="$2"
    local signature_path

    signature_path="$(make_private_temp_file "wait-sig")"
    TMP_FILES+=("$signature_path")
    if ! download_release_signature_sidecar "$file_name" "$signature_path"; then
        rm -f "$signature_path"
        err "无法下载 ${file_name}.sig，拒绝安装未签名二进制"
        return 1
    fi
    if ! verify_file_with_local_signature "$file_path" "$signature_path" "$file_name"; then
        rm -f "$signature_path"
        return 1
    fi
    rm -f "$signature_path"
}

expected_release_checksum() {
    local checksums_path="$1"
    local file_name="$2"
    awk -v bare="$file_name" -v wait_main_path="wait-main/${file_name}" '$2 == bare || $2 == wait_main_path { print $1; exit }' "$checksums_path"
}

# [S-H3] Always authenticate SHA256SUMS.txt via SHA256SUMS.txt.sig against the
# pinned embedded ECDSA public key BEFORE trusting any digest listed inside it,
# and also verify the binary's own detached .sig and SHA-256 digest.
verify_downloaded_release_file() {
    local file_path="$1"
    local file_name="$2"
    local meta_dir checksums_path checksums_sig_path
    local expected_hash
    local actual_hash

    meta_dir="$(make_private_temp_dir "wait-checksums")"
    TMP_DIRS+=("$meta_dir")
    checksums_path="${meta_dir}/SHA256SUMS.txt"
    checksums_sig_path="${meta_dir}/SHA256SUMS.txt.sig"

    if ! download_release_checksums "$checksums_path"; then
        rm -rf "$meta_dir"
        err "无法下载 SHA256SUMS.txt，拒绝安装未校验二进制"
        return 1
    fi
    if ! download_release_signature_sidecar "SHA256SUMS.txt" "$checksums_sig_path"; then
        rm -rf "$meta_dir"
        err "无法下载 SHA256SUMS.txt.sig，拒绝信任未签名校验清单"
        return 1
    fi
    if ! verify_file_with_local_signature "$checksums_path" "$checksums_sig_path" "SHA256SUMS.txt"; then
        rm -rf "$meta_dir"
        return 1
    fi

    expected_hash="$(expected_release_checksum "$checksums_path" "$file_name")"
    rm -rf "$meta_dir"

    if [ -z "$expected_hash" ]; then
        err "SHA256SUMS.txt 中未找到 ${file_name} 的校验值"
        return 1
    fi
    if [[ ! "$expected_hash" =~ ^[0-9a-fA-F]{64}$ ]]; then
        err "SHA256SUMS.txt 中 ${file_name} 的校验值格式无效"
        return 1
    fi
    expected_hash="$(printf '%s' "$expected_hash" | tr 'A-F' 'a-f')"

    if ! verify_release_signature "$file_path" "$file_name"; then
        return 1
    fi

    actual_hash="$(sha256_file "$file_path")"
    if [ "$actual_hash" != "$expected_hash" ]; then
        err "下载文件校验失败: expected ${expected_hash}, got ${actual_hash}"
        return 1
    fi

    ok "下载文件 SHA256 校验通过"
}

copy_backup_verified() {
    local source_path="$1"
    local backup_path="$2"

    if [ -L "$source_path" ] || [ ! -f "$source_path" ]; then
        return 1
    fi
    rm -f "$backup_path"
    cp -P "$source_path" "$backup_path"
    if [ ! -s "$backup_path" ]; then
        return 1
    fi

    local source_hash
    local backup_hash
    source_hash="$(sha256_file "$source_path")"
    backup_hash="$(sha256_file "$backup_path")"
    if [ "$source_hash" != "$backup_hash" ]; then
        return 1
    fi

    chmod 700 "$backup_path"
    printf '%s\n' "$source_hash"
}

install_root_file() {
    local src_path="$1"
    local dst_path="$2"
    local mode="$3"
    if [ "${EUID:-1}" -eq 0 ]; then
        install -o root -g root -m "$mode" "$src_path" "$dst_path"
    else
        install -m "$mode" "$src_path" "$dst_path"
    fi
}

install_binary_safe() {
    local src_path="$1"
    local dst_path="$2"
    local dst_dir
    dst_dir="$(dirname "$dst_path")"

    if [ -L "$dst_dir" ] || [ -L "$dst_path" ]; then
        err "拒绝向符号链接路径安装二进制: ${dst_path}"
        return 1
    fi
    if [ -e "$dst_path" ] && [ ! -f "$dst_path" ]; then
        err "目标路径不是常规文件: ${dst_path}"
        return 1
    fi
    mkdir -p "$dst_dir"
    install_root_file "$src_path" "$dst_path" 0755
}

restore_backup_verified() {
    local backup_path="$1"
    local destination_path="$2"
    local expected_hash="$3"

    install_binary_safe "$backup_path" "$destination_path" || return 1
    if [ -n "$expected_hash" ] && [ "$(sha256_file "$destination_path")" != "$expected_hash" ]; then
        return 1
    fi
}

can_drop_privs_for_verify() {
    [ "${EUID:-1}" -eq 0 ] \
        && [ "$RUNTIME_USER" != "root" ] \
        && id -u "$RUNTIME_USER" >/dev/null 2>&1 \
        && { command -v runuser >/dev/null 2>&1 || command -v su >/dev/null 2>&1; }
}

run_compat_probe_as_user() {
    local user="$1"
    local work_dir="$2"
    local bin_path="$3"
    local db_file="${work_dir}/wait.db"
    if command -v runuser >/dev/null 2>&1; then
        (cd "$work_dir" && runuser -u "$user" -- env WAIT_DB_FILE="$db_file" "$bin_path" server -l 127.0.0.1:0)
    else
        # shellcheck disable=SC2016
        su -s /bin/sh "$user" -c 'cd "$1" && WAIT_DB_FILE="$2" exec "$3" server -l 127.0.0.1:0' _ "$work_dir" "$db_file" "$bin_path"
    fi
}

verify_binary_compatible() {
    local binary_path="$1"
    local verify_output=""
    local verify_status=0
    local verify_dir work_dir probe_bin drop_privs=0

    verify_dir="$(make_private_temp_dir "wait-monitor-verify")"
    TMP_DIRS+=("$verify_dir")
    work_dir="$verify_dir"
    probe_bin="$binary_path"

    if can_drop_privs_for_verify; then
        drop_privs=1
        mkdir -p "${verify_dir}/bin" "${verify_dir}/work"
        install -o root -g "$RUNTIME_GROUP" -m 0550 "$binary_path" "${verify_dir}/bin/wait-monitor"
        chown "root:${RUNTIME_GROUP}" "$verify_dir" "${verify_dir}/bin"
        chmod 0750 "$verify_dir" "${verify_dir}/bin"
        chown "${RUNTIME_USER}:${RUNTIME_GROUP}" "${verify_dir}/work"
        chmod 0700 "${verify_dir}/work"
        work_dir="${verify_dir}/work"
        probe_bin="${verify_dir}/bin/wait-monitor"
    fi

    if command -v timeout >/dev/null 2>&1; then
        if [ "$drop_privs" -eq 1 ]; then
            if command -v runuser >/dev/null 2>&1; then
                verify_output="$(cd "$work_dir" && timeout 8s runuser -u "$RUNTIME_USER" -- env WAIT_DB_FILE="${work_dir}/wait.db" "$probe_bin" server -l 127.0.0.1:0 2>&1)" || verify_status=$?
            else
                # shellcheck disable=SC2016
                verify_output="$(timeout 8s su -s /bin/sh "$RUNTIME_USER" -c 'cd "$1" && WAIT_DB_FILE="$2" exec "$3" server -l 127.0.0.1:0' _ "$work_dir" "${work_dir}/wait.db" "$probe_bin" 2>&1)" || verify_status=$?
            fi
        else
            verify_output="$(cd "$work_dir" && WAIT_DB_FILE="${work_dir}/wait.db" timeout 8s "$probe_bin" server -l 127.0.0.1:0 2>&1)" || verify_status=$?
        fi
    else
        local out_file="${verify_dir}/verify.log"
        local pid waited=0
        if [ "$drop_privs" -eq 1 ]; then
            run_compat_probe_as_user "$RUNTIME_USER" "$work_dir" "$probe_bin" >"$out_file" 2>&1 &
        else
            (cd "$work_dir" && WAIT_DB_FILE="${work_dir}/wait.db" "$probe_bin" server -l 127.0.0.1:0 >"$out_file" 2>&1) &
        fi
        pid=$!
        while kill -0 "$pid" 2>/dev/null && [ "$waited" -lt 8 ]; do
            sleep 1
            waited=$((waited + 1))
        done
        if kill -0 "$pid" 2>/dev/null; then
            kill "$pid" >/dev/null 2>&1 || true
            wait "$pid" 2>/dev/null || true
            verify_status=124
        else
            wait "$pid" || verify_status=$?
        fi
        if [ -f "$out_file" ]; then
            verify_output="$(cat "$out_file")"
        fi
    fi
    rm -rf "$verify_dir"
    if echo "$verify_output" | grep -qi "CGO_ENABLED\|go-sqlite3\|requires cgo\|sqlite3.*cgo"; then
        return 1
    fi
    if [ "$verify_status" -ne 0 ] && [ "$verify_status" -ne 124 ]; then
        return 1
    fi
}

ensure_service_account() {
    if id -u "$SERVICE_USER" >/dev/null 2>&1; then
        return 0
    fi

    if command -v useradd >/dev/null 2>&1; then
        useradd --system --home-dir "$DATA_DIR" --shell /usr/sbin/nologin --user-group "$SERVICE_USER" 2>/dev/null \
            || useradd --system --home "$DATA_DIR" --shell /bin/false "$SERVICE_USER" 2>/dev/null \
            || true
    elif command -v adduser >/dev/null 2>&1; then
        adduser --system --home "$DATA_DIR" --shell /usr/sbin/nologin "$SERVICE_USER" 2>/dev/null \
            || adduser -S -D -H -h "$DATA_DIR" "$SERVICE_USER" 2>/dev/null \
            || true
    fi

    id -u "$SERVICE_USER" >/dev/null 2>&1
}

select_runtime_identity() {
    RUNTIME_USER="root"
    RUNTIME_GROUP="root"

    if ensure_service_account; then
        # review-2026-07-27 low：低端口由 systemd unit 的 AmbientCapabilities=CAP_NET_BIND_SERVICE
        # 授权，无需依赖本机 setcap 命令即可坚持非 root 运行。
        RUNTIME_USER="$SERVICE_USER"
        RUNTIME_GROUP="$(id -gn "$RUNTIME_USER" 2>/dev/null || printf '%s' "$SERVICE_GROUP")"
        return 0
    fi

    if [ "${WAIT_ALLOW_ROOT:-0}" = "1" ]; then
        warn "无法创建专用服务账号 ${SERVICE_USER}，因已显式设置 WAIT_ALLOW_ROOT=1，将继续以 root 运行"
        return 0
    fi

    err "无法创建专用服务账号 ${SERVICE_USER}，拒绝默认回退到 root 运行。"
    err "请检查 useradd/adduser 或手动创建账号 ${SERVICE_USER}；如确需以 root 运行，请显式设置 WAIT_ALLOW_ROOT=1。"
    return 1
}

prepare_runtime_paths() {
    mkdir -p "$DATA_DIR" "$SERVICE_DATA_DIR"
    if [ "$RUNTIME_USER" != "root" ]; then
        # 运行用户非 root：必须让它对 DATA_DIR 有进入及备份还原原子重命名权限
        # （stageBackupRestore 会执行 os.Rename("./data", "./data.old")）。
        chown -h "$RUNTIME_USER:$RUNTIME_GROUP" "$DATA_DIR"
        chmod 750 "$DATA_DIR"
        chown -R -h "$RUNTIME_USER:$RUNTIME_GROUP" "$SERVICE_DATA_DIR"
        chmod 750 "$SERVICE_DATA_DIR"
    else
        chmod 700 "$DATA_DIR"
    fi
}

current_service_file() {
    echo "${SYSTEMD_UNIT_DIR}/${SERVICE_NAME}.service"
}

current_service_user() {
    local service_file
    service_file="$(current_service_file)"
    if [ ! -f "$service_file" ]; then
        echo "root"
        return
    fi
    sed -n 's/^User=//p' "$service_file" | head -n 1
}

current_service_group() {
    local service_file
    service_file="$(current_service_file)"
    if [ ! -f "$service_file" ]; then
        return
    fi
    sed -n 's/^Group=//p' "$service_file" | head -n 1
}

current_service_port() {
    local service_file
    service_file="$(current_service_file)"
    if [ ! -f "$service_file" ]; then
        echo "$DEFAULT_PORT"
        return
    fi
    awk '
        /^ExecStart=/ {
            for (i = 1; i <= NF; i++) {
                if ($i == "-l" && (i + 1) <= NF) {
                    address = $(i + 1)
                    sub(/^.*:/, "", address)
                    if (address ~ /^[0-9]+$/) print address
                }
            }
        }
    ' "$service_file" | head -n 1
}

current_service_working_directory() {
    local service_file
    service_file="$(current_service_file)"
    if [ ! -f "$service_file" ]; then
        echo "$DATA_DIR"
        return
    fi
    sed -n 's/^WorkingDirectory=//p' "$service_file" | head -n 1
}

# 低端口绑定用 systemd 的 ambient capability，而不是二进制上的文件 capability。
#
# review-2026-07-26 P0-7：原实现给二进制打 setcap cap_net_bind_service=+ep，同时
# 在 unit 里写 NoNewPrivileges=true。Linux 在 no_new_privs 下 execve 会**忽略文件
# capabilities**，进程拿到的是空能力集 —— 于是监听 80/443 直接 EACCES，安装脚本在
# 二进制和 unit 都已落盘之后才报"服务启动失败"。AmbientCapabilities 不受
# no_new_privs 影响，是这个组合下唯一可行的授权方式。
configure_binary_runtime_privileges() {
    # 清掉历史版本可能留下的文件 capability：现在改由 systemd 授予，留着只会造成困惑。
    if command -v setcap >/dev/null 2>&1; then
        setcap -r "$BINARY_PATH" 2>/dev/null || true
    fi
}

# needs_net_bind_capability 判断该配置是否需要 CAP_NET_BIND_SERVICE。
needs_net_bind_capability() {
    local port="$1"
    [ "$RUNTIME_USER" != "root" ] && [ "$port" -lt 1024 ]
}

# render_ambient_caps_directives 生成 unit 里的能力相关指令。
# [S-M2] 高端口 (>=1024) 显式设置 CapabilityBoundingSet= 清空全部能力集；
# 低端口 (<1024) 仅保留 CAP_NET_BIND_SERVICE。
render_ambient_caps_directives() {
    local port="$1"
    if needs_net_bind_capability "$port"; then
        printf 'AmbientCapabilities=CAP_NET_BIND_SERVICE\nCapabilityBoundingSet=CAP_NET_BIND_SERVICE\n'
    elif [ "$port" -lt 1024 ]; then
        printf 'CapabilityBoundingSet=CAP_NET_BIND_SERVICE\n'
    else
        printf 'CapabilityBoundingSet=\n'
    fi
}

# ── Root & systemd checks ──────────────────────────────────
check_root() {
    if [ "${EUID:-$(id -u)}" -ne 0 ]; then
        err "请使用 root 权限运行此脚本（已是 root 时无需 sudo；非 root 请使用 sudo 或 su - 切换到 root）"
        echo
        exit 1
    fi
}

check_systemd() {
    command -v systemctl >/dev/null 2>&1
}

# ── Architecture detection ─────────────────────────────────
detect_arch() {
    local arch
    arch="$(uname -m)"
    case $arch in
        x86_64|amd64)  echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        i386|i686|riscv64)
            # 构建矩阵只产 amd64/arm64（review-P3 #55），这两个架构没有对应 release
            # 资产，原实现会静默走到 404。改成明确报错，给用户清晰提示。
            err "架构 $arch 暂不支持（当前仅提供 amd64/arm64 预编译二进制）。如需支持请到 GitHub 提 issue。"
            exit 1
            ;;
        *) err "不支持的架构: $arch"; exit 1 ;;
    esac
}

# ── Install state ──────────────────────────────────────────
is_installed() {
    [ -f "$BINARY_PATH" ] || [ -f "$LEGACY_BINARY_PATH" ]
}

# 数据目录里除初始凭据文件外是否已有内容（数据库等旧数据）。
data_dir_has_existing_data() {
    [ -d "$SERVICE_DATA_DIR" ] || return 1
    find "$SERVICE_DATA_DIR" -mindepth 1 -maxdepth 1 ! -name 'initial-admin-credentials.json' -print -quit 2>/dev/null | grep -q .
}

# ── Dependencies ───────────────────────────────────────────
install_dependencies() {
    if command -v curl >/dev/null 2>&1 && command -v openssl >/dev/null 2>&1; then
        return
    fi

    step "安装 curl 与 openssl 依赖..."
    if command -v apt >/dev/null 2>&1; then
        apt update -qq && apt install -y curl openssl ca-certificates >/dev/null 2>&1
    elif command -v yum >/dev/null 2>&1; then
        yum install -y curl openssl ca-certificates >/dev/null 2>&1
    elif command -v apk >/dev/null 2>&1; then
        apk add curl openssl ca-certificates >/dev/null 2>&1
    else
        err "未找到支持的包管理器 (apt/yum/apk)"
        exit 1
    fi

    if command -v curl >/dev/null 2>&1 && command -v openssl >/dev/null 2>&1; then
        ok "curl 与 openssl 安装成功"
    else
        err "curl 或 openssl 安装失败"
        exit 1
    fi
}

# ── Install helpers ────────────────────────────────────────
install_default() {
    LISTEN_PORT="$DEFAULT_PORT"
    ok "使用默认端口: ${BOLD}$LISTEN_PORT${NC}"
    _do_install
}

install_custom() {
    echo
    while true; do
        printf '  %b请输入监听端口%b [1-65535]: ' "$CYAN" "$NC"
        read -r input_port
        if [[ "$input_port" =~ ^[0-9]+$ ]] && (( input_port >= 1 && input_port <= 65535 )); then
            LISTEN_PORT="$input_port"
            break
        fi
        err "端口号无效，请输入 1-65535 之间的数字"
    done
    _do_install
}

_do_install() {
    echo
    divider
    echo

    if is_installed; then
        warn "wait-monitor 已安装，要升级请使用升级选项"
        echo
        return
    fi

    install_dependencies

    local arch
    arch="$(detect_arch)"
    ok "检测到架构: ${BOLD}$arch${NC}"

    step "准备运行身份与数据目录..."
    if ! select_runtime_identity "$LISTEN_PORT"; then
        return 1
    fi
    prepare_runtime_paths
    ok "数据目录: $DATA_DIR"

    local file_name="wait-linux-${arch}"
    local download_url stage_dir
    download_url="$(build_download_url "$file_name")"
    stage_dir="$(make_private_temp_dir "wait-monitor-install")"
    TMP_DIRS+=("$stage_dir")

    step "下载二进制文件..."
    TMP_DOWNLOAD_PATH="${stage_dir}/${file_name}"
    (download_release_asset "$download_url" "$TMP_DOWNLOAD_PATH") 2>&1 &
    local download_pid=$!
    if ! spinner "$download_pid" "正在下载..."; then
        echo
        err "下载失败，请确认 release 产物存在且有权限访问"
        return 1
    fi
    echo

    if ! verify_downloaded_release_file "$TMP_DOWNLOAD_PATH" "$file_name"; then
        return 1
    fi

    chmod 755 "$TMP_DOWNLOAD_PATH"

    step "验证二进制兼容性..."
    if ! verify_binary_compatible "$TMP_DOWNLOAD_PATH"; then
        echo
        err "二进制文件不兼容：检测到 CGO_ENABLED=0 构建，go-sqlite3 无法工作"
        err "请重新下载最新 release：$RELEASE_REPO_URL/latest"
        err "如问题持续，请到 GitHub 提 issue：https://github.com/nimeng1222/wait-monitor/issues"
        return 1
    fi
    ok "二进制验证通过"

    if ! install_binary_safe "$TMP_DOWNLOAD_PATH" "$BINARY_PATH"; then
        return 1
    fi
    rm -rf "$stage_dir"
    TMP_DOWNLOAD_PATH=""
    ok "二进制已安装至 ${BINARY_PATH}"
    configure_binary_runtime_privileges "$LISTEN_PORT"

    if ! check_systemd; then
        warn "未检测到 systemd，跳过服务创建"
        echo
        info "  手动运行: ${CYAN}$BINARY_PATH server -l 0.0.0.0:$LISTEN_PORT${NC}"
        echo
        ok "安装完成！"
        return
    fi

    create_systemd_service "$LISTEN_PORT"

    step "注册 systemd 服务..."
    systemctl daemon-reload
    systemctl enable "${SERVICE_NAME}.service"
    systemctl start "${SERVICE_NAME}.service"
    ok "服务已注册并启动"

    if systemctl is-active --quiet "${SERVICE_NAME}.service"; then
        ok "wait-monitor 运行中"
        echo
        step "获取初始密码..."
        sleep 5
        local credential_file="${SERVICE_DATA_DIR}/initial-admin-credentials.json"
        local username=""
        local password=""
        if [ -f "$credential_file" ]; then
            username=$(sed -n 's/.*"username":[[:space:]]*"\([^"]*\)".*/\1/p' "$credential_file" 2>/dev/null | head -n 1 || true)
            password=$(sed -n 's/.*"password":[[:space:]]*"\([^"]*\)".*/\1/p' "$credential_file" 2>/dev/null | head -n 1 || true)
        fi
        if [ -z "$password" ]; then
            if [ ! -f "$credential_file" ] && data_dir_has_existing_data; then
                warn "检测到已有旧数据（${SERVICE_DATA_DIR}），已沿用原账户；初始密码只在首次全新安装时生成"
                info "  首次成功登录后凭据文件也会被删除；如需重新登录，请使用「重置管理员密码」功能"
                info "  例如: ${CYAN}${ROOT_CMD_PREFIX}bash install-wait.sh --reset-password${NC}"
            else
                warn "未能读取初始凭据文件，请检查 ${credential_file}"
                info "  如需重新设置管理员密码，请使用「重置管理员密码」功能: ${CYAN}${ROOT_CMD_PREFIX}bash install-wait.sh --reset-password${NC}"
            fi
        fi
        show_access_info "$username" "$password" "$LISTEN_PORT" "$credential_file"
    else
        err "wait-monitor 服务启动失败"
        info "  查看日志: ${CYAN}journalctl -u ${SERVICE_NAME} -f${NC}"
        return 1
    fi
}

# ── Install entry ──────────────────────────────────────────
install_binary() {
    echo
    step "安装 wait-monitor"
    echo
    info "  ${BOLD}1)${NC}  默认安装  (端口 ${CYAN}$DEFAULT_PORT${NC})"
    info "  ${BOLD}2)${NC}  自定义端口"
    echo
    read -r -p "  选择 [1-2]: " choice
    echo

    case $choice in
        1) install_default ;;
        2) install_custom ;;
        *) err "无效选项"; return 1 ;;
    esac
}

# ── systemd service ────────────────────────────────────────
# ProtectSystem=strict（原为 full）让状态目录之外的整个文件系统只读；
# full 只覆盖 /usr、/boot、/etc，/opt、/var、/srv 都还是可写的。
#
# ReadWritePaths 放的是整个状态目录而不只是 data/：还原流程会在 WorkingDirectory
# 下直接 rename ./data -> ./data.old.tmp 并写 ./backup/（dbcore.go 里的原子交换），
# 只放开 data/ 会让还原在最后一步失败。二进制现已隔离到 /usr/local/bin/wait-monitor
# （root:root 0755），主服务用户无法写入；为支持面板内在线升级，仅额外放开
# BINARY_DIR 给 root 身份的 ExecStartPre 钩子（+ 前缀），主进程仍受目录权限限制。
# review-2026-07-26 P1-10 / [S-H2] / [S-M2]
create_systemd_service() {
    local port="$1"
    local service_file="${SYSTEMD_UNIT_DIR}/${SERVICE_NAME}.service"
    local AMBIENT_CAPS_DIRECTIVES
    AMBIENT_CAPS_DIRECTIVES="$(render_ambient_caps_directives "$port"; printf x)"
    AMBIENT_CAPS_DIRECTIVES="${AMBIENT_CAPS_DIRECTIVES%x}"
    rm -f "$(systemd_security_dropin_path 2>/dev/null || true)"
    cat > "$service_file" << EOF
[Unit]
Description=Wait Monitor Service
After=network.target

[Service]
Type=simple
Environment=WAIT_MONITOR_SELF_UPGRADE=1
ExecStartPre=+${BINARY_PATH} apply-upgrade
ExecStart=${BINARY_PATH} server -l 0.0.0.0:${port}
WorkingDirectory=${DATA_DIR}
Restart=always
TimeoutStopSec=10s
User=${RUNTIME_USER}
Group=${RUNTIME_GROUP}
UMask=0077
NoNewPrivileges=true
${AMBIENT_CAPS_DIRECTIVES}PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ProtectControlGroups=true
ProtectKernelTunables=true
ProtectKernelModules=true
RestrictSUIDSGID=true
LockPersonality=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
RestrictNamespaces=true
SystemCallArchitectures=native
MemoryDenyWriteExecute=true
ReadWritePaths=${DATA_DIR} ${BINARY_DIR}

[Install]
WantedBy=multi-user.target
EOF
    ok "systemd 服务文件已创建"
}

systemd_security_dropin_path() {
    echo "${SYSTEMD_UNIT_DIR}/${SERVICE_NAME}.service.d/20-wait-security.conf"
}

create_systemd_security_dropin() {
    local port="$1"
    local writable_path="$2"
    local dropin_path
    local AMBIENT_CAPS_DIRECTIVES
    dropin_path="$(systemd_security_dropin_path)"
    AMBIENT_CAPS_DIRECTIVES="$(render_ambient_caps_directives "$port"; printf x)"
    AMBIENT_CAPS_DIRECTIVES="${AMBIENT_CAPS_DIRECTIVES%x}"
    mkdir -p "$(dirname "$dropin_path")"
    cat > "$dropin_path" << EOF
[Service]
NoNewPrivileges=true
${AMBIENT_CAPS_DIRECTIVES}PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ProtectControlGroups=true
ProtectKernelTunables=true
ProtectKernelModules=true
RestrictSUIDSGID=true
LockPersonality=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
RestrictNamespaces=true
SystemCallArchitectures=native
MemoryDenyWriteExecute=true
ReadWritePaths=${writable_path} ${BINARY_DIR}
EOF
}

# 确保已有 systemd 主 unit 具备在线升级钩子（升级自旧版本时补写）。
# 保留管理员自定义的其它行，只插入缺失的两行；失败不阻止本次脚本升级。
ensure_self_upgrade_hook() {
    local service_file="$1"
    [ -f "$service_file" ] || return 0
    if [ -L "$service_file" ]; then
        return 1
    fi
    local hook_line="ExecStartPre=+${BINARY_PATH} apply-upgrade"
    local env_line="Environment=WAIT_MONITOR_SELF_UPGRADE=1"
    if grep -Fq "$hook_line" "$service_file" && grep -Fq "$env_line" "$service_file"; then
        return 0
    fi
    local tmp_file
    tmp_file="$(make_private_temp_file "wait-service-hook")"
    TMP_FILES+=("$tmp_file")
    if ! awk -v hook="$hook_line" -v envline="$env_line" '
        { lines[NR] = $0 }
        END {
            for (i = 1; i <= NR; i++) {
                if (lines[i] == hook) has_hook = 1
                if (lines[i] == envline) has_env = 1
            }
            for (i = 1; i <= NR; i++) {
                print lines[i]
                if (lines[i] == "[Service]") {
                    if (!has_env && !env_added) { print envline; env_added = 1 }
                    if (!has_hook && !hook_added) { print hook; hook_added = 1 }
                }
            }
        }
    ' "$service_file" > "$tmp_file"; then
        rm -f "$tmp_file"
        return 1
    fi
    if ! install_root_file "$tmp_file" "$service_file" 0644; then
        rm -f "$tmp_file"
        return 1
    fi
    rm -f "$tmp_file"
    return 0
}

# ── Access info ────────────────────────────────────────────
show_access_info() {
    local username=$1
    local password=$2
    local port=${3:-$DEFAULT_PORT}
    local credential_file=$4
    local ip
    ip=$(hostname -I 2>/dev/null | awk '{print $1}' || true)
    if [ -z "$ip" ]; then
        ip="<your-server-ip>"
    fi

    echo
    divider
    echo
    echo -e "  ${GREEN}${BOLD}🎉 安装完成！${NC}"
    echo
    divider
    echo
    info "  ${BOLD}访问地址${NC}"
    info "    ${CYAN}http://${ip}:${port}${NC}"
    if [ -n "$password" ]; then
        echo
        info "  ${BOLD}初始登录信息${NC}  (仅显示一次)"
        info "    用户名: ${YELLOW}${BOLD}${username:-admin}${NC}"
        info "    密码: ${YELLOW}${BOLD}$password${NC}"
        if [ -n "$credential_file" ]; then
            info "    凭据文件: ${CYAN}${credential_file}${NC}"
        fi
    fi
    echo
    divider
    echo
    info "  ${BOLD}常用命令${NC}"
    info "    状态: ${CYAN}systemctl status $SERVICE_NAME${NC}"
    info "    日志: ${CYAN}journalctl -u $SERVICE_NAME -f${NC}"
    info "    重启: ${CYAN}systemctl restart $SERVICE_NAME${NC}"
    info "    重置管理员密码: ${CYAN}${ROOT_CMD_PREFIX}bash install-wait.sh --reset-password${NC}"
    echo
}

stop_service_quickly() {
    local service_unit="${SERVICE_NAME}.service"
    local timeout_seconds="${WAIT_SERVICE_STOP_TIMEOUT:-10}"

    if ! systemctl is-active --quiet "$service_unit"; then
        ok "服务未运行"
        return 0
    fi

    step "停止 wait-monitor 服务..."
    systemctl stop --no-block "$service_unit" >/dev/null 2>&1 || true

    local i
    for ((i = 0; i < timeout_seconds; i++)); do
        if ! systemctl is-active --quiet "$service_unit"; then
            systemctl reset-failed "$service_unit" >/dev/null 2>&1 || true
            ok "服务已停止"
            return 0
        fi
        sleep 1
    done

    warn "服务停止超过 ${timeout_seconds}s，强制结束旧进程..."
    systemctl kill -s SIGKILL "$service_unit" >/dev/null 2>&1 || true

    for ((i = 0; i < 5; i++)); do
        if ! systemctl is-active --quiet "$service_unit"; then
            systemctl reset-failed "$service_unit" >/dev/null 2>&1 || true
            ok "服务已强制停止"
            return 0
        fi
        sleep 1
    done

    err "服务未能停止，请手动检查: systemctl status ${service_unit}"
    return 1
}

# ── Upgrade version helpers ────────────────────────────────
# semver_compare <vX.Y.Z|X.Y.Z> <vA.B.C|A.B.C>
# 输出 1（前者更新）、0（相同）、-1（前者更旧）；格式无效时返回非 0。
semver_compare() {
    local left="${1#v}" right="${2#v}"
    local l_major l_minor l_patch r_major r_minor r_patch
    if [[ ! "$left" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
        return 1
    fi
    l_major="${BASH_REMATCH[1]}"
    l_minor="${BASH_REMATCH[2]}"
    l_patch="${BASH_REMATCH[3]}"
    if [[ ! "$right" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
        return 1
    fi
    r_major="${BASH_REMATCH[1]}"
    r_minor="${BASH_REMATCH[2]}"
    r_patch="${BASH_REMATCH[3]}"
    l_major=$((10#$l_major)); l_minor=$((10#$l_minor)); l_patch=$((10#$l_patch))
    r_major=$((10#$r_major)); r_minor=$((10#$r_minor)); r_patch=$((10#$r_patch))
    if [ "$l_major" -ne "$r_major" ]; then
        if [ "$l_major" -gt "$r_major" ]; then echo 1; else echo -1; fi
        return 0
    fi
    if [ "$l_minor" -ne "$r_minor" ]; then
        if [ "$l_minor" -gt "$r_minor" ]; then echo 1; else echo -1; fi
        return 0
    fi
    if [ "$l_patch" -ne "$r_patch" ]; then
        if [ "$l_patch" -gt "$r_patch" ]; then echo 1; else echo -1; fi
        return 0
    fi
    echo 0
}

# 读取当前已安装版本（输出不带 v 前缀的 X.Y.Z）。
# 优先调用新版二进制的 `version` 子命令（离线、无需访问 Web/HTTP）；
# 旧版二进制没有该子命令时，回退到本机 127.0.0.1 的 /api/version。
read_installed_wait_version() {
    local binary_path="$1"
    local port="$2"
    local help_output="" candidate="" api_output=""

    if [ -x "$binary_path" ] && [ ! -L "$binary_path" ]; then
        if command -v timeout >/dev/null 2>&1; then
            help_output="$(timeout 5s "$binary_path" --help 2>/dev/null || true)"
        else
            help_output="$("$binary_path" --help 2>/dev/null || true)"
        fi
        if printf '%s\n' "$help_output" | grep -Eq '^[[:space:]]+version([[:space:]]|$)'; then
            if command -v timeout >/dev/null 2>&1; then
                candidate="$(timeout 5s "$binary_path" version 2>/dev/null || true)"
            else
                candidate="$("$binary_path" version 2>/dev/null || true)"
            fi
            candidate="$(printf '%s\n' "$candidate" | tr -d '\r' | head -n 1)"
            if [[ "$candidate" =~ v?([0-9]+\.[0-9]+\.[0-9]+) ]]; then
                printf '%s\n' "${BASH_REMATCH[1]}"
                return 0
            fi
        fi
    fi

    if [[ "$port" =~ ^[0-9]+$ ]]; then
        api_output="$(curl -fsS --connect-timeout 3 --max-time 5 "http://127.0.0.1:${port}/api/version" 2>/dev/null || true)"
        candidate="$(printf '%s' "$api_output" | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1)"
        if [[ "$candidate" =~ ^v?([0-9]+\.[0-9]+\.[0-9]+)$ ]]; then
            printf '%s\n' "${BASH_REMATCH[1]}"
            return 0
        fi
    fi
    return 1
}

# 查询发布源最新正式 Release 的版本 tag（vX.Y.Z）。
# 使用 RELEASE_REPO_URL/<latest> 的重定向结果，因此自动兼容
# WAIT_MAIN_RELEASE_REPO_URL 覆盖；不调用可能受限流的 GitHub API。
read_latest_release_version() {
    if [ -n "$RELEASE_VERSION" ]; then
        printf '%s\n' "$RELEASE_VERSION"
        return 0
    fi
    local latest_url="${RELEASE_REPO_URL}/latest"
    local effective="" base_authority eff_authority tag
    effective="$(curl --proto '=https' --proto-redir '=https' --tlsv1.2 \
        --silent --show-error --location --connect-timeout 15 --max-time 30 \
        -o /dev/null -w '%{url_effective}' "$latest_url" 2>/dev/null || true)"
    base_authority="${RELEASE_REPO_URL#https://}"
    base_authority="${base_authority%%/*}"
    if [[ "$effective" != https://* ]]; then
        return 1
    fi
    eff_authority="${effective#https://}"
    eff_authority="${eff_authority%%/*}"
    if [ "$eff_authority" != "$base_authority" ]; then
        return 1
    fi
    tag="${effective##*/}"
    if [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        printf '%s\n' "$tag"
        return 0
    fi
    return 1
}

untrack_tmp_dir() {
    local target="$1" item
    local -a kept=()
    for item in "${TMP_DIRS[@]+"${TMP_DIRS[@]}"}"; do
        if [ "$item" != "$target" ]; then
            kept+=("$item")
        fi
    done
    TMP_DIRS=("${kept[@]}")
}

# 仅在升级成功后调用：清理本次暂存目录、旧备份文件以及本脚本历史残留的
# /tmp 临时文件。绝不触碰 DATA_DIR / SERVICE_DATA_DIR 用户数据。
cleanup_upgrade_residue() {
    local current_stage="${1:-}"
    local count=0 total_kb=0 names="" path pattern size_kb tmp_root
    local -a candidates=()

    if [ -n "$current_stage" ]; then
        candidates+=("$current_stage")
    fi
    candidates+=(
        "${BINARY_PATH}.backup"
        "${BINARY_PATH}.prev"
        "${LEGACY_BINARY_PATH}.backup"
        "${LEGACY_BINARY_PATH}.prev"
    )
    tmp_root="${TMPDIR:-/tmp}"
    tmp_root="${tmp_root%/}"
    if [ -d "$tmp_root" ]; then
        shopt -s nullglob
        for pattern in \
            "wait-monitor-upgrade.*" \
            "wait-monitor-install.*" \
            "wait-checksums.*" \
            "wait-monitor-verify.*" \
            "wait-pubkey.*" \
            "wait-sig.*" \
            "wait-service-hook.*"
        do
            for path in "$tmp_root"/$pattern; do
                candidates+=("$path")
            done
        done
        shopt -u nullglob
    fi

    for path in "${candidates[@]+"${candidates[@]}"}"; do
        [ -n "$path" ] || continue
        case "$path" in
            "$DATA_DIR"|"$SERVICE_DATA_DIR"|"$DATA_DIR/data"|"$DATA_DIR/data/"*) continue ;;
        esac
        if [ ! -e "$path" ] && [ ! -L "$path" ]; then
            continue
        fi
        case "$path" in
            *.backup|*.prev)
                if [ -L "$path" ] || [ ! -f "$path" ]; then
                    continue
                fi
                ;;
        esac
        size_kb="$(du -sk "$path" 2>/dev/null | awk '{print $1}' || true)"
        [[ "$size_kb" =~ ^[0-9]+$ ]] || size_kb=0
        if [ -L "$path" ] || [ -f "$path" ]; then
            rm -f -- "$path" || continue
        elif [ -d "$path" ]; then
            rm -rf -- "$path" || continue
        else
            continue
        fi
        total_kb=$((total_kb + size_kb))
        count=$((count + 1))
        names="${names:+${names}, }${path}"
    done

    if [ "$count" -eq 0 ]; then
        info "  未发现需要清理的升级临时/残留文件"
        return 0
    fi
    local human
    if [ "$total_kb" -ge 1024 ]; then
        human="$((total_kb / 1024)) MB"
    else
        human="${total_kb} KB"
    fi
    ok "已清理升级临时/残留文件 ${count} 项，释放约 ${human}: ${names}"
}

# ── Upgrade ────────────────────────────────────────────────
upgrade_wait() {
    echo
    step "升级 wait-monitor"
    echo

    if ! is_installed; then
        err "wait-monitor 未安装，请先安装"
        return 1
    fi
    if ! check_systemd; then
        err "未检测到 systemd"
        return 1
    fi
    if [ -L "$BINARY_DIR" ] || [ -L "$BINARY_PATH" ]; then
        err "检测到二进制路径为符号链接，拒绝升级: ${BINARY_PATH}"
        return 1
    fi

    local backup_source=""
    local migrating_legacy=0
    if [ -f "$BINARY_PATH" ] && [ ! -L "$BINARY_PATH" ]; then
        backup_source="$BINARY_PATH"
    elif [ -f "$LEGACY_BINARY_PATH" ] && [ ! -L "$LEGACY_BINARY_PATH" ]; then
        backup_source="$LEGACY_BINARY_PATH"
        migrating_legacy=1
    else
        err "未找到可升级的常规二进制文件"
        return 1
    fi

    local current_port current_working_directory configured_user configured_group
    current_port="$(current_service_port)"
    current_working_directory="$(current_service_working_directory)"
    configured_user="$(current_service_user)"
    configured_group="$(current_service_group)"
    if [ -z "$current_port" ]; then
        current_port="$DEFAULT_PORT"
    fi
    if [ -z "$current_working_directory" ]; then
        current_working_directory="$DATA_DIR"
    fi
    if [ -n "$configured_user" ] && [ "$configured_user" != "root" ]; then
        ensure_service_account || warn "未能确认专用服务账号存在，将保留当前服务文件配置"
        RUNTIME_USER="$configured_user"
        if [ -n "$configured_group" ]; then
            RUNTIME_GROUP="$configured_group"
        else
            RUNTIME_GROUP="$(id -gn "$RUNTIME_USER" 2>/dev/null || printf '%s' "$RUNTIME_USER")"
        fi
    else
        RUNTIME_USER="root"
        RUNTIME_GROUP="root"
    fi

    local arch file_name download_url stage_dir
    arch="$(detect_arch)"
    file_name="wait-linux-${arch}"
    download_url=""

    local installed_version="" latest_version="" latest_display="" compare
    installed_version="$(read_installed_wait_version "$backup_source" "$current_port" || true)"
    if [ -n "$installed_version" ]; then
        installed_version="${installed_version#v}"
        ok "当前已安装版本: v${installed_version}"
    else
        warn "无法读取当前已安装版本（二进制不支持 version 子命令且本地 /api/version 不可用）"
    fi

    step "检查最新版本..."
    if ! latest_version="$(read_latest_release_version)"; then
        warn "检查最新版本失败：无法访问发布源（请检查网络连接、代理设置或 GitHub 限流）"
        warn "发布源: ${RELEASE_REPO_URL}/latest"
        if ! prompt_yes_no "无法确认最新版本，是否仍要下载并升级？" "N"; then
            info "已取消升级（未下载任何文件）"
            return 1
        fi
        warn "将继续下载最新版本，下载后仍会执行签名与 SHA256 校验"
    else
        latest_version="${latest_version#v}"
        latest_display="v${latest_version}"
        if [ -z "$installed_version" ]; then
            if ! prompt_yes_no "无法比较当前版本与最新版本 (${latest_display})，是否仍要下载并升级？" "N"; then
                info "已取消升级（未下载任何文件）"
                return 1
            fi
        else
            local current_display="v${installed_version}"
            if ! compare="$(semver_compare "$latest_version" "$installed_version")"; then
                err "版本号格式无效，无法比较版本: 当前 ${current_display}，远程 ${latest_display}"
                return 1
            fi
            case "$compare" in
                0)
                    ok "当前已是最新版本 (${current_display})"
                    return 0
                    ;;
                -1)
                    err "检测到远程版本 (${latest_display}) 低于当前已安装版本 (${current_display})，禁止降级"
                    return 1
                    ;;
                1)
                    info "发现新版本: 当前版本 ${current_display} → 新版本 ${latest_display}"
                    ;;
            esac
        fi
        # 固定下载到刚刚检查过的 tag，避免 latest 在校验后漂移。
        RELEASE_VERSION="${latest_display}"
        download_url="$(build_download_url "$file_name")"
    fi

    if [ -z "$download_url" ]; then
        download_url="$(build_download_url "$file_name")"
    fi
    stage_dir="$(make_private_temp_dir "wait-monitor-upgrade")"
    TMP_DIRS+=("$stage_dir")

    # [S-M2] Download, verify signature/checksum, and run compatibility probe in a
    # root-only 0700 temp dir BEFORE stopping the active service.
    step "下载最新版本..."
    TMP_DOWNLOAD_PATH="${stage_dir}/${file_name}"
    if ! download_release_asset "$download_url" "$TMP_DOWNLOAD_PATH"; then
        err "下载失败，当前服务保持运行未受影响"
        return 1
    fi
    if ! verify_downloaded_release_file "$TMP_DOWNLOAD_PATH" "$file_name"; then
        err "新二进制校验失败，当前服务保持运行未受影响"
        return 1
    fi
    chmod 755 "$TMP_DOWNLOAD_PATH"
    ok "下载与校验完成"

    step "验证二进制兼容性..."
    if ! verify_binary_compatible "$TMP_DOWNLOAD_PATH"; then
        err "二进制文件不兼容，当前服务保持运行未受影响"
        return 1
    fi
    ok "二进制验证通过"

    if ! stop_service_quickly; then
        return 1
    fi

    local backup_path="${stage_dir}/wait-monitor.backup"
    local backup_hash
    backup_hash="$(copy_backup_verified "$backup_source" "$backup_path")" || {
        err "备份当前二进制失败，已中止升级"
        systemctl start "${SERVICE_NAME}.service" || true
        return 1
    }

    prepare_runtime_paths

    if ! install_binary_safe "$TMP_DOWNLOAD_PATH" "$BINARY_PATH"; then
        err "安装新二进制失败，正在恢复"
        local install_rollback_ok=1
        if [ "$migrating_legacy" -eq 0 ]; then
            restore_backup_verified "$backup_path" "$BINARY_PATH" "$backup_hash" || install_rollback_ok=0
        fi
        if [ "$install_rollback_ok" -eq 1 ]; then
            rm -rf "$stage_dir"
            TMP_DOWNLOAD_PATH=""
        else
            err "恢复备份校验失败，已保留备份文件: ${backup_path}"
            untrack_tmp_dir "$stage_dir"
            TMP_DOWNLOAD_PATH=""
        fi
        systemctl start "${SERVICE_NAME}.service" || true
        return 1
    fi
    configure_binary_runtime_privileges "$current_port"

    # 若主 unit 仍指向旧路径 /opt/wait-monitor/wait-monitor，平滑迁移至 /usr/local/bin/wait-monitor
    # 并保留管理员定制的其他参数；失败回滚时一并恢复。
    local service_file service_file_backup=""
    service_file="$(current_service_file)"
    if [ -f "$service_file" ] && [ ! -L "$service_file" ] && grep -Fq "ExecStart=${LEGACY_BINARY_PATH}" "$service_file"; then
        service_file_backup="${stage_dir}/${SERVICE_NAME}.service.backup"
        cp -p "$service_file" "$service_file_backup"
        sed "s|^ExecStart=${LEGACY_BINARY_PATH}|ExecStart=${BINARY_PATH}|" "$service_file_backup" > "${stage_dir}/${SERVICE_NAME}.service.migrated"
        install_root_file "${stage_dir}/${SERVICE_NAME}.service.migrated" "$service_file" 0644
    fi

    # 为旧版本 unit 补写在线升级钩子（ExecStartPre=+... apply-upgrade）；保留其它自定义行。
    if [ -f "$service_file" ] && [ ! -L "$service_file" ]; then
        if [ -z "$service_file_backup" ]; then
            service_file_backup="${stage_dir}/${SERVICE_NAME}.service.backup"
            cp -p "$service_file" "$service_file_backup"
        fi
        if ! ensure_self_upgrade_hook "$service_file"; then
            warn "未能写入 systemd 在线升级钩子（ExecStartPre），面板内在线升级可能不可用；请检查 ${service_file}"
        fi
    fi

    # 保留管理员维护的主 unit（bind 地址、Group、Environment、ExecStart flags 等），
    # 仅用 drop-in 增加本项目负责的安全项。失败回滚时 drop-in 也必须恢复。
    local security_dropin security_dropin_backup=""
    security_dropin="$(systemd_security_dropin_path)"
    if [ -f "$security_dropin" ] && [ ! -L "$security_dropin" ]; then
        security_dropin_backup="${stage_dir}/20-wait-security.conf.backup"
        cp -p "$security_dropin" "$security_dropin_backup"
    fi
    create_systemd_security_dropin "$current_port" "$current_working_directory"
    systemctl daemon-reload

    systemctl start "${SERVICE_NAME}.service"
    if systemctl is-active --quiet "${SERVICE_NAME}.service"; then
        ok "wait-monitor 升级成功"
        # 新 unit 启动确认无误后，清理旧路径常规二进制（严禁跟随符号链接）。
        if [ -f "$LEGACY_BINARY_PATH" ] && [ ! -L "$LEGACY_BINARY_PATH" ]; then
            rm -f "$LEGACY_BINARY_PATH"
        fi
        TMP_DOWNLOAD_PATH=""
        cleanup_upgrade_residue "$stage_dir"
    else
        err "服务升级后未能启动"
        warn "正在回滚到备份版本..."
        local rollback_ok=1
        if [ "$migrating_legacy" -eq 1 ]; then
            rm -f "$BINARY_PATH"
            restore_backup_verified "$backup_path" "$LEGACY_BINARY_PATH" "$backup_hash" || rollback_ok=0
        else
            restore_backup_verified "$backup_path" "$BINARY_PATH" "$backup_hash" || rollback_ok=0
        fi
        if [ -n "$service_file_backup" ] && [ -f "$service_file_backup" ]; then
            install_root_file "$service_file_backup" "$service_file" 0644
        fi
        if [ -n "$security_dropin_backup" ] && [ -f "$security_dropin_backup" ]; then
            install_root_file "$security_dropin_backup" "$security_dropin" 0644
        else
            rm -f "$security_dropin"
        fi
        systemctl daemon-reload
        configure_binary_runtime_privileges "$current_port" || true
        systemctl start "${SERVICE_NAME}.service" || true
        if [ "$rollback_ok" -eq 1 ]; then
            ok "已回滚到备份版本，原服务已恢复"
            rm -rf "$stage_dir"
            TMP_DOWNLOAD_PATH=""
        else
            err "恢复备份失败，已保留备份文件: ${backup_path}"
            untrack_tmp_dir "$stage_dir"
            TMP_DOWNLOAD_PATH=""
        fi
        return 1
    fi
}

# ── Reset admin password ───────────────────────────────────
rp_validate_username() {
    local name="$1"
    [ -n "$name" ] || return 1
    [ "${#name}" -le 64 ] || return 1
    [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._@-]*$ ]]
}

rp_read_hidden_password() {
    local prompt_text="$1" out_var="$2" value=""
    printf '  %b%s%b: ' "$CYAN" "$prompt_text" "$NC"
    if ! IFS= read -r -s value; then
        printf '\n'
        return 1
    fi
    printf '\n'
    printf -v "$out_var" '%s' "$value"
}

# 隐藏输入 + 二次确认；密码只保存在 shell 变量中，不进入命令行参数或历史。
rp_prompt_new_password() {
    local out_var="$1" first="" confirm=""
    for _ in 1 2 3; do
        if ! rp_read_hidden_password "请输入新密码（至少 8 位，输入时不回显）" first; then
            err "无法读取密码输入（需要交互式终端，或通过 stdin 提供密码）"
            return 1
        fi
        if [ -z "$first" ]; then
            err "密码不能为空"
            continue
        fi
        if [ "${#first}" -lt 8 ]; then
            err "密码长度至少 8 位"
            continue
        fi
        if ! rp_read_hidden_password "请再次输入新密码以确认" confirm; then
            err "无法读取密码确认输入"
            return 1
        fi
        if [ "$first" != "$confirm" ]; then
            err "两次输入的密码不一致，请重试"
            continue
        fi
        printf -v "$out_var" '%s' "$first"
        return 0
    done
    err "密码输入失败次数过多，已取消"
    return 1
}

# reset_admin_password [用户名]：以服务运行用户身份、在 DATA_DIR 下调用
# wait-monitor chpasswd --user <user> --password-stdin（密码经 stdin 传递）。
reset_admin_password() {
    local username="${1:-admin}"
    local binary_path="" service_user="" password="" output="" status=0
    local output_line chpasswd_hint
    echo
    step "重置管理员密码"
    echo
    if ! rp_validate_username "$username"; then
        err "用户名格式无效: ${username}"
        info "  用户名只能包含字母、数字、点、下划线、@ 和连字符，且不能以连字符开头"
        return 2
    fi
    if [ -x "$BINARY_PATH" ]; then
        binary_path="$BINARY_PATH"
    elif [ -x "$LEGACY_BINARY_PATH" ]; then
        binary_path="$LEGACY_BINARY_PATH"
    else
        err "未检测到 wait-monitor 可执行文件，请先安装"
        return 1
    fi
    if [ ! -f "${SERVICE_DATA_DIR}/wait.db" ]; then
        err "未找到数据库文件 ${SERVICE_DATA_DIR}/wait.db"
        info "  请确认 wait-monitor 已安装并至少启动过一次（WorkingDirectory 为 ${DATA_DIR}）"
        return 1
    fi

    service_user="$(current_service_user 2>/dev/null || true)"
    [ -n "$service_user" ] || service_user="root"
    if [ "$service_user" != "root" ] && ! id -u "$service_user" >/dev/null 2>&1; then
        warn "服务用户 ${service_user} 不存在，将以 root 身份执行重置"
        service_user="root"
    fi

    if ! rp_prompt_new_password password; then
        return 1
    fi

    # 密码经管道传入 stdin；不会出现在进程命令行参数中。
    if [ "$service_user" != "root" ] && command -v runuser >/dev/null 2>&1; then
        output="$(printf '%s\n' "$password" | (cd "$DATA_DIR" && runuser -u "$service_user" -- "$binary_path" chpasswd --user "$username" --password-stdin) 2>&1)" || status=$?
    elif [ "$service_user" != "root" ] && command -v su >/dev/null 2>&1; then
        # shellcheck disable=SC2016
        output="$(printf '%s\n' "$password" | (cd "$DATA_DIR" && su -s /bin/sh "$service_user" -c 'cd "$1" && exec "$2" chpasswd --user "$3" --password-stdin' _ "$DATA_DIR" "$binary_path" "$username") 2>&1)" || status=$?
    else
        if [ "$service_user" != "root" ]; then
            warn "缺少 runuser/su，无法切换到服务用户 ${service_user}，将以 root 身份执行重置"
        fi
        output="$(printf '%s\n' "$password" | (cd "$DATA_DIR" && "$binary_path" chpasswd --user "$username" --password-stdin) 2>&1)" || status=$?
    fi
    unset password

    if [ "$status" -ne 0 ]; then
        err "重置管理员密码失败（wait-monitor chpasswd 退出码 ${status}）"
        if [ -n "$output" ]; then
            while IFS= read -r output_line; do
                [ -n "$output_line" ] && info "  ${output_line}"
            done <<EOF
${output}
EOF
        fi
        case "$output" in
            *"not found"*|*"不存在"*) info "  原因：用户 ${username} 不存在（默认管理员用户名通常是 admin，可尝试 --reset-password admin）" ;;
            *"database file does not exist"*) info "  原因：数据库文件不存在（${SERVICE_DATA_DIR}/wait.db）" ;;
            *"permission denied"*|*"read-only"*|*"unable to open database"*) info "  原因：权限不足，请确认服务用户 ${service_user} 对 ${SERVICE_DATA_DIR} 有读写权限" ;;
        esac
        if command -v runuser >/dev/null 2>&1; then
            chpasswd_hint="${ROOT_CMD_PREFIX}runuser -u ${service_user} -- ${binary_path} chpasswd --user ${username} --password-stdin"
        else
            # shellcheck disable=SC2016
            chpasswd_hint="${ROOT_CMD_PREFIX}su -s /bin/sh ${service_user} -c 'cd \"\$1\" && exec \"\$2\" chpasswd --user \"\$3\" --password-stdin' _ ${DATA_DIR} ${binary_path} ${username}"
        fi
        info "  可手动排查: cd ${DATA_DIR} && ${chpasswd_hint}"
        return 1
    fi

    ok "管理员 ${username} 的密码已重置"
    info "  请使用新密码登录；该用户已有的登录会话已失效，需要重新登录"
    echo
    return 0
}

# ── Uninstall ──────────────────────────────────────────────
# 交互询问或按 CLI 选项决定是否删除数据目录（--yes 不隐含删除数据）。
uninstall_should_purge_data() {
    case "$PURGE_DATA" in
        yes) return 0 ;;
        no) return 1 ;;
        ask)
            if [ "$NON_INTERACTIVE" = "1" ]; then
                return 1
            fi
            prompt_yes_no "是否同时删除数据目录 ${SERVICE_DATA_DIR}（数据库、凭证等，删除后不可恢复）？" N "$RED"
            return $?
            ;;
    esac
    return 1
}

uninstall_purge_data_dir() {
    case "$SERVICE_DATA_DIR" in
        ""|"/"|"$DATA_DIR"|"${DATA_DIR}/")
            err "拒绝删除异常数据目录路径: ${SERVICE_DATA_DIR}"
            return 1
            ;;
    esac
    if [ -L "$SERVICE_DATA_DIR" ]; then
        err "数据目录 ${SERVICE_DATA_DIR} 是符号链接，拒绝删除"
        return 1
    fi
    if [ -e "$SERVICE_DATA_DIR" ]; then
        if ! rm -rf "$SERVICE_DATA_DIR"; then
            err "删除数据目录失败: ${SERVICE_DATA_DIR}"
            return 1
        fi
    fi
    rmdir "$DATA_DIR" 2>/dev/null || true
    return 0
}

uninstall_wait() {
    echo
    step "卸载 wait-monitor"
    echo

    local data_dir_present=0 purge_data=0
    if [ -e "$SERVICE_DATA_DIR" ] || [ -L "$SERVICE_DATA_DIR" ]; then
        data_dir_present=1
    fi

    if ! is_installed; then
        warn "wait-monitor 未安装"
        if [ "$data_dir_present" = "1" ]; then
            if uninstall_should_purge_data; then
                if ! uninstall_purge_data_dir; then
                    return 1
                fi
                ok "数据目录已删除: ${SERVICE_DATA_DIR}"
            else
                info "  数据目录保留在 ${CYAN}${SERVICE_DATA_DIR}${NC}"
                info "    如需彻底清除: ${CYAN}${ROOT_CMD_PREFIX}bash install-wait.sh --uninstall --yes --purge-data${NC}"
            fi
        fi
        echo
        rp_cleanup_on_uninstall
        return 0
    fi

    if ! prompt_yes_no "确认删除 wait-monitor？" Y "$RED"; then
        info "  已取消"
        echo
        return 0
    fi

    if [ "$data_dir_present" = "1" ] && uninstall_should_purge_data; then
        purge_data=1
    fi

    if check_systemd; then
        systemctl stop "${SERVICE_NAME}.service" >/dev/null 2>&1 || true
        systemctl disable "${SERVICE_NAME}.service" >/dev/null 2>&1 || true
        rm -f "$(current_service_file)"
        rm -f "$(systemd_security_dropin_path)"
        rmdir "${SYSTEMD_UNIT_DIR}/${SERVICE_NAME}.service.d" 2>/dev/null || true
        systemctl daemon-reload
        ok "systemd 服务已移除"
    fi

    if [ -f "$BINARY_PATH" ] && [ ! -L "$BINARY_PATH" ]; then
        rm -f "$BINARY_PATH"
    fi
    if [ -f "$LEGACY_BINARY_PATH" ] && [ ! -L "$LEGACY_BINARY_PATH" ]; then
        rm -f "$LEGACY_BINARY_PATH"
    fi
    ok "二进制文件已删除"

    if [ "$purge_data" = "1" ]; then
        if ! uninstall_purge_data_dir; then
            rp_cleanup_on_uninstall
            return 1
        fi
        ok "数据目录已删除: ${SERVICE_DATA_DIR}"
    else
        rmdir "$DATA_DIR" 2>/dev/null || true
    fi

    rp_cleanup_on_uninstall

    echo
    ok "wait-monitor 卸载完成"
    if [ "$purge_data" = "1" ]; then
        info "  已删除: systemd 服务、二进制文件、数据目录 ${CYAN}${SERVICE_DATA_DIR}${NC}（数据库、凭证等）"
    else
        info "  已删除: systemd 服务、二进制文件"
        if [ "$data_dir_present" = "1" ]; then
            info "  已保留: 数据目录 ${CYAN}${SERVICE_DATA_DIR}${NC}（数据库、凭证；重新安装会沿用原账户，初始密码不会重新生成）"
            info "    如需彻底清除: ${CYAN}${ROOT_CMD_PREFIX}bash install-wait.sh --uninstall --yes --purge-data${NC}"
        else
            info "  未发现数据目录 ${SERVICE_DATA_DIR}"
        fi
    fi
    echo
}

# ── Status / Logs / Restart / Stop ─────────────────────────
show_status() {
    if ! is_installed; then err "wait-monitor 未安装"; return; fi
    if ! check_systemd; then err "未检测到 systemd"; return; fi
    step "wait-monitor 服务状态:"
    echo
    systemctl status "${SERVICE_NAME}.service" --no-pager -l || true
}

show_logs() {
    if ! is_installed; then err "wait-monitor 未安装"; return; fi
    if ! check_systemd; then err "未检测到 systemd"; return; fi
    step "查看 wait-monitor 服务日志:"
    echo
    journalctl -u "${SERVICE_NAME}" -f --no-pager
}

restart_service() {
    if ! is_installed; then err "wait-monitor 未安装"; return; fi
    if ! check_systemd; then err "未检测到 systemd"; return; fi
    step "重启 wait-monitor 服务..."
    systemctl restart "${SERVICE_NAME}.service"
    if systemctl is-active --quiet "${SERVICE_NAME}.service"; then
        ok "服务已重启"
    else
        err "重启失败"
    fi
}

stop_service() {
    if ! is_installed; then err "wait-monitor 未安装"; return; fi
    if ! check_systemd; then err "未检测到 systemd"; return; fi
    step "停止 wait-monitor 服务..."
    systemctl stop "${SERVICE_NAME}.service"
    ok "服务已停止"
}

# ── Uninstall agent ────────────────────────────────────────
# Agent 卸载唯一入口是 canonical 的 install-agent.sh --uninstall（无痕卸载：systemd
# unit、安装目录整体、状态/配置目录、系统用户 wait-agent，并 rotate journald 日志）。
# 本脚本不维护第二份卸载实现。
#
# 安全边界（P0-2 / [S-H2]）：严禁直接执行 /opt/wait/install-agent.sh 等位于非特权
# wait-agent 可写目录中的未验签脚本（否则被攻陷的 wait-agent 可提权为 root）。
#   - 默认路径：下载 install-agent.sh 与 install-agent.sh.sig 到 0700 临时目录，
#     使用内置 RELEASE_PUBKEY_PEM 完成 ECDSA P-256 验签后再以 root 执行。
#   - 显式覆盖 WAIT_AGENT_INSTALLER：强制校验目标为 root(uid=0) 所有、非符号链接、
#     非组/全局可写的常规文件，先复制到私密 root 0700 临时目录并仅对私有副本完成
#     ECDSA 验签与执行，消除验签与执行之间的 TOCTOU 窗口。
# review-2026-10-05 / P0-2 / [S-H2]

VERIFIED_AGENT_INSTALLER=""

file_uid() {
    stat -c '%u' "$1" 2>/dev/null || stat -f '%u' "$1" 2>/dev/null
}

file_perm_octal() {
    stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null
}

verify_local_agent_installer() {
    local installer="$1"
    local owner_uid perm tmp_dir tmp_installer tmp_sig

    VERIFIED_AGENT_INSTALLER=""
    if [ -L "$installer" ] || [ ! -f "$installer" ]; then
        err "拒绝执行：WAIT_AGENT_INSTALLER 必须是常规非符号链接文件: $installer"
        return 1
    fi
    owner_uid="$(file_uid "$installer" || true)"
    if [ "$owner_uid" != "0" ]; then
        err "拒绝执行：WAIT_AGENT_INSTALLER 必须由 root (uid 0) 所有（当前 uid=${owner_uid:-unknown}）: $installer"
        return 1
    fi
    perm="$(file_perm_octal "$installer" || true)"
    if [[ ! "$perm" =~ ^[0-7]{3,4}$ ]] || (( (8#${perm} & 022) != 0 )); then
        err "拒绝执行：WAIT_AGENT_INSTALLER 不得对组或其他用户可写（当前权限=${perm:-unknown}）: $installer"
        return 1
    fi
    if [ -L "${installer}.sig" ] || [ ! -f "${installer}.sig" ]; then
        err "缺少有效签名文件: ${installer}.sig"
        return 1
    fi

    # [S-H2] Copy candidate script and .sig into a private 0700 directory BEFORE
    # verifying signature, and execute ONLY the verified private copy.
    tmp_dir="$(make_private_temp_dir "wait-agent-local")"
    TMP_DIRS+=("$tmp_dir")
    tmp_installer="${tmp_dir}/install-agent.sh"
    tmp_sig="${tmp_dir}/install-agent.sh.sig"
    cp -P "$installer" "$tmp_installer"
    cp -P "${installer}.sig" "$tmp_sig"
    chmod 600 "$tmp_installer" "$tmp_sig"

    if ! verify_file_with_local_signature "$tmp_installer" "$tmp_sig" "$installer"; then
        rm -rf "$tmp_dir"
        err "拒绝执行未通过 ECDSA 签名校验的本地卸载脚本: $installer"
        return 1
    fi
    VERIFIED_AGENT_INSTALLER="$tmp_installer"
}

download_verified_agent_installer() {
    local tmp_dir tmp_installer tmp_sig
    local installer_url sig_url

    VERIFIED_AGENT_INSTALLER=""
    tmp_dir="$(make_private_temp_dir "wait-agent-uninstall")"
    TMP_DIRS+=("$tmp_dir")

    tmp_installer="${tmp_dir}/install-agent.sh"
    tmp_sig="${tmp_dir}/install-agent.sh.sig"
    installer_url="$(build_download_url "install-agent.sh")"
    sig_url="$(build_download_url "install-agent.sh.sig")"

    step "下载并验证 canonical 卸载脚本 (install-agent.sh)..."
    if ! download_release_asset "$installer_url" "$tmp_installer" 1048576; then
        err "无法下载 install-agent.sh"
        return 1
    fi
    if ! download_release_asset "$sig_url" "$tmp_sig" 65536; then
        err "无法下载 install-agent.sh.sig"
        return 1
    fi
    if ! verify_file_with_local_signature "$tmp_installer" "$tmp_sig" "install-agent.sh"; then
        return 1
    fi
    VERIFIED_AGENT_INSTALLER="$tmp_installer"
}

show_manual_agent_uninstall_instructions() {
    local installer_url sig_url pubkey_url
    installer_url="$(build_download_url "install-agent.sh")"
    sig_url="$(build_download_url "install-agent.sh.sig")"
    pubkey_url="$(build_download_url "RELEASE_PUBKEY.pem")"
    warn "自动下载或验签 canonical 卸载脚本失败"
    info "  请手动下载并先校验公钥指纹，再完成 ECDSA 签名校验后执行无痕卸载："
    info "    ${CYAN}curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fL -o install-agent.sh \\${NC}"
    info "        ${CYAN}${installer_url}${NC}"
    info "    ${CYAN}curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fL -o install-agent.sh.sig \\${NC}"
    info "        ${CYAN}${sig_url}${NC}"
    info "    ${CYAN}curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fL -o RELEASE_PUBKEY.pem \\${NC}"
    info "        ${CYAN}${pubkey_url}${NC}"
    info "    ${CYAN}test \"\$(openssl pkey -pubin -in RELEASE_PUBKEY.pem -outform DER | sha256sum | awk '{print \$1}')\" = \"${RELEASE_PUBKEY_DER_SHA256}\"${NC}"
    info "    ${CYAN}openssl dgst -sha256 -verify RELEASE_PUBKEY.pem -signature install-agent.sh.sig install-agent.sh${NC}"
    info "    ${CYAN}${ROOT_CMD_PREFIX}bash install-agent.sh --uninstall${NC}"
    info "  安装时用过自定义参数的，卸载须保持一致：${CYAN}--install-dir <DIR> --install-service-name <NAME>${NC}"
    echo
}

uninstall_agent() {
    echo
    step "卸载 wait-agent（无痕卸载：删除服务/用户/数据/日志）"
    echo

    if [ -n "${WAIT_AGENT_INSTALLER:-}" ]; then
        local installer="$WAIT_AGENT_INSTALLER"
        if ! verify_local_agent_installer "$installer"; then
            return 1
        fi
        local verified_installer="$VERIFIED_AGENT_INSTALLER"
        step "使用已验签的本地 canonical 卸载副本: $installer"
        bash "$verified_installer" --uninstall
        return
    fi

    install_dependencies
    if ! download_verified_agent_installer; then
        show_manual_agent_uninstall_instructions
        return 1
    fi
    local tmp_installer="$VERIFIED_AGENT_INSTALLER"
    step "使用已验签的 canonical 卸载入口执行卸载..."
    bash "$tmp_installer" --uninstall
}

# ── Reverse proxy (optional) ───────────────────────────────
# 可选功能：默认安装流程完全不触碰这里；只有用户显式进入「反向代理管理」菜单
# 或传入 --reverse-proxy / --remove-reverse-proxy / --reverse-proxy-status 时才执行。
#
# 安全边界：
#   - 只创建/覆盖/删除带 RP_MARKER 的本脚本文件，绝不动其他站点配置；
#   - 主 Caddyfile 仅在用户确认后追加一对「注释 + import」行，清除时精确移除这一对；
#   - 写入后先 caddy validate / nginx -t，通过才 reload；校验或 reload 失败自动回滚；
#   - 域名/邮箱/端口严格校验，外部命令参数一律加引号，全程不使用 eval；
#   - 只监听 127.0.0.1、恢复 0.0.0.0、安装 Caddy、运行 certbot 都需要用户明确同意。

# ── Reverse proxy: input validation ────────────────────────
rp_validate_domain() {
    local domain="$1" re
    if [ "${#domain}" -gt 253 ]; then
        return 1
    fi
    # 标签 1-63 字符、仅字母数字与连字符、首尾不能是连字符；顶级域至少两个字母。
    # 这个白名单同时排除了空格、引号、$、;、反引号等一切 shell 元字符。
    re='^([A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}$'
    [[ "$domain" =~ $re ]]
}

rp_validate_email() {
    local email="$1" re
    if [ "${#email}" -gt 254 ]; then
        return 1
    fi
    re='^[A-Za-z0-9_%+-]+(\.[A-Za-z0-9_%+-]+)*@[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*\.[A-Za-z]{2,63}$'
    [[ "$email" =~ $re ]]
}

rp_validate_port() {
    local port="$1"
    [[ "$port" =~ ^[0-9]{1,5}$ ]] || return 1
    (( 10#$port >= 1 && 10#$port <= 65535 ))
}

# ── Reverse proxy: paths & state ───────────────────────────
nginx_use_sites_layout() {
    [ -d "${NGINX_CONF_DIR}/sites-available" ] && [ -d "${NGINX_CONF_DIR}/sites-enabled" ]
}

nginx_conf_path() {
    if nginx_use_sites_layout; then
        printf '%s\n' "${NGINX_CONF_DIR}/sites-available/wait-monitor.conf"
    else
        printf '%s\n' "${NGINX_CONF_DIR}/conf.d/wait-monitor.conf"
    fi
}

nginx_enable_link_path() {
    printf '%s\n' "${NGINX_CONF_DIR}/sites-enabled/wait-monitor.conf"
}

caddy_main_path() {
    printf '%s\n' "${CADDY_CONF_DIR}/Caddyfile"
}

caddy_fragment_path() {
    printf '%s\n' "${CADDY_CONF_DIR}/conf.d/wait-monitor.caddy"
}

# 只有带本脚本标记的常规文件才算「本脚本管理的文件」
rp_is_managed_file() {
    local path="$1"
    [ -f "$path" ] && [ ! -L "$path" ] && grep -Fq -- "$RP_MARKER" "$path"
}

rp_has_managed_nginx() {
    local path
    for path in "${NGINX_CONF_DIR}/conf.d/wait-monitor.conf" \
                "${NGINX_CONF_DIR}/sites-available/wait-monitor.conf"; do
        if rp_is_managed_file "$path"; then
            return 0
        fi
    done
    return 1
}

rp_has_managed_caddy() {
    rp_is_managed_file "$(caddy_fragment_path)"
}

rp_has_managed_config() {
    if [ -f "$RP_STATE_FILE" ]; then
        return 0
    fi
    if rp_has_managed_nginx; then
        return 0
    fi
    if rp_has_managed_caddy; then
        return 0
    fi
    return 1
}

# 状态文件只按固定键名逐行读取，不 source、不 eval。
rp_state_get() {
    local key="$1"
    if [ ! -f "$RP_STATE_FILE" ]; then
        return 0
    fi
    sed -n "s/^${key}=//p" "$RP_STATE_FILE" | head -n 1
}

# rp_write_state <type> <conf_path> <caddy_main_change> <caddy_installed>
rp_write_state() {
    local type="$1" conf_path="$2" main_change="$3" caddy_installed="$4"
    local old_umask
    mkdir -p "$RP_STATE_DIR" || return 1
    chmod 0755 "$RP_STATE_DIR" || return 1
    old_umask="$(umask)"
    umask 022
    {
        printf '# Managed by install-wait.sh (wait-monitor reverse proxy state). DO NOT EDIT.\n'
        printf 'RP_TYPE=%s\n' "$type"
        printf 'RP_DOMAIN=%s\n' "$RP_DOMAIN"
        printf 'RP_PORT=%s\n' "$RP_PORT"
        printf 'RP_EMAIL=%s\n' "$RP_EMAIL"
        printf 'RP_CONF_PATH=%s\n' "$conf_path"
        printf 'RP_CADDY_MAIN_CHANGED=%s\n' "$main_change"
        printf 'RP_CADDY_INSTALLED=%s\n' "$caddy_installed"
    } > "$RP_STATE_FILE"
    umask "$old_umask"
}

# ── Reverse proxy: listen address helpers ──────────────────
rp_current_listen_address() {
    local service_file
    service_file="$(current_service_file)"
    if [ ! -f "$service_file" ]; then
        return 0
    fi
    awk '
        /^ExecStart=/ {
            for (i = 1; i <= NF; i++) {
                if ($i == "-l" && (i + 1) <= NF) {
                    address = $(i + 1)
                    sub(/:[0-9]+$/, "", address)
                    print address
                }
            }
        }
    ' "$service_file" | head -n 1
}

rp_default_upstream_port() {
    local port
    port="$(current_service_port)"
    if [ -z "$port" ]; then
        port="$DEFAULT_PORT"
    fi
    printf '%s' "$port"
}

# 反代回源地址：监听 0.0.0.0/:: 时回源 127.0.0.1；监听具体地址时回源该地址。
rp_upstream_host() {
    local addr
    addr="$(rp_current_listen_address)"
    case "$addr" in
        ""|0.0.0.0|::|"[::]"|localhost) printf '127.0.0.1' ;;
        ::1|"[::1]") printf '[::1]' ;;
        *)
            if [[ "$addr" =~ ^[A-Za-z0-9._:-]+$ ]]; then
                printf '%s' "$addr"
            else
                printf '127.0.0.1'
            fi
            ;;
    esac
}

rp_upstream_address() {
    printf '%s:%s' "$(rp_upstream_host)" "$RP_PORT"
}

rp_has_ipv6() {
    [ -d /proc/net/if_inet6 ]
}

# rp_set_listen_address <0.0.0.0|127.0.0.1>
# 只改 ExecStart 里 -l 参数的主机部分，端口与其余参数保持不变，
# 因此不需要动 AmbientCapabilities / CapabilityBoundingSet 逻辑。
rp_set_listen_address() {
    local addr="$1" service_file current work_dir new_file backup_file
    case "$addr" in
        0.0.0.0|127.0.0.1) ;;
        *) err "不支持的监听地址: ${addr}"; return 1 ;;
    esac
    service_file="$(current_service_file)"
    if [ ! -f "$service_file" ] || [ -L "$service_file" ]; then
        warn "未找到常规 systemd unit ${service_file}，无法修改监听地址"
        return 1
    fi
    if ! check_systemd; then
        warn "未检测到 systemd，无法修改监听地址"
        return 1
    fi
    current="$(rp_current_listen_address)"
    if [ -z "$current" ]; then
        warn "${service_file} 的 ExecStart 中没有 -l 监听参数，无法修改监听地址"
        return 1
    fi
    if [ "$current" = "$addr" ]; then
        ok "wait-monitor 已监听 ${addr}"
        return 0
    fi
    case "$current" in
        0.0.0.0|127.0.0.1|::|::1|"[::]"|"[::1]"|localhost) ;;
        *) err "当前监听地址 ${current} 非常规，拒绝修改"; return 1 ;;
    esac

    work_dir="$(make_private_temp_dir "wait-rp-listen")"
    TMP_DIRS+=("$work_dir")
    new_file="${work_dir}/service.new"
    backup_file="${work_dir}/service.backup"
    cp -p "$service_file" "$backup_file"
    awk -v addr="$addr" '
        /^ExecStart=/ {
            for (i = 1; i <= NF; i++) {
                if ($i == "-l" && (i + 1) <= NF) {
                    n = split($(i + 1), parts, ":")
                    $(i + 1) = addr ":" parts[n]
                }
            }
        }
        { print }
    ' "$service_file" > "$new_file"

    if ! install_root_file "$new_file" "$service_file" 0644; then
        err "写入 ${service_file} 失败"
        return 1
    fi
    if ! systemctl daemon-reload; then
        err "systemctl daemon-reload 失败，正在恢复原 unit"
        cat "$backup_file" > "$service_file"
        return 1
    fi
    if ! systemctl is-active --quiet "${SERVICE_NAME}.service"; then
        warn "wait-monitor 当前未运行，监听地址将在下次启动时生效"
        return 0
    fi
    if ! systemctl restart "${SERVICE_NAME}.service" \
        || ! systemctl is-active --quiet "${SERVICE_NAME}.service"; then
        err "修改监听地址后服务未能正常运行，正在恢复原 unit"
        cat "$backup_file" > "$service_file"
        systemctl daemon-reload || true
        systemctl restart "${SERVICE_NAME}.service" || true
        return 1
    fi
    ok "wait-monitor 已改为监听 ${addr}"
}

# rp_maybe_bind_localhost <ask|yes|no>
rp_maybe_bind_localhost() {
    local decision="$1" addr
    addr="$(rp_current_listen_address)"
    case "$addr" in
        127.0.0.1|::1|"[::1]"|localhost)
            ok "wait-monitor 已只监听本地回环 ${addr}"
            return 0
            ;;
        "") warn "未在 systemd unit 中读到监听地址，跳过监听地址修改"; return 0 ;;
    esac
    case "$decision" in
        yes) ;;
        no)
            info "保持当前监听地址 ${addr}（公网仍可绕过反代直接访问端口）"
            return 0
            ;;
        *)
            if [ "$NON_INTERACTIVE" = "1" ]; then
                info "未指定 --bind-localhost，保持当前监听地址 ${addr}（公网仍可绕过反代直接访问端口）"
                return 0
            fi
            if ! prompt_yes_no "是否让 wait-monitor 只监听 127.0.0.1:${RP_PORT}（避免公网绕过反代直接访问端口）？" Y; then
                info "保持当前监听地址 ${addr}"
                return 0
            fi
            ;;
    esac
    warn "直连 http://IP:${RP_PORT} 的 Agent 需改为通过反代域名连接，否则会失联"
    rp_set_listen_address 127.0.0.1
}

rp_maybe_restore_public_port() {
    local addr
    addr="$(rp_current_listen_address)"
    case "$addr" in
        127.0.0.1|::1|"[::1]"|localhost) ;;
        *) return 0 ;;
    esac
    case "$RP_RESTORE_PUBLIC_PORT" in
        yes) ;;
        no)
            info "保持 wait-monitor 仅监听 ${addr}"
            return 0
            ;;
        *)
            if [ "$NON_INTERACTIVE" = "1" ]; then
                info "未指定 --restore-public-port，保持 wait-monitor 仅监听 ${addr}"
                return 0
            fi
            if ! prompt_yes_no "是否将 wait-monitor 恢复为监听 0.0.0.0（可直连端口访问）？" N; then
                info "保持 wait-monitor 仅监听 ${addr}"
                return 0
            fi
            ;;
    esac
    rp_set_listen_address 0.0.0.0
}

# ── Reverse proxy: preflight checks ────────────────────────
# 80/443 已被非 nginx/caddy 进程占用时明确报错，不硬覆盖。
rp_check_port_conflicts() {
    local type="$1" output="" parsed="" port proc
    if command -v ss >/dev/null 2>&1; then
        output="$(ss -ltnpH 2>/dev/null || true)"
    elif command -v netstat >/dev/null 2>&1; then
        output="$(netstat -ltnp 2>/dev/null || true)"
    else
        warn "未找到 ss/netstat，无法检测 80/443 端口占用；如端口冲突，reload 时会失败并自动回滚"
        return 0
    fi
    if [ -z "$output" ]; then
        return 0
    fi
    # ss -ltnpH 与 netstat -ltnp 的第 4 列都是本地地址，端口取最后一个冒号之后。
    parsed="$(printf '%s\n' "$output" | awk '
        {
            n = split($4, addr, ":")
            port = addr[n]
            if (port != "80" && port != "443") next
            proc = ""
            if (match($0, /users:\(\("[^"]+"/)) {
                s = substr($0, RSTART, RLENGTH)
                sub(/^users:\(\("/, "", s)
                sub(/"$/, "", s)
                proc = s
            } else if ($NF ~ /^[0-9]+\/[A-Za-z0-9_.-]+$/) {
                proc = $NF
                sub(/^[0-9]+\//, "", proc)
            }
            print port "\t" proc
        }
    ')" || return 1
    while IFS=$'\t' read -r port proc; do
        if [ "$port" != "80" ] && [ "$port" != "443" ]; then
            continue
        fi
        if [ -z "$proc" ]; then
            warn "端口 ${port} 已被占用，但无法识别占用进程"
            continue
        fi
        if [ "$proc" != "$type" ]; then
            err "端口 ${port} 已被其他服务占用（进程: ${proc}），无法配置 ${type} 反向代理"
            info "  请先停止该服务，或改用另一种反向代理"
            return 1
        fi
    done <<< "$parsed"
}

# rp_check_domain_conflict <type> <domain> <exclude_path>
# 域名已被其他站点（server_name / 站点地址）占用时明确报错，不抢别人的域名。
rp_check_domain_conflict() {
    local type="$1" domain="$2" exclude="$3"
    local path main_path conf_d result kind file
    local -a files=()
    if [ "$type" = "nginx" ]; then
        if [ -d "$NGINX_CONF_DIR" ]; then
            while IFS= read -r path; do
                if [ "$path" != "$exclude" ]; then
                    files+=("$path")
                fi
            done < <(find "$NGINX_CONF_DIR" -maxdepth 2 \( -type f -o -type l \) 2>/dev/null)
        fi
    else
        main_path="$(caddy_main_path)"
        conf_d="$(dirname "$(caddy_fragment_path)")"
        if [ -f "$main_path" ] && [ "$main_path" != "$exclude" ]; then
            files+=("$main_path")
        fi
        if [ -d "$conf_d" ]; then
            for path in "$conf_d"/*; do
                if [ ! -f "$path" ] && [ ! -L "$path" ]; then
                    continue
                fi
                if [ "$path" != "$exclude" ]; then
                    files+=("$path")
                fi
            done
        fi
    fi
    if [ "${#files[@]}" -eq 0 ]; then
        return 0
    fi

    if [ "$type" = "nginx" ]; then
        result="$(awk -v d="$domain" '
            {
                line = $0
                sub(/#.*/, "", line)
                low = tolower(line)
                if (low !~ /^[ \t]*server_name[ \t]/) next
                n = split(low, tok, /[ \t;]+/)
                for (i = 2; i <= n; i++) {
                    if (tok[i] == d) { print "conflict\t" FILENAME; exit }
                }
            }
        ' "${files[@]}")" || return 1
    else
        result="$(awk -v d="$domain" '
            {
                line = $0
                sub(/#.*/, "", line)
                gsub(/^[ \t]+|[ \t]+$/, "", line)
                if (line !~ /\{[ \t]*$/) next
                n = split(line, tok, /[ \t]+/)
                a = tolower(tok[1])
                if (a !~ /[.:]/ && a != "localhost") next
                sub(/^https?:\/\//, "", a)
                sub(/\{$/, "", a)
                sub(/:[0-9]+$/, "", a)
                if (a == d) { print "conflict\t" FILENAME; exit }
                if (a ~ /^\*\./) {
                    suffix = substr(a, 2)
                    if (length(d) > length(suffix) && substr(d, length(d) - length(suffix) + 1) == suffix) {
                        print "wildcard\t" FILENAME
                    }
                }
            }
        ' "${files[@]}")" || return 1
    fi
    if [ -z "$result" ]; then
        return 0
    fi
    while IFS=$'\t' read -r kind file; do
        case "$kind" in
            conflict)
                err "域名 ${domain} 已被 ${file} 中的其他站点占用，拒绝覆盖"
                return 1
                ;;
            wildcard)
                warn "域名 ${domain} 可能与 ${file} 中的通配符站点重叠，请确认 caddy validate 结果"
                ;;
        esac
    done <<< "$result"
}

# ── Reverse proxy: file helpers ────────────────────────────
# 有常规文件时备份并返回 0；不存在时返回 1。
rp_backup_file() {
    local src="$1" dst="$2"
    if [ -f "$src" ]; then
        cp -p "$src" "$dst" 2>/dev/null || cp "$src" "$dst"
        return 0
    fi
    return 1
}

# rp_restore_file <backup> <dest> <had_backup>
rp_restore_file() {
    local backup="$1" dest="$2" had_backup="$3"
    if [ "$had_backup" -eq 1 ] && [ -f "$backup" ]; then
        cat "$backup" > "$dest"
    else
        rm -f "$dest"
    fi
}

rp_install_file() {
    local src="$1" dest="$2"
    if [ -L "$dest" ]; then
        # 目标是符号链接（例如主 Caddyfile 软链到别处）：原地写入其指向的文件，保持链接不变
        cat "$src" > "$dest"
        return 0
    fi
    mkdir -p "$(dirname "$dest")" || return 1
    install_root_file "$src" "$dest" 0644
}

rp_rollback_files() {
    local frag_backup="$1" frag_dest="$2" had_frag="$3"
    local main_backup="$4" main_dest="$5" had_main="$6"
    local link_dest="$7" link_created="$8"
    rp_restore_file "$frag_backup" "$frag_dest" "$had_frag"
    if [ -n "$main_dest" ]; then
        rp_restore_file "$main_backup" "$main_dest" "$had_main"
    fi
    if [ "$link_created" -eq 1 ] && [ -n "$link_dest" ]; then
        rm -f "$link_dest"
    fi
}

# ── Reverse proxy: service helpers ─────────────────────────
rp_unit_exists() {
    local unit="$1"
    command -v systemctl >/dev/null 2>&1 || return 1
    systemctl cat "$unit" >/dev/null 2>&1
}

rp_unit_is_active() {
    local unit="$1"
    command -v systemctl >/dev/null 2>&1 || return 1
    systemctl is-active --quiet "$unit" 2>/dev/null
}

# 返回值：0 已 reload；1 reload 失败；2 服务未运行/无法自动 reload（未做改动）
rp_reload_unit() {
    local unit="$1"
    if ! rp_unit_exists "$unit"; then
        warn "未找到 ${unit}（非 systemd 部署？），无法自动 reload"
        return 2
    fi
    if ! rp_unit_is_active "$unit"; then
        return 2
    fi
    if systemctl reload "$unit"; then
        return 0
    fi
    return 1
}

# 返回值：0 已启动；1 启动失败；2 用户未同意启动（配置已写入但未加载）
rp_start_unit_if_consented() {
    local unit="$1"
    if ! rp_unit_exists "$unit"; then
        return 2
    fi
    if [ "$NON_INTERACTIVE" = "1" ] && [ "$ASSUME_YES" != "1" ]; then
        warn "${unit} 当前未运行；未加 --yes，不会自动启动。配置已写入，请自行启动后生效"
        return 2
    fi
    if ! prompt_yes_no "${unit} 当前未运行，是否现在启动？" Y; then
        warn "配置已写入但尚未加载；准备好后请启动 ${unit}"
        return 2
    fi
    if systemctl start "$unit"; then
        ok "${unit} 已启动"
        return 0
    fi
    return 1
}

rp_validate_proxy_config() {
    local type="$1" main_path="$2"
    case "$type" in
        nginx) nginx -t ;;
        caddy) caddy validate --config "$main_path" --adapter caddyfile ;;
        *) return 1 ;;
    esac
}

# rp_apply_files <type> <work_dir> <frag_dest> <frag_new> <main_dest> <main_new> <link_dest>
#   main_dest/main_new、link_dest 可为空字符串。
#   写入 → 校验 → reload；任一步失败都回滚到调用前的状态并返回 1，
#   绝不让坏配置留在系统里影响用户正在跑的其他网站。
rp_apply_files() {
    local type="$1" work_dir="$2" frag_dest="$3" frag_new="$4" main_dest="$5" main_new="$6" link_dest="$7"
    local frag_backup="${work_dir}/fragment.backup" main_backup="${work_dir}/main.backup"
    local had_frag=0 had_main=0 link_created=0 status=0
    local validate_log="${work_dir}/validate.log"

    rp_backup_file "$frag_dest" "$frag_backup" && had_frag=1
    if [ -n "$main_dest" ]; then
        rp_backup_file "$main_dest" "$main_backup" && had_main=1
    fi

    if ! rp_install_file "$frag_new" "$frag_dest"; then
        err "写入 ${frag_dest} 失败"
        rp_rollback_files "$frag_backup" "$frag_dest" "$had_frag" "$main_backup" "$main_dest" "$had_main" "$link_dest" "$link_created"
        return 1
    fi
    if [ -n "$main_dest" ] && ! rp_install_file "$main_new" "$main_dest"; then
        err "写入 ${main_dest} 失败"
        rp_rollback_files "$frag_backup" "$frag_dest" "$had_frag" "$main_backup" "$main_dest" "$had_main" "$link_dest" "$link_created"
        return 1
    fi
    if [ -n "$link_dest" ]; then
        if [ -L "$link_dest" ] && [ "$(readlink "$link_dest")" = "$frag_dest" ]; then
            :
        elif [ -e "$link_dest" ] || [ -L "$link_dest" ]; then
            err "${link_dest} 已存在且不是指向 ${frag_dest} 的软链，拒绝覆盖"
            rp_rollback_files "$frag_backup" "$frag_dest" "$had_frag" "$main_backup" "$main_dest" "$had_main" "$link_dest" "$link_created"
            return 1
        elif ! ln -s "$frag_dest" "$link_dest"; then
            err "创建软链 ${link_dest} 失败"
            rp_rollback_files "$frag_backup" "$frag_dest" "$had_frag" "$main_backup" "$main_dest" "$had_main" "$link_dest" "$link_created"
            return 1
        else
            link_created=1
        fi
    fi

    if ! rp_validate_proxy_config "$type" "$main_dest" > "$validate_log" 2>&1; then
        err "${type} 配置校验失败，已恢复原配置"
        sed 's/^/    /' "$validate_log" >&2
        rp_rollback_files "$frag_backup" "$frag_dest" "$had_frag" "$main_backup" "$main_dest" "$had_main" "$link_dest" "$link_created"
        return 1
    fi
    ok "${type} 配置校验通过"

    rp_reload_unit "${type}.service" || status=$?
    if [ "$status" -eq 2 ]; then
        rp_start_unit_if_consented "${type}.service" || status=$?
    fi
    if [ "$status" -eq 1 ]; then
        err "${type} reload/启动失败，已恢复原配置"
        rp_rollback_files "$frag_backup" "$frag_dest" "$had_frag" "$main_backup" "$main_dest" "$had_main" "$link_dest" "$link_created"
        rp_reload_unit "${type}.service" >/dev/null 2>&1 || true
        return 1
    fi
    if [ "$status" -eq 0 ]; then
        ok "${type} 已加载新配置"
    fi
    return 0
}

# ── Reverse proxy: Caddy ───────────────────────────────────
# 需要用户同意的破坏性/外部动作（安装 Caddy、修改主 Caddyfile）：
# 交互模式下询问，非交互模式下必须显式加 --yes，否则一律拒绝。
rp_consent_granted() {
    [ "$NON_INTERACTIVE" != "1" ] || [ "$ASSUME_YES" = "1" ]
}

rp_render_caddy_fragment() {
    local upstream
    upstream="$(rp_upstream_address)"
    printf '%s\n' "$RP_MARKER"
    printf '# Regenerate with: install-wait.sh --reverse-proxy caddy --domain %s\n' "$RP_DOMAIN"
    printf '%s {\n' "$RP_DOMAIN"
    if [ -n "$RP_EMAIL" ]; then
        # 站点级 tls 指令只带邮箱：只为该站点指定 ACME 账号邮箱，不碰全局配置
        printf '\ttls "%s"\n' "$RP_EMAIL"
    fi
    # Caddy 的 reverse_proxy 原生支持 WebSocket，并自动设置 Host / X-Forwarded-* 头
    printf '\treverse_proxy %s {\n' "$upstream"
    printf '\t\theader_up X-Real-IP {remote_host}\n'
    printf '\t}\n'
    printf '}\n'
}

caddy_main_imports_conf_d() {
    local main_path="$1"
    grep -Eq '^[[:space:]]*import[[:space:]]+[^#]*conf\.d/\*' "$main_path"
}

rp_conf_d_has_other_files() {
    local dir="$1" exclude="$2" path
    if [ ! -d "$dir" ]; then
        return 1
    fi
    for path in "$dir"/*; do
        if [ ! -e "$path" ] && [ ! -L "$path" ]; then
            continue
        fi
        if [ "$path" != "$exclude" ]; then
            return 0
        fi
    done
    return 1
}

# 精确移除本脚本追加的「注释行 + import 行」这一对；找不到这一对时返回 1（不改动文件）。
rp_strip_caddy_import() {
    local src="$1" dst="$2"
    if ! grep -F -x -A1 -- "$RP_CADDY_IMPORT_COMMENT" "$src" | grep -Fqx -- "$RP_CADDY_IMPORT_LINE"; then
        return 1
    fi
    awk -v c="$RP_CADDY_IMPORT_COMMENT" -v i="$RP_CADDY_IMPORT_LINE" '
        BEGIN { have = 0 }
        {
            if (have && prev == c && $0 == i) { have = 0; next }
            if (have) print prev
            prev = $0
            have = 1
        }
        END { if (have) print prev }
    ' "$src" > "$dst"
}

# 主 Caddyfile 里除注释、空行、括号与 import 外还有内容时，保守地认为存在其他站点配置。
rp_caddy_main_has_sites() {
    local main_path="$1"
    if [ ! -f "$main_path" ]; then
        return 1
    fi
    awk '
        {
            line = $0
            sub(/#.*/, "", line)
            gsub(/^[ \t]+|[ \t]+$/, "", line)
            if (line == "" || line ~ /^[{}]+$/ || line ~ /^import[ \t]/) next
            found = 1
            exit
        }
        END { exit(found ? 0 : 1) }
    ' "$main_path"
}

# 现代 apt（>=1.5，Debian 9+ / Ubuntu 18.04+）自带 https 源支持，不再需要
# apt-transport-https；Debian 13 上该包已从 trixie 仓库移除，强装会 404。
# 版本无法识别时按现代 apt 处理（跳过该包）。
rp_apt_supports_native_https() {
    local ver major minor
    ver="$(apt-get --version 2>/dev/null | awk 'NR==1 { for (i = 1; i <= NF; i++) if ($i ~ /^[0-9]+\.[0-9]+/) { print $i; exit } }')" || ver=""
    case "$ver" in
        *.*) ;;
        *) return 0 ;;
    esac
    major="${ver%%.*}"
    minor="${ver#*.}"
    minor="${minor%%.*}"
    case "$major" in ''|*[!0-9]*) return 0 ;; esac
    case "$minor" in ''|*[!0-9]*) minor=0 ;; esac
    if [ "$major" -gt 1 ] || { [ "$major" -eq 1 ] && [ "$minor" -ge 5 ]; }; then
        return 0
    fi
    return 1
}

# 经用户确认后用官方源安装 Caddy（apt: Cloudsmith；dnf: 官方 COPR）。不静默安装。
rp_install_caddy() {
    local key_url="https://dl.cloudsmith.io/public/caddy/stable/gpg.key"
    local list_url="https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt"
    local -a deps
    if ! rp_consent_granted; then
        err "未检测到 Caddy；未加 --yes，不会自动安装"
        info "  手动安装参考: ${CYAN}https://caddyserver.com/docs/install${NC}"
        info "  安装完成后重新运行本配置，或加上 --yes 由本脚本用官方 apt/dnf 源安装"
        return 1
    fi
    if ! prompt_yes_no "未检测到 Caddy。是否用官方 apt/dnf 源安装 Caddy？（会安装并启用 caddy.service）" Y; then
        err "未安装 Caddy，已取消"
        info "  手动安装参考: ${CYAN}https://caddyserver.com/docs/install${NC}"
        info "  安装完成后重新运行本配置即可"
        return 1
    fi
    if command -v apt-get >/dev/null 2>&1; then
        step "通过 Caddy 官方 apt 源安装..."
        # 必须先刷新索引再装依赖：索引过期时 apt-get install 会 404
        # （Debian 13 trixie 上 apt-transport-https 3.0.3 即如此，索引更新后该包已不再存在）。
        if ! apt-get -o Acquire::Retries=3 update; then
            err "apt-get update 失败，无法刷新软件包索引"
            info "  请检查网络/DNS/软件源配置（/etc/apt/sources.list*）后重试"
            info "  或手动安装 Caddy: ${CYAN}https://caddyserver.com/docs/install${NC}"
            return 1
        fi
        deps=(ca-certificates curl gnupg)
        if ! rp_apt_supports_native_https; then
            deps+=(apt-transport-https)
        fi
        if ! apt-get install -y "${deps[@]}"; then
            err "安装 apt 依赖失败: ${deps[*]}"
            info "  请先运行 ${CYAN}apt-get update${NC} 后重试；若仍 404，请检查 /etc/apt/sources.list* 中失效的软件源"
            info "  或手动安装 Caddy: ${CYAN}https://caddyserver.com/docs/install${NC}"
            return 1
        fi
        if ! command -v gpg >/dev/null 2>&1; then
            err "缺少 gpg，无法导入 Caddy 官方 apt 源签名密钥"
            info "  请先安装 gnupg 后重试，或手动安装 Caddy: ${CYAN}https://caddyserver.com/docs/install${NC}"
            return 1
        fi
        mkdir -p "$(dirname "$CADDY_APT_KEYRING")" "$(dirname "$CADDY_APT_LIST")" || return 1
        if ! curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL "$key_url" \
            | gpg --dearmor --yes -o "$CADDY_APT_KEYRING"; then
            err "导入 Caddy 官方 GPG 密钥失败"
            info "  请检查网络能否访问 dl.cloudsmith.io 后重试；或手动安装 Caddy: ${CYAN}https://caddyserver.com/docs/install${NC}"
            return 1
        fi
        if ! curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL "$list_url" -o "$CADDY_APT_LIST"; then
            err "下载 Caddy 官方 apt 源列表失败"
            info "  请检查网络能否访问 dl.cloudsmith.io 后重试；或手动安装 Caddy: ${CYAN}https://caddyserver.com/docs/install${NC}"
            return 1
        fi
        if ! chmod 0644 "$CADDY_APT_KEYRING" "$CADDY_APT_LIST"; then
            err "设置 Caddy apt 源文件权限失败"
            info "  请检查 ${CADDY_APT_KEYRING} 与 ${CADDY_APT_LIST} 的权限后重试"
            return 1
        fi
        if ! apt-get -o Acquire::Retries=3 update; then
            err "添加 Caddy 官方源后 apt-get update 失败"
            info "  请确认签名密钥与源列表正确（${CADDY_APT_KEYRING}、${CADDY_APT_LIST}）；如提示 NO_PUBKEY，删除 ${CADDY_APT_LIST} 后重试"
            info "  或手动安装 Caddy: ${CYAN}https://caddyserver.com/docs/install${NC}"
            return 1
        fi
        if ! apt-get install -y caddy; then
            err "安装 Caddy 失败"
            info "  请先运行 ${CYAN}apt-get update${NC} 后重试；或手动安装 Caddy: ${CYAN}https://caddyserver.com/docs/install${NC}"
            return 1
        fi
    elif command -v dnf >/dev/null 2>&1; then
        step "通过 Caddy 官方 COPR 源安装..."
        if ! dnf -y makecache; then
            err "dnf makecache 失败，无法刷新软件包元数据"
            info "  请检查网络/软件源后重试；或手动安装 Caddy: ${CYAN}https://caddyserver.com/docs/install${NC}"
            return 1
        fi
        if ! dnf install -y 'dnf-command(copr)'; then
            err "安装 dnf copr 插件失败"
            info "  可尝试 ${CYAN}dnf install -y dnf-plugins-core${NC} 后重试；或手动安装 Caddy: ${CYAN}https://caddyserver.com/docs/install${NC}"
            return 1
        fi
        if ! dnf copr enable -y @caddy/caddy; then
            err "启用 Caddy 官方 COPR 源失败"
            info "  请检查上述 dnf 输出与网络后重试；或手动安装 Caddy: ${CYAN}https://caddyserver.com/docs/install${NC}"
            return 1
        fi
        if ! dnf -y makecache; then
            err "启用 COPR 源后 dnf makecache 失败"
            info "  请检查能否访问 copr 源后重试；或手动安装 Caddy: ${CYAN}https://caddyserver.com/docs/install${NC}"
            return 1
        fi
        if ! dnf install -y caddy; then
            err "安装 Caddy 失败"
            info "  请先运行 ${CYAN}dnf makecache${NC} 后重试；或手动安装 Caddy: ${CYAN}https://caddyserver.com/docs/install${NC}"
            return 1
        fi
    else
        err "未找到 apt-get 或 dnf，无法自动安装 Caddy"
        info "  手动安装参考: ${CYAN}https://caddyserver.com/docs/install${NC}"
        return 1
    fi
    if ! command -v caddy >/dev/null 2>&1; then
        err "安装后仍未检测到 caddy 命令"
        return 1
    fi
    ok "Caddy 安装完成"
}

rp_uninstall_caddy() {
    step "停用并卸载 Caddy..."
    if command -v systemctl >/dev/null 2>&1; then
        systemctl disable --now caddy >/dev/null 2>&1 || true
    fi
    if command -v apt-get >/dev/null 2>&1; then
        if ! apt-get remove -y caddy; then
            warn "apt-get remove caddy 失败，请手动卸载"
            return 1
        fi
    elif command -v dnf >/dev/null 2>&1; then
        if ! dnf remove -y caddy; then
            warn "dnf remove caddy 失败，请手动卸载"
            return 1
        fi
    else
        warn "未找到 apt-get/dnf，请手动卸载 caddy"
        return 1
    fi
    ok "Caddy 已卸载（证书缓存 /var/lib/caddy 已保留）"
}

rp_apply_caddy() {
    local caddy_installed=0 main_path frag_path main_action work_dir main_new="" main_dest=""
    if ! command -v caddy >/dev/null 2>&1; then
        rp_install_caddy || return 1
        caddy_installed=1
    fi
    main_path="$(caddy_main_path)"
    frag_path="$(caddy_fragment_path)"

    if [ -L "$frag_path" ] || { [ -e "$frag_path" ] && ! rp_is_managed_file "$frag_path"; }; then
        err "${frag_path} 已存在且不是本脚本管理的文件，拒绝覆盖"
        return 1
    fi
    rp_check_domain_conflict caddy "$RP_DOMAIN" "$frag_path" || return 1

    if [ -e "$main_path" ] && [ ! -f "$main_path" ]; then
        err "${main_path} 不是常规文件，无法安全修改"
        return 1
    fi
    if [ ! -f "$main_path" ]; then
        if ! rp_consent_granted; then
            err "${main_path} 不存在；未加 --yes，不会创建主配置"
            info "  请先创建主配置并加入: ${CYAN}${RP_CADDY_IMPORT_LINE}${NC}，然后重新运行本配置"
            return 1
        fi
        if ! prompt_yes_no "${main_path} 不存在，是否创建只含一行 import 的最小主配置？" Y; then
            err "未获得创建 ${main_path} 的许可"
            info "  请先创建主配置并加入: ${CYAN}${RP_CADDY_IMPORT_LINE}${NC}"
            return 1
        fi
        main_action="created"
    elif caddy_main_imports_conf_d "$main_path"; then
        main_action="none"
    else
        if ! rp_consent_granted; then
            err "主配置 ${main_path} 未 import conf.d；未加 --yes，不会修改主配置"
            info "  请手动在 ${main_path} 中加入: ${CYAN}${RP_CADDY_IMPORT_LINE}${NC}，然后重新运行本配置"
            return 1
        fi
        if ! prompt_yes_no "主配置 ${main_path} 未 import conf.d，需要在其末尾追加一行 '${RP_CADDY_IMPORT_LINE}'（失败会自动回滚）。是否允许？" Y; then
            err "未获得修改 ${main_path} 的许可"
            info "  请手动在 ${main_path} 中加入: ${CYAN}${RP_CADDY_IMPORT_LINE}${NC}，然后重新运行本配置"
            return 1
        fi
        main_action="import-added"
    fi

    work_dir="$(make_private_temp_dir "wait-rp-caddy")"
    TMP_DIRS+=("$work_dir")
    rp_render_caddy_fragment > "${work_dir}/wait-monitor.caddy"
    case "$main_action" in
        created)
            printf '%s\n%s\n' "$RP_CADDY_IMPORT_COMMENT" "$RP_CADDY_IMPORT_LINE" > "${work_dir}/Caddyfile"
            main_new="${work_dir}/Caddyfile"
            ;;
        import-added)
            {
                cat "$main_path"
                # 原文件末尾没有换行时先补一个，保证注释行独立成行（清除时可精确还原）
                if [ -n "$(tail -c 1 "$main_path")" ]; then
                    printf '\n'
                fi
                printf '%s\n%s\n' "$RP_CADDY_IMPORT_COMMENT" "$RP_CADDY_IMPORT_LINE"
            } > "${work_dir}/Caddyfile"
            main_new="${work_dir}/Caddyfile"
            ;;
    esac
    if [ -n "$main_new" ]; then
        main_dest="$main_path"
    fi

    rp_apply_files caddy "$work_dir" "$frag_path" "${work_dir}/wait-monitor.caddy" \
        "$main_dest" "$main_new" "" || return 1
    # 重复配置时不丢失「Caddy 是本脚本安装的」这一事实（否则清除时不会再询问卸载）
    if [ "$caddy_installed" = "0" ] && [ "$(rp_state_get RP_CADDY_INSTALLED)" = "1" ]; then
        caddy_installed=1
    fi
    rp_write_state caddy "$frag_path" "$main_action" "$caddy_installed"
}

# ── Reverse proxy: Nginx ───────────────────────────────────
# rp_render_nginx_conf <tls:0|1>
rp_render_nginx_conf() {
    local tls="$1" upstream cert_dir proxy_block ipv6_80="" ipv6_443=""
    upstream="$(rp_upstream_address)"
    cert_dir="${LETSENCRYPT_LIVE_DIR}/${RP_DOMAIN}"
    if rp_has_ipv6; then
        ipv6_80="    listen [::]:80;"
        ipv6_443="    listen [::]:443 ssl;"
    fi
    printf '%s\n' "$RP_MARKER"
    printf '# Regenerate with: install-wait.sh --reverse-proxy nginx --domain %s\n' "$RP_DOMAIN"
    cat <<'EOF'

# WebSocket 升级所需的 Connection 头映射（面板与 Agent 长连接依赖它）。
# 变量名带 wait_monitor_ 前缀，避免与用户 http 块里已有的 map 冲突。
map $http_upgrade $wait_monitor_connection_upgrade {
    default upgrade;
    ''      close;
}
EOF
    proxy_block="$(cat <<EOF
    location / {
        proxy_pass http://${upstream};
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \$wait_monitor_connection_upgrade;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        client_max_body_size 100m;
    }
EOF
)"
    if [ "$tls" = "1" ]; then
        cat <<EOF

server {
    listen 80;
${ipv6_80}
    server_name ${RP_DOMAIN};
    return 301 https://\$host\$request_uri;
}

server {
    listen 443 ssl;
${ipv6_443}
    server_name ${RP_DOMAIN};
    ssl_certificate ${cert_dir}/fullchain.pem;
    ssl_certificate_key ${cert_dir}/privkey.pem;

${proxy_block}
}
EOF
    else
        cat <<EOF

server {
    listen 80;
${ipv6_80}
    server_name ${RP_DOMAIN};

${proxy_block}
}
EOF
    fi
}

rp_consent_certbot() {
    case "$RP_RUN_CERTBOT" in
        yes) return 0 ;;
        no) return 1 ;;
    esac
    if [ "$NON_INTERACTIVE" = "1" ]; then
        return 1
    fi
    prompt_yes_no "是否现在调用 certbot --nginx 为 ${RP_DOMAIN} 申请 Let's Encrypt 证书？" Y
}

rp_run_certbot() {
    local -a args
    step "调用 certbot 申请证书..."
    args=(certbot --nginx -d "$RP_DOMAIN" --non-interactive --agree-tos --redirect)
    if [ -n "$RP_EMAIL" ]; then
        args+=(--email "$RP_EMAIL")
    else
        args+=(--register-unsafely-without-email)
    fi
    if "${args[@]}"; then
        ok "证书申请成功"
        return 0
    fi
    err "certbot 证书申请失败；HTTP(80) 反向代理配置仍然生效"
    info "  请确认域名 DNS 指向本机且 80 端口可达后重试: ${CYAN}certbot --nginx -d ${RP_DOMAIN}${NC}"
    return 1
}

# rp_apply_nginx [allow_certbot]
rp_apply_nginx() {
    local allow_certbot="${1:-1}"
    local conf_path link_path="" tls=0 work_dir cert_dir
    if ! command -v nginx >/dev/null 2>&1; then
        err "未检测到 nginx，请先安装 nginx 后重试"
        if command -v apt-get >/dev/null 2>&1; then
            info "  Debian/Ubuntu: ${CYAN}apt-get update && apt-get install -y nginx${NC}"
        elif command -v dnf >/dev/null 2>&1; then
            info "  Fedora/RHEL: ${CYAN}dnf install -y nginx${NC}"
        fi
        return 1
    fi
    if [ ! -d "$NGINX_CONF_DIR" ]; then
        err "未找到 nginx 配置目录 ${NGINX_CONF_DIR}"
        return 1
    fi
    conf_path="$(nginx_conf_path)"
    if nginx_use_sites_layout; then
        link_path="$(nginx_enable_link_path)"
    fi
    if [ -L "$conf_path" ] || { [ -e "$conf_path" ] && ! rp_is_managed_file "$conf_path"; }; then
        err "${conf_path} 已存在且不是本脚本管理的文件，拒绝覆盖"
        return 1
    fi
    if [ -n "$link_path" ] && { [ -e "$link_path" ] || [ -L "$link_path" ]; } \
        && { [ ! -L "$link_path" ] || [ "$(readlink "$link_path")" != "$conf_path" ]; }; then
        err "${link_path} 已存在且不是指向 ${conf_path} 的软链，拒绝覆盖"
        return 1
    fi
    rp_check_domain_conflict nginx "$RP_DOMAIN" "$conf_path" || return 1

    cert_dir="${LETSENCRYPT_LIVE_DIR}/${RP_DOMAIN}"
    if [ -f "${cert_dir}/fullchain.pem" ] && [ -f "${cert_dir}/privkey.pem" ]; then
        tls=1
    fi

    work_dir="$(make_private_temp_dir "wait-rp-nginx")"
    TMP_DIRS+=("$work_dir")
    rp_render_nginx_conf "$tls" > "${work_dir}/wait-monitor.conf"
    rp_apply_files nginx "$work_dir" "$conf_path" "${work_dir}/wait-monitor.conf" "" "" "$link_path" || return 1
    rp_write_state nginx "$conf_path" "none" "0"

    if [ "$tls" -eq 1 ]; then
        ok "已接入现有证书: ${cert_dir}"
        return 0
    fi
    warn "未找到 ${RP_DOMAIN} 的证书（${cert_dir}），当前仅监听 HTTP 80"
    if [ "$allow_certbot" != "1" ]; then
        return 0
    fi
    if ! command -v certbot >/dev/null 2>&1; then
        info "  如需 HTTPS：安装 certbot 后执行 ${CYAN}certbot --nginx -d ${RP_DOMAIN}${NC}，再重新运行本配置即可自动接入证书"
        info "    Debian/Ubuntu: ${CYAN}apt-get update && apt-get install -y certbot python3-certbot-nginx${NC}"
        info "    Fedora/RHEL: ${CYAN}dnf install -y certbot python3-certbot-nginx${NC}"
        return 0
    fi
    if ! rp_consent_certbot; then
        info "  稍后可执行 ${CYAN}certbot --nginx -d ${RP_DOMAIN}${NC} 申请证书，再重新运行本配置接入"
        return 0
    fi
    rp_run_certbot || return 1
    # 证书已签发：重新生成配置以接入 TLS（不再重复询问 certbot）
    rp_apply_nginx 0
}

# ── Reverse proxy: configure ───────────────────────────────
rp_configure() {
    local existing_type other_has=0
    rp_validate_domain "$RP_DOMAIN" || {
        err "域名格式无效（需为形如 monitor.example.com 的域名，不含协议、端口、路径）: ${RP_DOMAIN}"
        return 1
    }
    RP_DOMAIN="$(printf '%s' "$RP_DOMAIN" | tr '[:upper:]' '[:lower:]')"
    if [ -n "$RP_EMAIL" ]; then
        rp_validate_email "$RP_EMAIL" || {
            err "邮箱格式无效: ${RP_EMAIL}"
            return 1
        }
    fi
    rp_validate_port "$RP_PORT" || {
        err "端口无效（1-65535）: ${RP_PORT}"
        return 1
    }
    RP_PORT="$((10#$RP_PORT))"

    case "$RP_TYPE" in
        caddy|nginx) ;;
        *) err "不支持的反向代理类型: ${RP_TYPE}"; return 1 ;;
    esac

    existing_type="$(rp_state_get RP_TYPE)"
    if [ "$RP_TYPE" = "caddy" ]; then
        if rp_has_managed_nginx; then other_has=1; fi
    else
        if rp_has_managed_caddy; then other_has=1; fi
    fi
    if [ -n "$existing_type" ] && [ "$existing_type" != "$RP_TYPE" ]; then
        other_has=1
    fi
    if [ "$other_has" -eq 1 ]; then
        if [ "$NON_INTERACTIVE" = "1" ] && [ "$ASSUME_YES" != "1" ]; then
            err "已配置另一种反向代理；切换到 ${RP_TYPE} 需要先清除它"
            info "  请先执行 --remove-reverse-proxy，或加上 --yes 确认自动清除"
            return 1
        fi
        if ! prompt_yes_no "已配置另一种反向代理，需先清除它再切换到 ${RP_TYPE}。是否继续？" Y; then
            info "  已取消"
            return 1
        fi
        rp_clear 0 || return 1
    fi

    rp_check_port_conflicts "$RP_TYPE" || return 1
    case "$RP_TYPE" in
        caddy) rp_apply_caddy ;;
        nginx) rp_apply_nginx 1 ;;
    esac
}

rp_configure_cli() {
    case "$CLI_RP_TYPE" in
        caddy|nginx) ;;
        *) err "--reverse-proxy 仅支持 caddy 或 nginx（收到: ${CLI_RP_TYPE}）"; return 2 ;;
    esac
    if [ -z "$RP_DOMAIN" ]; then
        err "--reverse-proxy 需要同时提供 --domain <域名>"
        return 2
    fi
    RP_TYPE="$CLI_RP_TYPE"
    if [ -z "$RP_PORT" ]; then
        RP_PORT="$(rp_default_upstream_port)"
    fi
    rp_configure || return 1
    rp_maybe_bind_localhost "$RP_BIND_LOCALHOST"
}

rp_configure_interactive() {
    local input existing default_port
    echo
    info "  ${BOLD}1)${NC}  Caddy（推荐：自动申请/续期 HTTPS 证书，原生支持 WebSocket）"
    info "  ${BOLD}2)${NC}  Nginx（适合已运行 Nginx 的服务器；HTTPS 需已有证书或 certbot）"
    echo
    read -r -p "  选择 [1-2]: " input
    echo
    case "$input" in
        1) RP_TYPE="caddy" ;;
        2) RP_TYPE="nginx" ;;
        *) err "无效选项"; return 1 ;;
    esac

    existing="$(rp_state_get RP_DOMAIN)"
    while true; do
        if [ -n "$existing" ]; then
            printf '  %b请输入域名%b [当前: %s]: ' "$CYAN" "$NC" "$existing"
        else
            printf '  %b请输入域名%b（如 monitor.example.com）: ' "$CYAN" "$NC"
        fi
        read -r input || input=""
        input="$(rp_trim "$input")"
        if [ -z "$input" ]; then
            input="$existing"
        fi
        if rp_validate_domain "$input"; then
            RP_DOMAIN="$input"
            break
        fi
        err "域名格式无效，请输入形如 monitor.example.com 的域名（不含协议、端口、路径）"
    done

    existing="$(rp_state_get RP_EMAIL)"
    while true; do
        if [ -n "$existing" ]; then
            printf '  %b请输入邮箱%b [当前: %s；回车保留，输入 - 清空]: ' "$CYAN" "$NC" "$existing"
        else
            printf '  %b请输入邮箱%b（可选，用于证书通知；回车跳过）: ' "$CYAN" "$NC"
        fi
        read -r input || input=""
        input="$(rp_trim "$input")"
        if [ "$input" = "-" ]; then
            RP_EMAIL=""
            break
        fi
        if [ -z "$input" ]; then
            RP_EMAIL="$existing"
            break
        fi
        if rp_validate_email "$input"; then
            RP_EMAIL="$input"
            break
        fi
        err "邮箱格式无效"
    done

    default_port="$(rp_default_upstream_port)"
    while true; do
        printf '  %b请输入上游端口%b [默认: %s]: ' "$CYAN" "$NC" "$default_port"
        read -r input || input=""
        input="$(rp_trim "$input")"
        if [ -z "$input" ]; then
            input="$default_port"
        fi
        if rp_validate_port "$input"; then
            RP_PORT="$input"
            break
        fi
        err "端口号无效，请输入 1-65535 之间的数字"
    done

    echo
    info "  即将配置: ${BOLD}${RP_TYPE}${NC}  ${CYAN}${RP_DOMAIN}${NC}  →  上游 $(rp_upstream_host):${RP_PORT}"
    if [ -n "$RP_EMAIL" ]; then
        info "  证书邮箱: ${RP_EMAIL}"
    fi
    if ! prompt_yes_no "确认写入配置并 reload ${RP_TYPE}？" Y; then
        info "  已取消"
        return 0
    fi
    echo
    rp_configure || return 1
    rp_maybe_bind_localhost "ask"
}

# ── Reverse proxy: clear ───────────────────────────────────
rp_clear_rollback() {
    local b_frag="$1" frag_path="$2" had_frag="$3"
    local b_main="$4" main_path="$5" had_main="$6"
    local b_conf_d="$7" nginx_conf_d="$8" had_conf_d="$9"
    local b_sites="${10}" nginx_sites_avail="${11}" had_sites="${12}"
    local nginx_link="${13}" link_removed="${14}"
    rp_restore_file "$b_frag" "$frag_path" "$had_frag"
    rp_restore_file "$b_main" "$main_path" "$had_main"
    rp_restore_file "$b_conf_d" "$nginx_conf_d" "$had_conf_d"
    rp_restore_file "$b_sites" "$nginx_sites_avail" "$had_sites"
    if [ "$link_removed" -eq 1 ]; then
        ln -s "$nginx_sites_avail" "$nginx_link"
    fi
}

# rp_clear <interactive:1|0>
#   1 = 清除后询问是否卸载 Caddy、是否恢复 0.0.0.0 监听；
#   0 = 静默（用于切换反代类型、卸载主程序联动），只删配置并 reload。
rp_clear() {
    local interactive="${1:-1}"
    local work_dir main_path frag_path conf_d nginx_conf_d nginx_sites_avail nginx_link
    local b_frag b_main b_conf_d b_sites validate_log
    local had_frag=0 had_main=0 had_conf_d=0 had_sites=0 link_removed=0 sites_managed=0
    local main_change main_new="" main_delete_after=0 caddy_installed caddy_touched=0 status=0

    RP_REMOVED_CADDY=0
    RP_REMOVED_NGINX=0

    if ! rp_has_managed_config; then
        info "未发现本脚本管理的反向代理配置"
        return 0
    fi

    main_path="$(caddy_main_path)"
    frag_path="$(caddy_fragment_path)"
    conf_d="$(dirname "$frag_path")"
    nginx_conf_d="${NGINX_CONF_DIR}/conf.d/wait-monitor.conf"
    nginx_sites_avail="${NGINX_CONF_DIR}/sites-available/wait-monitor.conf"
    nginx_link="$(nginx_enable_link_path)"
    caddy_installed="$(rp_state_get RP_CADDY_INSTALLED)"
    main_change="$(rp_state_get RP_CADDY_MAIN_CHANGED)"

    work_dir="$(make_private_temp_dir "wait-rp-clear")"
    TMP_DIRS+=("$work_dir")
    b_frag="${work_dir}/caddy-fragment.backup"
    b_main="${work_dir}/caddy-main.backup"
    b_conf_d="${work_dir}/nginx-conf-d.backup"
    b_sites="${work_dir}/nginx-sites.backup"
    validate_log="${work_dir}/validate.log"

    rp_backup_file "$frag_path" "$b_frag" && had_frag=1
    rp_backup_file "$main_path" "$b_main" && had_main=1
    rp_backup_file "$nginx_conf_d" "$b_conf_d" && had_conf_d=1
    rp_backup_file "$nginx_sites_avail" "$b_sites" && had_sites=1
    if rp_is_managed_file "$nginx_sites_avail"; then
        sites_managed=1
    fi

    if [ "$main_change" = "import-added" ] || [ "$main_change" = "created" ]; then
        if [ "$had_main" -eq 0 ]; then
            warn "主 Caddyfile ${main_path} 不存在，跳过"
        elif rp_conf_d_has_other_files "$conf_d" "$frag_path"; then
            info "${conf_d} 中还有其他站点配置，保留主 Caddyfile 的 import 行"
        elif rp_strip_caddy_import "$main_path" "${work_dir}/Caddyfile.stripped"; then
            main_new="${work_dir}/Caddyfile.stripped"
            if [ "$main_change" = "created" ]; then
                main_delete_after=1
            fi
        else
            warn "未在 ${main_path} 中找到本脚本追加的 import 行（可能被手动修改），已保留主 Caddyfile"
        fi
    fi

    if rp_is_managed_file "$frag_path"; then
        rm -f "$frag_path"
        RP_REMOVED_CADDY=1
        ok "已删除 ${frag_path}"
    fi
    if [ -n "$main_new" ]; then
        if ! rp_install_file "$main_new" "$main_path"; then
            err "写入 ${main_path} 失败，已恢复原配置"
            rp_clear_rollback "$b_frag" "$frag_path" "$had_frag" "$b_main" "$main_path" "$had_main" \
                "$b_conf_d" "$nginx_conf_d" "$had_conf_d" "$b_sites" "$nginx_sites_avail" "$had_sites" \
                "$nginx_link" "$link_removed"
            return 1
        fi
    fi
    if rp_is_managed_file "$nginx_conf_d"; then
        rm -f "$nginx_conf_d"
        RP_REMOVED_NGINX=1
        ok "已删除 ${nginx_conf_d}"
    fi
    if [ "$sites_managed" -eq 1 ]; then
        rm -f "$nginx_sites_avail"
        RP_REMOVED_NGINX=1
        ok "已删除 ${nginx_sites_avail}"
    fi
    if [ -L "$nginx_link" ] && [ "$(readlink "$nginx_link")" = "$nginx_sites_avail" ] \
        && { [ "$sites_managed" -eq 1 ] || [ ! -e "$nginx_sites_avail" ]; }; then
        rm -f "$nginx_link"
        link_removed=1
        ok "已删除软链 ${nginx_link}"
    fi

    if [ "$RP_REMOVED_CADDY" -eq 1 ] || [ -n "$main_new" ]; then
        caddy_touched=1
    fi
    # 只在主 Caddyfile 仍有内容时校验；被清空的文件不可能有语法错误
    if [ "$caddy_touched" -eq 1 ] && [ -n "$main_new" ] && [ -s "$main_new" ] \
        && command -v caddy >/dev/null 2>&1 && [ -f "$main_path" ]; then
        if ! caddy validate --config "$main_path" --adapter caddyfile > "$validate_log" 2>&1; then
            err "清除后 caddy 配置校验失败，已恢复原配置"
            sed 's/^/    /' "$validate_log" >&2
            rp_clear_rollback "$b_frag" "$frag_path" "$had_frag" "$b_main" "$main_path" "$had_main" \
                "$b_conf_d" "$nginx_conf_d" "$had_conf_d" "$b_sites" "$nginx_sites_avail" "$had_sites" \
                "$nginx_link" "$link_removed"
            return 1
        fi
    fi
    if [ "$RP_REMOVED_NGINX" -eq 1 ] && command -v nginx >/dev/null 2>&1; then
        if ! nginx -t > "$validate_log" 2>&1; then
            err "清除后 nginx 配置校验失败，已恢复原配置"
            sed 's/^/    /' "$validate_log" >&2
            rp_clear_rollback "$b_frag" "$frag_path" "$had_frag" "$b_main" "$main_path" "$had_main" \
                "$b_conf_d" "$nginx_conf_d" "$had_conf_d" "$b_sites" "$nginx_sites_avail" "$had_sites" \
                "$nginx_link" "$link_removed"
            return 1
        fi
    fi

    if [ "$caddy_touched" -eq 1 ]; then
        rp_reload_unit caddy.service || status=$?
        if [ "$status" -eq 1 ]; then
            err "reload caddy 失败，已恢复原配置"
            rp_clear_rollback "$b_frag" "$frag_path" "$had_frag" "$b_main" "$main_path" "$had_main" \
                "$b_conf_d" "$nginx_conf_d" "$had_conf_d" "$b_sites" "$nginx_sites_avail" "$had_sites" \
                "$nginx_link" "$link_removed"
            rp_reload_unit caddy.service >/dev/null 2>&1 || true
            return 1
        fi
    fi
    status=0
    if [ "$RP_REMOVED_NGINX" -eq 1 ]; then
        rp_reload_unit nginx.service || status=$?
        if [ "$status" -eq 1 ]; then
            err "reload nginx 失败，已恢复原配置"
            rp_clear_rollback "$b_frag" "$frag_path" "$had_frag" "$b_main" "$main_path" "$had_main" \
                "$b_conf_d" "$nginx_conf_d" "$had_conf_d" "$b_sites" "$nginx_sites_avail" "$had_sites" \
                "$nginx_link" "$link_removed"
            rp_reload_unit nginx.service >/dev/null 2>&1 || true
            return 1
        fi
    fi
    if [ "$main_delete_after" -eq 1 ] && [ -f "$main_path" ] && [ ! -s "$main_path" ]; then
        rm -f "$main_path"
        ok "已删除由本脚本创建的空主 Caddyfile"
    fi

    rm -f "$RP_STATE_FILE"
    rmdir "$RP_STATE_DIR" 2>/dev/null || true
    ok "反向代理配置已清除"
    echo

    if [ "$interactive" != "1" ]; then
        return 0
    fi

    if [ "$RP_REMOVED_CADDY" -eq 1 ] && [ "$caddy_installed" = "1" ]; then
        if rp_conf_d_has_other_files "$conf_d" "$frag_path" || rp_caddy_main_has_sites "$main_path"; then
            info "Caddy 是本脚本安装的，但系统中还有其他 Caddy 站点配置，已保留 Caddy"
        elif [ "$NON_INTERACTIVE" = "1" ]; then
            info "Caddy 是本脚本安装的；非交互模式下不会卸载 Caddy，已保留"
        elif prompt_yes_no "Caddy 是本脚本安装的，且未发现其他 Caddy 站点配置。是否顺便停用并卸载 Caddy？" N; then
            rp_uninstall_caddy
        else
            info "已保留 Caddy；如需卸载可执行: ${CYAN}systemctl disable --now caddy && apt-get remove caddy${NC}（或 dnf remove caddy）"
        fi
    fi
    rp_maybe_restore_public_port
}

# 卸载主程序时联动清理本脚本管理的反向代理配置。
rp_cleanup_on_uninstall() {
    if ! rp_has_managed_config; then
        return 0
    fi
    if [ "$KEEP_REVERSE_PROXY" = "1" ]; then
        warn "已按 --keep-reverse-proxy 保留反向代理配置"
        return 0
    fi
    if prompt_yes_no "同时清除本脚本管理的反向代理配置？" Y; then
        rp_clear 0
    else
        info "  已保留反向代理配置"
    fi
}

# ── Reverse proxy: status / help / menu ────────────────────
rp_show_status() {
    local type domain port email conf_path listen cert_dir
    echo
    step "反向代理状态"
    echo
    type="$(rp_state_get RP_TYPE)"
    domain="$(rp_state_get RP_DOMAIN)"
    port="$(rp_state_get RP_PORT)"
    email="$(rp_state_get RP_EMAIL)"
    conf_path="$(rp_state_get RP_CONF_PATH)"
    listen="$(rp_current_listen_address)"
    if [ -z "$type" ] && ! rp_has_managed_config; then
        info "  未配置反向代理"
        info "  wait-monitor 监听地址: ${CYAN}${listen:-未知}${NC}"
        echo
        return 0
    fi
    info "  类型:       ${BOLD}${type:-未知}${NC}"
    info "  域名:       ${CYAN}${domain:-未知}${NC}"
    info "  上游端口:   ${port:-未知}"
    info "  邮箱:       ${email:-未设置}"
    if [ -n "$conf_path" ]; then
        if [ -f "$conf_path" ]; then
            info "  配置文件:   ${CYAN}${conf_path}${NC}"
        else
            warn "配置文件缺失: ${conf_path}"
        fi
    fi
    case "$type" in
        caddy)
            info "  HTTPS:      由 Caddy 自动申请与续期（需域名 DNS 指向本机且 80/443 可达）"
            ;;
        nginx)
            cert_dir="${LETSENCRYPT_LIVE_DIR}/${domain}"
            if [ -n "$domain" ] && [ -f "${cert_dir}/fullchain.pem" ] && [ -f "${cert_dir}/privkey.pem" ]; then
                info "  HTTPS:      已接入证书 ${CYAN}${cert_dir}${NC}"
            else
                info "  HTTPS:      未接入证书（当前仅 HTTP 80）"
            fi
            ;;
    esac
    info "  wait-monitor 监听地址: ${CYAN}${listen:-未知}${NC}"
    case "$listen" in
        127.0.0.1|::1|"[::1]"|localhost) ;;
        "") ;;
        *) warn "公网仍可绕过反代直接访问端口；可重新配置并选择只监听 127.0.0.1" ;;
    esac
    echo
}

print_usage() {
    cat <<'EOF'
用法:
  install-wait.sh                                交互菜单（默认行为，与旧版一致）
  install-wait.sh --reverse-proxy <caddy|nginx> --domain <域名> [选项]
                                                 配置或修改反向代理（幂等）
  install-wait.sh --remove-reverse-proxy [选项]   清除本脚本管理的反向代理配置
  install-wait.sh --reverse-proxy-status          查看当前反向代理状态与配置路径
  install-wait.sh --reset-password [用户名]        重置管理员密码（默认 admin；交互式隐藏输入）
  install-wait.sh --uninstall --yes [--keep-reverse-proxy] [--purge-data|--keep-data]
                                                 非交互卸载主程序（默认联动清理反代，默认保留数据）
  install-wait.sh --help                         显示本帮助

运行权限:
  需要 root 权限；已是 root 时直接运行即可，无需 sudo（部分系统未安装 sudo）。
  非 root 请使用 sudo 或 su - 切换到 root 后再执行。

反向代理选项:
  --domain <fqdn>          必填，形如 monitor.example.com（不含协议、端口、路径）
  --email <addr>           可选，证书邮箱：Caddy 写入站点 tls 指令，certbot 用作 ACME 邮箱
  --port <1-65535>         上游端口；默认读取 systemd 服务当前端口，读不到用 25774
  --yes, -y                确认提示一律回答是：安装 Caddy、向主 Caddyfile 追加 import、
                           启动未运行的反代服务、切换反代类型时先清除旧配置
  --certbot                Nginx 未找到证书时调用 certbot --nginx 申请（非交互必须显式指定）
  --no-certbot             不调用 certbot
  --bind-localhost         配置成功后把 wait-monitor 改为只监听 127.0.0.1
  --no-bind-localhost      保持当前监听地址

清除选项:
  --restore-public-port    清除后把 wait-monitor 恢复为监听 0.0.0.0
  （默认保留当前监听地址；非交互模式下不会卸载 Caddy）

卸载选项:
  --purge-data             与 --uninstall 一起使用：同时删除数据目录 /opt/wait-monitor/data
                           （数据库、凭证等，删除后不可恢复）
  --keep-data              与 --uninstall 一起使用：保留数据目录（默认；--yes 不会删除数据）
  （交互式卸载会明确询问是否删除数据目录，默认保留）

重置密码说明:
  --reset-password 会在终端隐藏输入新密码并二次确认（至少 8 位），通过 stdin 传给
  wait-monitor chpasswd；密码不会出现在命令行参数或 shell 历史中。

说明:
  本脚本只管理自己的配置文件（带 "Managed by install-wait.sh" 标记），不会改动其他站点；
  写入后先 caddy validate / nginx -t，通过才 reload，失败自动回滚。
EOF
}

rp_show_help() {
    echo
    step "反向代理帮助"
    echo
    info "  ${BOLD}Caddy（推荐）${NC}：自动申请/续期 HTTPS 证书，原生支持 WebSocket。"
    info "    配置文件 ${CYAN}/etc/caddy/conf.d/wait-monitor.caddy${NC}；主 Caddyfile 缺少"
    info "    ${CYAN}import conf.d/*.caddy${NC} 时，经确认后追加一行（清除时精确移除）。"
    info "    未安装 Caddy 时，经确认后用官方 apt/dnf 源安装。"
    info "  ${BOLD}Nginx${NC}：配置文件 ${CYAN}/etc/nginx/conf.d/wait-monitor.conf${NC}，或 Debian 布局的"
    info "    ${CYAN}sites-available/wait-monitor.conf${NC} + sites-enabled 软链。"
    info "    自动检测 ${CYAN}/etc/letsencrypt/live/<域名>/${NC} 已有证书并接入；没有则先写 HTTP 80 配置，"
    info "    可经确认调用 certbot --nginx 申请证书。"
    info "  ${BOLD}修改${NC}：重复执行同一命令即可，只会覆盖本脚本自己的文件。"
    info "  ${BOLD}清除${NC}：只删除本脚本管理的文件并 reload 对应服务。"
    info "  ${BOLD}安全${NC}：写入后先校验再 reload，失败自动回滚；域名/邮箱/端口严格校验。"
    info "  ${BOLD}监听${NC}：套反代后建议让 wait-monitor 只监听 127.0.0.1，避免公网绕过反代；"
    info "    注意直连 IP:端口 的 Agent 需改为通过反代域名连接。"
    echo
    info "  非交互用法（完整参数见 ${CYAN}install-wait.sh --help${NC}）:"
    info "    ${CYAN}${ROOT_CMD_PREFIX}bash install-wait.sh --reverse-proxy caddy --domain monitor.example.com --email a@b.com --yes${NC}"
    info "    ${CYAN}${ROOT_CMD_PREFIX}bash install-wait.sh --reverse-proxy nginx --domain monitor.example.com --certbot${NC}"
    info "    ${CYAN}${ROOT_CMD_PREFIX}bash install-wait.sh --remove-reverse-proxy --restore-public-port${NC}"
    echo
}

reverse_proxy_menu() {
    echo
    step "反向代理管理（可选）"
    echo
    info "  ${BOLD}1)${NC}  配置 / 修改反向代理（Caddy / Nginx）"
    info "  ${BOLD}2)${NC}  查看当前反向代理状态与配置路径"
    info "  ${BOLD}3)${NC}  清除反向代理（仅删除本脚本管理的配置）"
    info "  ${BOLD}4)${NC}  帮助"
    info "  ${BOLD}0)${NC}  返回"
    echo
    read -r -p "  选择 [0-4]: " choice
    echo

    case $choice in
        1) rp_configure_interactive ;;
        2) rp_show_status ;;
        3) rp_clear 1 ;;
        4) rp_show_help ;;
        0) return 0 ;;
        *) err "无效选项"; return 1 ;;
    esac
}

# ── Command line ───────────────────────────────────────────
# 返回 0 表示参数合法；返回 2 表示用法错误（调用方打印完整用法）。
parse_args() {
    local opt_count=0
    while [ $# -gt 0 ]; do
        case "$1" in
            --reverse-proxy|--domain|--email|--port)
                if [ $# -lt 2 ]; then
                    err "$1 需要参数"
                    return 2
                fi
                ;;
        esac
        case "$1" in
            --reverse-proxy)
                if [ -n "$CLI_ACTION" ]; then
                    err "只能指定一个动作"
                    return 2
                fi
                CLI_ACTION="reverse-proxy"
                CLI_RP_TYPE="$2"
                shift 2
                ;;
            --domain)
                RP_DOMAIN="$2"
                opt_count=$((opt_count + 1))
                shift 2
                ;;
            --email)
                RP_EMAIL="$2"
                opt_count=$((opt_count + 1))
                shift 2
                ;;
            --port)
                RP_PORT="$2"
                opt_count=$((opt_count + 1))
                shift 2
                ;;
            --yes|-y)
                ASSUME_YES=1
                shift
                ;;
            --certbot)
                RP_RUN_CERTBOT="yes"
                opt_count=$((opt_count + 1))
                shift
                ;;
            --no-certbot)
                RP_RUN_CERTBOT="no"
                opt_count=$((opt_count + 1))
                shift
                ;;
            --bind-localhost)
                RP_BIND_LOCALHOST="yes"
                opt_count=$((opt_count + 1))
                shift
                ;;
            --no-bind-localhost)
                RP_BIND_LOCALHOST="no"
                opt_count=$((opt_count + 1))
                shift
                ;;
            --restore-public-port)
                RP_RESTORE_PUBLIC_PORT="yes"
                opt_count=$((opt_count + 1))
                shift
                ;;
            --keep-localhost)
                RP_RESTORE_PUBLIC_PORT="no"
                opt_count=$((opt_count + 1))
                shift
                ;;
            --remove-reverse-proxy)
                if [ -n "$CLI_ACTION" ]; then
                    err "只能指定一个动作"
                    return 2
                fi
                CLI_ACTION="remove-reverse-proxy"
                shift
                ;;
            --reverse-proxy-status)
                if [ -n "$CLI_ACTION" ]; then
                    err "只能指定一个动作"
                    return 2
                fi
                CLI_ACTION="reverse-proxy-status"
                shift
                ;;
            --uninstall)
                if [ -n "$CLI_ACTION" ]; then
                    err "只能指定一个动作"
                    return 2
                fi
                CLI_ACTION="uninstall"
                shift
                ;;
            --purge-data)
                if [ "$PURGE_DATA" = "no" ]; then
                    err "--purge-data 与 --keep-data 不能同时使用"
                    return 2
                fi
                PURGE_DATA="yes"
                opt_count=$((opt_count + 1))
                shift
                ;;
            --keep-data)
                if [ "$PURGE_DATA" = "yes" ]; then
                    err "--purge-data 与 --keep-data 不能同时使用"
                    return 2
                fi
                PURGE_DATA="no"
                opt_count=$((opt_count + 1))
                shift
                ;;
            --reset-password)
                if [ -n "$CLI_ACTION" ]; then
                    err "只能指定一个动作"
                    return 2
                fi
                CLI_ACTION="reset-password"
                shift
                if [ $# -gt 0 ] && [[ "$1" != -* ]]; then
                    RESET_PASSWORD_USER="$1"
                    shift
                fi
                ;;
            --reset-password=*)
                if [ -n "$CLI_ACTION" ]; then
                    err "只能指定一个动作"
                    return 2
                fi
                CLI_ACTION="reset-password"
                RESET_PASSWORD_USER="${1#--reset-password=}"
                shift
                ;;
            --keep-reverse-proxy)
                KEEP_REVERSE_PROXY=1
                opt_count=$((opt_count + 1))
                shift
                ;;
            --help|-h)
                if [ -n "$CLI_ACTION" ]; then
                    err "只能指定一个动作"
                    return 2
                fi
                CLI_ACTION="help"
                shift
                ;;
            *)
                err "未知参数: $1"
                return 2
                ;;
        esac
    done

    if [ -z "$CLI_ACTION" ]; then
        if [ "$opt_count" -gt 0 ] || [ "$ASSUME_YES" = "1" ]; then
            err "缺少动作：请指定 --reverse-proxy / --remove-reverse-proxy / --reverse-proxy-status / --reset-password / --uninstall"
            return 2
        fi
        return 0
    fi
    if [ "$PURGE_DATA" != "ask" ] && [ "$CLI_ACTION" != "uninstall" ]; then
        err "--purge-data / --keep-data 只能与 --uninstall 一起使用"
        return 2
    fi
    case "$CLI_ACTION" in
        reverse-proxy)
            case "$CLI_RP_TYPE" in
                caddy|nginx) ;;
                *) err "--reverse-proxy 仅支持 caddy 或 nginx（收到: ${CLI_RP_TYPE}）"; return 2 ;;
            esac
            if [ -z "$RP_DOMAIN" ]; then
                err "--reverse-proxy 需要同时提供 --domain <域名>"
                return 2
            fi
            ;;
        uninstall)
            if [ "$ASSUME_YES" != "1" ]; then
                err "非交互卸载会删除服务与二进制，请加上 --yes 确认"
                return 2
            fi
            ;;
        reset-password)
            if ! rp_validate_username "$RESET_PASSWORD_USER"; then
                err "--reset-password 用户名格式无效: ${RESET_PASSWORD_USER}"
                return 2
            fi
            if [ "$opt_count" -gt 0 ]; then
                err "--reset-password 不接受其他选项"
                return 2
            fi
            ;;
        reverse-proxy-status)
            if [ "$opt_count" -gt 0 ]; then
                err "--reverse-proxy-status 不接受其他选项"
                return 2
            fi
            ;;
    esac
    return 0
}

main() {
    if ! parse_args "$@"; then
        print_usage >&2
        return 2
    fi
    if [ "$CLI_ACTION" = "help" ]; then
        print_usage
        return 0
    fi
    check_root
    case "$CLI_ACTION" in
        "") main_menu ;;
        reverse-proxy)
            NON_INTERACTIVE=1
            rp_configure_cli
            ;;
        remove-reverse-proxy)
            NON_INTERACTIVE=1
            rp_clear 1
            ;;
        reverse-proxy-status)
            NON_INTERACTIVE=1
            rp_show_status
            ;;
        reset-password)
            NON_INTERACTIVE=1
            reset_admin_password "$RESET_PASSWORD_USER"
            ;;
        uninstall)
            NON_INTERACTIVE=1
            uninstall_wait
            ;;
        *) err "未知动作: ${CLI_ACTION}"; return 2 ;;
    esac
}

# ── Main menu ──────────────────────────────────────────────
main_menu() {
    show_banner
    echo
    info "  ${BOLD}1)${NC}  安装 wait-monitor"
    info "  ${BOLD}2)${NC}  升级 wait-monitor"
    info "  ${BOLD}3)${NC}  卸载 wait-monitor"
    divider
    info "  ${BOLD}4)${NC}  查看状态"
    info "  ${BOLD}5)${NC}  查看日志"
    info "  ${BOLD}6)${NC}  重启服务"
    info "  ${BOLD}7)${NC}  停止服务"
    info "  ${BOLD}8)${NC}  卸载 agent（无痕：删用户/数据/日志）"
    divider
    info "  ${BOLD}9)${NC}  反向代理管理（可选：Caddy / Nginx）"
    info "  ${BOLD}10)${NC} 重置管理员密码"
    info "  ${BOLD}11)${NC} 退出"
    echo

    read -r -p "  选择 [1-11]: " choice
    echo

    case $choice in
        1) install_binary ;;
        2) upgrade_wait ;;
        3) uninstall_wait ;;
        4) show_status ;;
        5) show_logs ;;
        6) restart_service ;;
        7) stop_service ;;
        8) uninstall_agent ;;
        9) reverse_proxy_menu ;;
        10) reset_admin_password ;;
        11) exit 0 ;;
        *) err "无效选项" ;;
    esac
}

# ── Entry ──────────────────────────────────────────────────
# 无参数时行为与旧版完全一致（root 检查 + 交互菜单）；带参数时走非交互命令。
if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
