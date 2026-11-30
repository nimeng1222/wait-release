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
INSTALL_DIR="/opt/wait-monitor"
DATA_DIR="/opt/wait-monitor"
SERVICE_NAME="wait-monitor"
BINARY_PATH="$INSTALL_DIR/wait-monitor"
DEFAULT_PORT="25774"
LISTEN_PORT=""
DEFAULT_RELEASE_REPO_URL="https://github.com/nimeng1222/wait-release/releases"
RELEASE_REPO_URL="${WAIT_MAIN_RELEASE_REPO_URL:-$DEFAULT_RELEASE_REPO_URL}"
RELEASE_VERSION="${WAIT_MAIN_RELEASE_VERSION:-}"
RELEASE_PUBKEY_PEM='-----BEGIN PUBLIC KEY-----
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE29f9FZIEMzvfTiaJGd6zPgpOZnIL
jndWyXnh3jM+TWNVvBarlcPGAEDxmIQAAYel8QIDJgzIs7xSKE9oLtvmmg==
-----END PUBLIC KEY-----'
SERVICE_USER="wait-monitor"
SERVICE_GROUP="wait-monitor"
RUNTIME_USER="root"
RUNTIME_GROUP="root"
SERVICE_DATA_DIR="${INSTALL_DIR}/data"
TMP_DOWNLOAD_PATH=""
TMP_FILES=()
TMP_DIRS=()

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

if [ -n "$RELEASE_VERSION" ]; then
    RELEASE_LABEL="$RELEASE_VERSION"
else
    RELEASE_LABEL="latest"
fi

# ── Logging helpers ────────────────────────────────────────
info()    { echo -e "${NC}$1${NC}"; }
ok()      { echo -e "${GREEN}  ✓  $1${NC}"; }
warn()    { echo -e "${YELLOW}  ⚠  $1${NC}"; }
err()     { echo -e "${RED}  ✗  $1${NC}" >&2; }
step()    { echo -e "${CYAN}${BOLD}▸${NC} ${BOLD}$1${NC}"; }
divider() { echo -e "${CYAN}──────────────────────────────────────────────────────${NC}"; }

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
    public_key_path="$(mktemp)"
    TMP_FILES+=("$public_key_path")
    printf '%s\n' "$RELEASE_PUBKEY_PEM" > "$public_key_path"
    if ! openssl dgst -sha256 -verify "$public_key_path" -signature "$signature_path" "$file_path" >/dev/null 2>&1; then
        rm -f "$public_key_path"
        err "签名校验失败: ${label}"
        return 1
    fi
    rm -f "$public_key_path"
    ok "ECDSA 签名校验通过"
}

verify_release_signature() {
    local file_path="$1"
    local file_name="$2"
    local signature_path

    signature_path="$(mktemp)"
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

verify_downloaded_release_file() {
    local file_path="$1"
    local file_name="$2"
    local checksums_path
    local expected_hash
    local actual_hash

    checksums_path="$(mktemp)"
    TMP_FILES+=("$checksums_path")
    if ! download_release_checksums "$checksums_path"; then
        rm -f "$checksums_path"
        err "无法下载 SHA256SUMS.txt，拒绝安装未校验二进制"
        return 1
    fi

    expected_hash="$(expected_release_checksum "$checksums_path" "$file_name")"
    rm -f "$checksums_path"

    if [ -z "$expected_hash" ]; then
        err "SHA256SUMS.txt 中未找到 ${file_name} 的校验值"
        return 1
    fi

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

    rm -f "$backup_path"
    cp "$source_path" "$backup_path"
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

    chmod +x "$backup_path"
    printf '%s\n' "$source_hash"
}

restore_backup_verified() {
    local backup_path="$1"
    local destination_path="$2"
    local expected_hash="$3"

    cp "$backup_path" "$destination_path"
    chmod +x "$destination_path"
    if [ -n "$expected_hash" ] && [ "$(sha256_file "$destination_path")" != "$expected_hash" ]; then
        return 1
    fi
}

verify_binary_compatible() {
    local binary_path="$1"
    local verify_output=""
    local verify_status=0
    local verify_dir
    verify_dir="$(mktemp -d "${INSTALL_DIR}/wait.verify.XXXXXX" 2>/dev/null || mktemp -d)"
    TMP_DIRS+=("$verify_dir")
    if command -v timeout >/dev/null 2>&1; then
        verify_output="$(cd "$verify_dir" && WAIT_DB_FILE="${verify_dir}/wait.db" timeout 8s "$binary_path" server -l 127.0.0.1:0 2>&1)" || verify_status=$?
    else
        local out_file="${verify_dir}/verify.log"
        local pid waited=0
        (cd "$verify_dir" && WAIT_DB_FILE="${verify_dir}/wait.db" "$binary_path" server -l 127.0.0.1:0 >"$out_file" 2>&1) &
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
        useradd --system --home-dir "$INSTALL_DIR" --shell /usr/sbin/nologin --user-group "$SERVICE_USER" 2>/dev/null \
            || useradd --system --home "$INSTALL_DIR" --shell /bin/false "$SERVICE_USER" 2>/dev/null \
            || true
    elif command -v adduser >/dev/null 2>&1; then
        adduser --system --home "$INSTALL_DIR" --shell /usr/sbin/nologin "$SERVICE_USER" 2>/dev/null \
            || adduser -S -D -H -h "$INSTALL_DIR" "$SERVICE_USER" 2>/dev/null \
            || true
    fi

    id -u "$SERVICE_USER" >/dev/null 2>&1
}

select_runtime_identity() {
    local port="$1"
    RUNTIME_USER="root"
    RUNTIME_GROUP="root"

    if ! ensure_service_account; then
        warn "无法创建专用服务账号，将继续以 root 运行"
        return
    fi

    # review-2026-07-27 low：这里原来在低端口且没有 setcap 时退回 root 运行。
    #
    # 那道检查是 P0-7 之前的遗留：当时靠给二进制打 setcap 来绑定低端口。现在低端口
    # 走的是 systemd unit 里的 AmbientCapabilities=CAP_NET_BIND_SERVICE（见
    # needs_net_bind_capability），跟本机有没有 setcap 这个命令完全无关 —— 而最小化
    # 镜像通常不带 libcap 工具，于是这些机器白白继续以 root 跑，拿不到 P0-7 的收益。
    RUNTIME_USER="$SERVICE_USER"
    RUNTIME_GROUP="$(id -gn "$RUNTIME_USER" 2>/dev/null || printf '%s' "$SERVICE_GROUP")"
}

prepare_runtime_paths() {
    mkdir -p "$INSTALL_DIR" "$SERVICE_DATA_DIR"
    if [ "$RUNTIME_USER" != "root" ]; then
        # 运行用户非 root：必须让它对 INSTALL_DIR 有进入权限，
        # 否则 systemd 的 WorkingDirectory 会因 EACCES 直接退出 (status=200/CHDIR)。
        chown "$RUNTIME_USER:$RUNTIME_GROUP" "$INSTALL_DIR"
        chmod 750 "$INSTALL_DIR"
        chown -R "$RUNTIME_USER:$RUNTIME_GROUP" "$SERVICE_DATA_DIR"
        chmod 750 "$SERVICE_DATA_DIR"
    else
        chmod 700 "$INSTALL_DIR"
    fi
}

current_service_file() {
    echo "/etc/systemd/system/${SERVICE_NAME}.service"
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

# render_ambient_caps_directives 生成 unit 里的能力相关指令（不需要时输出空串）。
render_ambient_caps_directives() {
    local port="$1"
    if needs_net_bind_capability "$port"; then
        printf 'AmbientCapabilities=CAP_NET_BIND_SERVICE\nCapabilityBoundingSet=CAP_NET_BIND_SERVICE\n'
    fi
}

# ── Root & systemd checks ──────────────────────────────────
check_root() {
    if [ "$EUID" -ne 0 ]; then
        err "请使用 root 权限运行此脚本"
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
    [ -f "$BINARY_PATH" ]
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

    step "创建目录..."
    select_runtime_identity "$LISTEN_PORT"
    mkdir -p "$INSTALL_DIR" "$DATA_DIR"
    prepare_runtime_paths
    ok "$INSTALL_DIR"

    local file_name="wait-linux-${arch}"
    local download_url
    download_url="$(build_download_url "$file_name")"

    step "下载二进制文件..."
    TMP_DOWNLOAD_PATH="$(mktemp "$INSTALL_DIR/wait.download.XXXXXX")"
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

    chmod +x "$TMP_DOWNLOAD_PATH"

    step "验证二进制兼容性..."
    if ! verify_binary_compatible "$TMP_DOWNLOAD_PATH"; then
        echo
        err "二进制文件不兼容：检测到 CGO_ENABLED=0 构建，go-sqlite3 无法工作"
        err "请重新下载最新 release：$RELEASE_REPO_URL/latest"
        err "如问题持续，请到 GitHub 提 issue：https://github.com/nimeng1222/wait-monitor/issues"
        return 1
    fi
    ok "二进制验证通过"

    install -m 755 "$TMP_DOWNLOAD_PATH" "$BINARY_PATH"
    rm -f "$TMP_DOWNLOAD_PATH"
    TMP_DOWNLOAD_PATH=""
    ok "下载完成"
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
    systemctl enable ${SERVICE_NAME}.service
    systemctl start ${SERVICE_NAME}.service
    ok "服务已注册并启动"

    if systemctl is-active --quiet ${SERVICE_NAME}.service; then
        ok "wait-monitor 运行中"
        echo
        step "获取初始密码..."
        sleep 5
        local credential_file="${DATA_DIR}/data/initial-admin-credentials.json"
        local username=""
        local password=""
        if [ -f "$credential_file" ]; then
            username=$(sed -n 's/.*"username":[[:space:]]*"\([^"]*\)".*/\1/p' "$credential_file" 2>/dev/null | head -n 1 || true)
            password=$(sed -n 's/.*"password":[[:space:]]*"\([^"]*\)".*/\1/p' "$credential_file" 2>/dev/null | head -n 1 || true)
        fi
        if [ -z "$password" ]; then
            warn "未能读取初始凭据文件，请检查 ${credential_file}"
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
# 只放开 data/ 会让还原在最后一步失败。
# review-2026-07-26 P1-10
create_systemd_service() {
    local port="$1"
    local service_file="/etc/systemd/system/${SERVICE_NAME}.service"
    # 低端口需要的能力由 systemd 授予（见 render_ambient_caps_directives 的注释）。
    local AMBIENT_CAPS_DIRECTIVES
    # $( ) 会吃掉结尾换行，而这里的结尾换行是有意义的（它把最后一条指令和
    # 下一行的 PrivateTmp= 分开）。补一个哨兵字符再去掉，保住换行。
    AMBIENT_CAPS_DIRECTIVES="$(render_ambient_caps_directives "$port"; printf x)"
    AMBIENT_CAPS_DIRECTIVES="${AMBIENT_CAPS_DIRECTIVES%x}"
    rm -f "$(systemd_security_dropin_path 2>/dev/null || true)"
    cat > "$service_file" << EOF
[Unit]
Description=Wait Monitor Service
After=network.target

[Service]
Type=simple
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
ReadWritePaths=${DATA_DIR}

[Install]
WantedBy=multi-user.target
EOF
    ok "systemd 服务文件已创建"
}

systemd_security_dropin_path() {
    echo "/etc/systemd/system/${SERVICE_NAME}.service.d/20-wait-security.conf"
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
ReadWritePaths=${writable_path}
EOF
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

    if ! stop_service_quickly; then
        return 1
    fi

    local backup_path="${BINARY_PATH}.backup"
    local backup_hash
    backup_hash="$(copy_backup_verified "$BINARY_PATH" "$backup_path")" || {
        err "备份当前二进制失败，已中止升级"
        systemctl start ${SERVICE_NAME}.service
        return 1
    }
    local current_port
    local current_working_directory
    local configured_user
    local configured_group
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
    prepare_runtime_paths

    local arch
    arch="$(detect_arch)"
    local file_name="wait-linux-${arch}"
    local download_url
    download_url="$(build_download_url "$file_name")"

    step "下载最新版本..."
    TMP_DOWNLOAD_PATH="$(mktemp "$INSTALL_DIR/wait.download.XXXXXX")"
    if ! download_release_asset "$download_url" "$TMP_DOWNLOAD_PATH"; then
        err "下载失败，正在恢复"
        restore_backup_verified "$backup_path" "$BINARY_PATH" "$backup_hash" || err "恢复备份校验失败，请手动检查 ${backup_path}"
        configure_binary_runtime_privileges "$current_port" || true
        systemctl start ${SERVICE_NAME}.service
        return 1
    fi
    if ! verify_downloaded_release_file "$TMP_DOWNLOAD_PATH" "$file_name"; then
        err "新二进制校验失败，恢复备份并终止"
        restore_backup_verified "$backup_path" "$BINARY_PATH" "$backup_hash" || err "恢复备份校验失败，请手动检查 ${backup_path}"
        configure_binary_runtime_privileges "$current_port" || true
        systemctl start ${SERVICE_NAME}.service
        return 1
    fi
    chmod +x "$TMP_DOWNLOAD_PATH"
    ok "下载完成"

    step "验证二进制兼容性..."
    if ! verify_binary_compatible "$TMP_DOWNLOAD_PATH"; then
        err "二进制文件不兼容，恢复备份并终止"
        restore_backup_verified "$backup_path" "$BINARY_PATH" "$backup_hash" || err "恢复备份校验失败，请手动检查 ${backup_path}"
        configure_binary_runtime_privileges "$current_port" || true
        systemctl start ${SERVICE_NAME}.service
        return 1
    fi
    ok "二进制验证通过"
    install -m 755 "$TMP_DOWNLOAD_PATH" "$BINARY_PATH"
    rm -f "$TMP_DOWNLOAD_PATH"
    TMP_DOWNLOAD_PATH=""
    # configure_binary_runtime_privileges 现在只做幂等的 setcap -r 清理，不会失败，
    # 原来的失败回滚分支已删除（review-2026-07-27 清理）。
    configure_binary_runtime_privileges "$current_port"

    # 保留管理员维护的主 unit（bind 地址、Group、Environment、ExecStart flags 等），
    # 仅用 drop-in 增加本项目负责的安全项。失败回滚时 drop-in 也必须恢复。
    local security_dropin
    local security_dropin_backup=""
    security_dropin="$(systemd_security_dropin_path)"
    if [ -f "$security_dropin" ]; then
        security_dropin_backup="${security_dropin}.upgrade-backup"
        cp -p "$security_dropin" "$security_dropin_backup"
    fi
    create_systemd_security_dropin "$current_port" "$current_working_directory"
    systemctl daemon-reload

    systemctl start ${SERVICE_NAME}.service
    if systemctl is-active --quiet ${SERVICE_NAME}.service; then
        ok "wait-monitor 升级成功"
        rm -f "$backup_path"
    else
        err "服务升级后未能启动"
        warn "正在回滚到备份版本..."
        restore_backup_verified "$backup_path" "$BINARY_PATH" "$backup_hash" || err "恢复备份校验失败，请手动检查 ${backup_path}"
        if [ -n "$security_dropin_backup" ] && [ -f "$security_dropin_backup" ]; then
            mv -f "$security_dropin_backup" "$security_dropin"
        else
            rm -f "$security_dropin"
        fi
        systemctl daemon-reload
        configure_binary_runtime_privileges "$current_port" || true
        systemctl start ${SERVICE_NAME}.service || true
        return 1
    fi
    if [ -n "$security_dropin_backup" ]; then
        rm -f "$security_dropin_backup"
    fi
}

# ── Uninstall ──────────────────────────────────────────────
uninstall_wait() {
    echo
    step "卸载 wait-monitor"
    echo

    if ! is_installed; then
        warn "wait-monitor 未安装"
        echo
        return 0
    fi

    printf '  %b确认删除 wait-monitor？%b (Y/n): ' "$RED" "$NC"
    read -r confirm
    if [[ $confirm =~ ^[Nn]$ ]]; then
        info "  已取消"
        echo
        return 0
    fi

    if check_systemd; then
        systemctl stop "${SERVICE_NAME}.service" >/dev/null 2>&1 || true
        systemctl disable "${SERVICE_NAME}.service" >/dev/null 2>&1 || true
        rm -f "/etc/systemd/system/${SERVICE_NAME}.service"
        rm -f "$(systemd_security_dropin_path)"
        rmdir "/etc/systemd/system/${SERVICE_NAME}.service.d" 2>/dev/null || true
        systemctl daemon-reload
        ok "systemd 服务已移除"
    fi

    rm -f "$BINARY_PATH"
    ok "二进制文件已删除"
    rmdir "$INSTALL_DIR" 2>/dev/null || warn "数据目录 $INSTALL_DIR 不为空，已保留"

    echo
    ok "wait-monitor 卸载完成"
    info "  数据文件保留在 ${CYAN}$DATA_DIR${NC}"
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
    journalctl -u ${SERVICE_NAME} -f --no-pager
}

restart_service() {
    if ! is_installed; then err "wait-monitor 未安装"; return; fi
    if ! check_systemd; then err "未检测到 systemd"; return; fi
    step "重启 wait-monitor 服务..."
    systemctl restart ${SERVICE_NAME}.service
    if systemctl is-active --quiet ${SERVICE_NAME}.service; then
        ok "服务已重启"
    else
        err "重启失败"
    fi
}

stop_service() {
    if ! is_installed; then err "wait-monitor 未安装"; return; fi
    if ! check_systemd; then err "未检测到 systemd"; return; fi
    step "停止 wait-monitor 服务..."
    systemctl stop ${SERVICE_NAME}.service
    ok "服务已停止"
}

# ── Uninstall agent ────────────────────────────────────────
# Agent 卸载唯一入口是 canonical 的 install-agent.sh --uninstall（无痕卸载：systemd
# unit、安装目录整体、老版本残留的状态/配置目录、系统用户 wait-agent，并 rotate
# journald 日志）。本脚本不维护第二份卸载实现。
#
# 安全边界（P0-2）：严禁直接执行 /opt/wait/install-agent.sh 等位于非特权 wait-agent
# 可写目录中的未验签脚本（否则被攻陷的 wait-agent 可提权为 root）。
#   - 默认路径：下载 install-agent.sh 与 install-agent.sh.sig 到 0700 临时目录，
#     使用内置 RELEASE_PUBKEY_PEM 完成 ECDSA P-256 验签后再以 root 执行。
#   - 显式覆盖 WAIT_AGENT_INSTALLER：强制校验目标为 root(uid=0) 所有、非符号链接、
#     非组/全局可写的常规文件，且同路径 .sig 验签通过，否则一律拒绝。
# review-2026-10-05 / P0-2

VERIFIED_AGENT_INSTALLER=""

file_uid() {
    stat -c '%u' "$1" 2>/dev/null || stat -f '%u' "$1" 2>/dev/null
}

file_perm_octal() {
    stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1" 2>/dev/null
}

verify_local_agent_installer() {
    local installer="$1"
    local owner_uid perm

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
    if ! verify_file_with_local_signature "$installer" "${installer}.sig" "$installer"; then
        err "拒绝执行未通过 ECDSA 签名校验的本地卸载脚本: $installer"
        return 1
    fi
}

download_verified_agent_installer() {
    local old_umask tmp_dir tmp_installer tmp_sig
    local installer_url sig_url

    VERIFIED_AGENT_INSTALLER=""
    old_umask="$(umask)"
    umask 077
    tmp_dir="$(mktemp -d "${TMPDIR:-/tmp}/wait-agent-uninstall.XXXXXX")"
    umask "$old_umask"
    chmod 700 "$tmp_dir"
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
    info "  请手动下载并完成 ECDSA 签名校验后再执行无痕卸载："
    info "    ${CYAN}curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fL -o install-agent.sh \\${NC}"
    info "        ${CYAN}${installer_url}${NC}"
    info "    ${CYAN}curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fL -o install-agent.sh.sig \\${NC}"
    info "        ${CYAN}${sig_url}${NC}"
    info "    ${CYAN}curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fL -o RELEASE_PUBKEY.pem \\${NC}"
    info "        ${CYAN}${pubkey_url}${NC}"
    info "    ${CYAN}openssl dgst -sha256 -verify RELEASE_PUBKEY.pem -signature install-agent.sh.sig install-agent.sh${NC}"
    info "    ${CYAN}sudo bash install-agent.sh --uninstall${NC}"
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
        step "使用已验签的本地 canonical 卸载入口: $installer"
        bash "$installer" --uninstall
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
    info "  ${BOLD}9)${NC}  退出"
    echo

    read -r -p "  选择 [1-9]: " choice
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
        9) exit 0 ;;
        *) err "无效选项" ;;
    esac
}

# ── Entry ──────────────────────────────────────────────────
if [[ -z "${BASH_SOURCE[0]:-}" || "${BASH_SOURCE[0]}" == "$0" ]]; then
    check_root
    main_menu
fi
