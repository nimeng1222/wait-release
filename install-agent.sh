#!/usr/bin/env bash
set -Eeuo pipefail

# Wait Agent canonical installer used by the admin panel and release assets.

RED='\033[0;31m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
NC='\033[0m'

RELEASE_REPO_URL="${WAIT_AGENT_RELEASE_REPO_URL:-https://github.com/nimeng1222/wait-release/releases}"
ALLOW_UNSAFE_SKIP="${WAIT_ALLOW_UNSAFE_SKIP:-0}"
SKIP_CHECKSUM_VERIFY="${WAIT_AGENT_SKIP_CHECKSUM:-0}"
SKIP_SIGNATURE_VERIFY="${WAIT_AGENT_SKIP_SIGNATURE:-0}"
INSTALLER_TEST_MODE="${WAIT_AGENT_INSTALLER_TEST_MODE:-0}"
RELEASE_PUBKEY_PEM='-----BEGIN PUBLIC KEY-----
MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAE29f9FZIEMzvfTiaJGd6zPgpOZnIL
jndWyXnh3jM+TWNVvBarlcPGAEDxmIQAAYel8QIDJgzIs7xSKE9oLtvmmg==
-----END PUBLIC KEY-----'

SYSTEMD_DIR="/etc/systemd/system"
PROC_ROOT="/proc"
# 老版本部署残留目录：老 agent 的 netstatic 状态/配置目录（含 net_static.json）。
# 仅在卸载时删除，安装流程不再创建任何 /var/lib、/etc 目录。
AGENT_DATA_DIR="/var/lib/wait-agent"
LEGACY_ETC_DIR="/etc/wait-agent"
HEALTH_ATTEMPTS=15
HEALTH_POLL_INTERVAL=1
if [[ "$INSTALLER_TEST_MODE" == "1" ]]; then
    SYSTEMD_DIR="${WAIT_AGENT_INSTALLER_SYSTEMD_DIR:-$SYSTEMD_DIR}"
    PROC_ROOT="${WAIT_AGENT_INSTALLER_PROC_ROOT:-$PROC_ROOT}"
    AGENT_DATA_DIR="${WAIT_AGENT_INSTALLER_AGENT_DATA_DIR:-$AGENT_DATA_DIR}"
    LEGACY_ETC_DIR="${WAIT_AGENT_INSTALLER_LEGACY_ETC_DIR:-$LEGACY_ETC_DIR}"
    HEALTH_ATTEMPTS="${WAIT_AGENT_INSTALLER_HEALTH_ATTEMPTS:-$HEALTH_ATTEMPTS}"
    HEALTH_POLL_INTERVAL="${WAIT_AGENT_INSTALLER_HEALTH_POLL_INTERVAL:-$HEALTH_POLL_INTERVAL}"
elif [[ "$INSTALLER_TEST_MODE" != "0" ]]; then
    printf '[ERROR] WAIT_AGENT_INSTALLER_TEST_MODE must be 0 or 1\n' >&2
    exit 1
fi

log_info()  { echo -e "${NC}$1"; }
log_ok()    { echo -e "${GREEN}  ✓  $1${NC}"; }
log_err()   { echo -e "${RED}  ✗  $1${NC}" >&2; }
log_step()  { echo -e "${CYAN}▸  ${NC}$1"; }

usage() {
    cat << EOF
用法:
  $0 --endpoint <URL> (--token <TOKEN> | --token-stdin) [--install-dir <DIR>] [--install-service-name <NAME>]
  $0 --uninstall [--install-dir <DIR>] [--install-service-name <NAME>]

卸载说明:
  远程卸载通道已移除，--uninstall 是唯一的卸载入口，必须登录到节点本地以 root 执行。
  自定义安装参数时须与安装时一致（--install-dir / --install-service-name）。
  卸载会移除 systemd unit、安装目录整体（二进制、env、自更新产物）、老版本残留目录
  （/var/lib/wait-agent、/etc/wait-agent）、系统用户 wait-agent，并 rotate journald 日志。
EOF
}

TMP_DOWNLOAD_PATH=""
TMP_TARGET_MANIFEST_PATH=""
TMP_ENV_PATH=""
TMP_SERVICE_PATH=""
TMP_FILES=()
BINARY_BACKUP_PATH=""
ENV_BACKUP_PATH=""
SERVICE_BACKUP_PATH=""
AGENT_PATH=""
ENV_FILE=""
SERVICE_FILE=""
SERVICE_UNIT=""
EXPECTED_BINARY_HASH=""
HAD_BINARY=0
HAD_ENV=0
HAD_SERVICE=0
WAS_ACTIVE=0
WAS_ENABLED=0
COMMIT_STARTED=0
INSTALL_SUCCEEDED=0
ROLLBACK_DONE=0
INSTALL_DIR_CREATED=0
INSTALL_DIR_MODIFIED=0
INSTALL_DIR_ORIG_OWNER=""
INSTALL_DIR_ORIG_MODE=""
CHOWNED_STATE_FILES=()
CHOWNED_STATE_OWNERS=()
AGENT_PROCESSES_REMAIN=0

remove_if_set() {
    local path="$1"
    if [[ -n "$path" ]]; then
        rm -f "$path"
    fi
}

track_tmp_file() {
    TMP_FILES+=("$1")
}

stat_owner() {
    local path="$1"
    stat -c '%u:%g' "$path" 2>/dev/null || stat -f '%u:%g' "$path" 2>/dev/null
}

stat_mode() {
    local path="$1"
    stat -c '%a' "$path" 2>/dev/null || stat -f '%Lp' "$path" 2>/dev/null
}

restore_install_dir_metadata() {
    local i
    for ((i = ${#CHOWNED_STATE_FILES[@]} - 1; i >= 0; i--)); do
        if [[ -e "${CHOWNED_STATE_FILES[$i]}" && ! -L "${CHOWNED_STATE_FILES[$i]}" && -n "${CHOWNED_STATE_OWNERS[$i]}" ]]; then
            chown "${CHOWNED_STATE_OWNERS[$i]}" "${CHOWNED_STATE_FILES[$i]}" >/dev/null 2>&1 || return 1
        fi
    done
    if [[ "$INSTALL_DIR_CREATED" != "1" && "$INSTALL_DIR_MODIFIED" == "1" && -d "$INSTALL_DIR" ]]; then
        if [[ -n "$INSTALL_DIR_ORIG_OWNER" ]]; then
            chown "$INSTALL_DIR_ORIG_OWNER" "$INSTALL_DIR" >/dev/null 2>&1 || return 1
        fi
        if [[ -n "$INSTALL_DIR_ORIG_MODE" ]]; then
            chmod "$INSTALL_DIR_ORIG_MODE" "$INSTALL_DIR" >/dev/null 2>&1 || return 1
        fi
    fi
}

restore_file() {
    local backup_path="$1"
    local target_path="$2"
    local existed="$3"

    if [[ "$existed" == "1" ]]; then
        if [[ -z "$backup_path" || ! -f "$backup_path" ]]; then
            log_err "回滚文件缺失: $target_path"
            return 1
        fi
        mv -f "$backup_path" "$target_path"
        return
    fi
    rm -f "$target_path"
}

rollback_installation() {
    local failed=0

    if [[ "$COMMIT_STARTED" != "1" || "$ROLLBACK_DONE" == "1" ]]; then
        return 0
    fi

    log_err "安装健康检查失败，正在恢复旧版本"
    set +e
    systemctl stop "$SERVICE_UNIT" >/dev/null 2>&1
    restore_file "$BINARY_BACKUP_PATH" "$AGENT_PATH" "$HAD_BINARY" || failed=1
    restore_file "$ENV_BACKUP_PATH" "$ENV_FILE" "$HAD_ENV" || failed=1
    restore_file "$SERVICE_BACKUP_PATH" "$SERVICE_FILE" "$HAD_SERVICE" || failed=1
    restore_install_dir_metadata || failed=1
    systemctl daemon-reload >/dev/null 2>&1 || failed=1

    if [[ "$WAS_ENABLED" == "1" ]]; then
        systemctl enable "$SERVICE_UNIT" >/dev/null 2>&1 || failed=1
    else
        systemctl disable "$SERVICE_UNIT" >/dev/null 2>&1 || true
    fi
    if [[ "$WAS_ACTIVE" == "1" ]]; then
        systemctl restart "$SERVICE_UNIT" >/dev/null 2>&1 || failed=1
        systemctl is-active --quiet "$SERVICE_UNIT" || failed=1
    else
        systemctl stop "$SERVICE_UNIT" >/dev/null 2>&1 || true
    fi
    set -e

    if [[ "$failed" == "0" ]]; then
        ROLLBACK_DONE=1
        log_ok "已恢复安装前的二进制、配置和服务状态"
        return 0
    fi
    log_err "自动回滚未完整成功；已保留 rollback 文件供人工恢复"
    return 1
}

cleanup() {
    local status=$?
    trap - EXIT INT TERM

    if [[ "$COMMIT_STARTED" == "1" && "$INSTALL_SUCCEEDED" != "1" && "$ROLLBACK_DONE" != "1" ]]; then
        rollback_installation || status=1
    elif [[ "$INSTALL_SUCCEEDED" != "1" && "$ROLLBACK_DONE" != "1" && "$INSTALL_DIR_CREATED" != "1" && "$INSTALL_DIR_MODIFIED" == "1" ]]; then
        restore_install_dir_metadata || true
    fi

    remove_if_set "$TMP_DOWNLOAD_PATH"
    remove_if_set "$TMP_TARGET_MANIFEST_PATH"
    remove_if_set "$TMP_ENV_PATH"
    remove_if_set "$TMP_SERVICE_PATH"
    local tmp_file
    for tmp_file in "${TMP_FILES[@]+"${TMP_FILES[@]}"}"; do
        remove_if_set "$tmp_file"
    done
    if [[ "$COMMIT_STARTED" != "1" || "$INSTALL_SUCCEEDED" == "1" || "$ROLLBACK_DONE" == "1" ]]; then
        remove_if_set "$BINARY_BACKUP_PATH"
        remove_if_set "$ENV_BACKUP_PATH"
        remove_if_set "$SERVICE_BACKUP_PATH"
    fi
    if [[ "$INSTALL_DIR_CREATED" == "1" && "$INSTALL_SUCCEEDED" != "1" ]]; then
        rmdir "$INSTALL_DIR" >/dev/null 2>&1 || true
    fi

    exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ "${WAIT_AGENT_SKIP_CHECKSUM:-}" == "1" ]]; then
    log_err "WAIT_AGENT_SKIP_CHECKSUM 已弃用，且只跳过 checksum。"
    if [[ "$ALLOW_UNSAFE_SKIP" != "1" ]]; then
        log_err "未同时设置 WAIT_ALLOW_UNSAFE_SKIP=1，拒绝跳过校验。"
        exit 1
    fi
fi

require_value() {
    local option="$1"
    local remaining="$2"
    if [[ "$remaining" -lt 2 ]]; then
        log_err "参数缺少值: $option"
        exit 1
    fi
}

# Normalize before either installation or removal, and reject symlinked path
# components rather than following them into another tree. review-2026-10-23 R01
normalize_install_dir() {
    local input="$1" component lexical="" normalized=""
    local components
    IFS='/' read -r -a components <<< "$input"
    for component in "${components[@]}"; do
        case "$component" in
            ''|.) continue ;;
            ..) lexical="${lexical%/*}"; continue ;;
        esac
        lexical="${lexical}/${component}"
    done
    lexical="${lexical:-/}"
    case "$lexical" in
        /home|/home/*|/root|/root/*)
            log_err "安装目录不能位于受保护路径 /home 或 /root 下（与 systemd ProtectHome=true 冲突），请改用 /opt/wait 等路径: $lexical"
            return 1
            ;;
    esac
    for component in "${components[@]}"; do
        case "$component" in
            ''|.) continue ;;
            ..) normalized="${normalized%/*}"; continue ;;
        esac
        normalized="${normalized}/${component}"
        if [[ -L "$normalized" ]]; then
            log_err "安装目录不能包含符号链接: $normalized"
            return 1
        fi
    done
    normalized="${normalized:-/}"
    case "$normalized" in
        / | /bin | /boot | /dev | /etc | /home | /lib | /lib32 | /lib64 | /media | /mnt | /opt | /proc | /root | /run | /sbin | /srv | /sys | /tmp | /usr | /usr/local | /var | /var/lib | /var/log)
            log_err "拒绝整目录删除受保护路径: $normalized"
            return 1
            ;;
    esac
    printf '%s\n' "$normalized"
}

validate_inputs() {
    if [[ "$RELEASE_REPO_URL" != https://* ]]; then
        log_err "Release 地址必须使用 HTTPS"
        return 1
    fi
    if [[ "$INSTALL_DIR" != /* || "$INSTALL_DIR" == "/" ]]; then
        log_err "安装目录必须是安全的绝对路径"
        return 1
    fi
    if [[ "$INSTALL_DIR" == *'%'* || "$INSTALL_DIR" == *'"'* || "$INSTALL_DIR" == *"'"* || "$INSTALL_DIR" == *\\* || "$INSTALL_DIR" =~ [[:space:][:cntrl:]] ]]; then
        log_err "安装目录不能包含空白字符、引号、反斜杠、% 或控制字符"
        return 1
    fi
    INSTALL_DIR="$(normalize_install_dir "$INSTALL_DIR")" || return 1
    if [[ ! "$SERVICE_NAME" =~ ^[A-Za-z0-9_.@-]+$ || "$SERVICE_NAME" == "." || "$SERVICE_NAME" == ".." || "$SERVICE_NAME" == *..* ]]; then
        log_err "服务名只能包含字母、数字、点、下划线、@ 和连字符，且不能包含 .. 或空白/特殊字符"
        return 1
    fi
    if [[ "$ENDPOINT" == *$'\n'* || "$ENDPOINT" == *$'\r'* || "$TOKEN" == *$'\n'* || "$TOKEN" == *$'\r'* ]]; then
        log_err "endpoint/token 不能包含换行符"
        return 1
    fi
    if [[ ! "$HEALTH_ATTEMPTS" =~ ^[1-9][0-9]*$ ]]; then
        log_err "健康检查次数无效"
        return 1
    fi
    if [[ ! "$HEALTH_POLL_INTERVAL" =~ ^([0-9]+([.][0-9]+)?)$ ]]; then
        log_err "健康检查间隔无效"
        return 1
    fi
}

preflight() {
    if [[ "$INSTALLER_TEST_MODE" != "1" && "$EUID" -ne 0 ]]; then
        log_err "请使用 root 运行安装器"
        return 1
    fi
    if [[ "$(uname -s)" != "Linux" ]]; then
        log_err "仅支持 Linux"
        return 1
    fi
    for command_name in curl openssl awk systemctl install tr cp mv sleep find; do
        if ! command -v "$command_name" >/dev/null 2>&1; then
            log_err "缺少命令: $command_name"
            return 1
        fi
    done
    if ! systemctl list-units --no-legend --no-pager >/dev/null 2>&1; then
        log_err "需要正在运行的 systemd"
        return 1
    fi
    if [[ ! -d "$SYSTEMD_DIR" ]]; then
        log_err "systemd unit 目录不存在: $SYSTEMD_DIR"
        return 1
    fi
}

ensure_agent_account() {
    if [[ "$INSTALLER_TEST_MODE" == "1" ]]; then
        RUNTIME_USER="${WAIT_AGENT_INSTALLER_RUNTIME_USER:-root}"
        RUNTIME_GROUP="${WAIT_AGENT_INSTALLER_RUNTIME_GROUP:-root}"
        return 0
    fi
    if id -u "$AGENT_USER" >/dev/null 2>&1; then
        return 0
    fi
    if command -v useradd >/dev/null 2>&1; then
        useradd --system --home-dir "$INSTALL_DIR" --shell /usr/sbin/nologin --user-group "$AGENT_USER" 2>/dev/null \
            || useradd --system --home "$INSTALL_DIR" --shell /bin/false "$AGENT_USER" 2>/dev/null \
            || true
    elif command -v adduser >/dev/null 2>&1; then
        adduser --system --home "$INSTALL_DIR" --shell /usr/sbin/nologin "$AGENT_USER" 2>/dev/null \
            || adduser -S -D -H -h "$INSTALL_DIR" "$AGENT_USER" 2>/dev/null \
            || true
    fi
    id -u "$AGENT_USER" >/dev/null 2>&1
}

select_runtime_identity() {
    RUNTIME_USER="root"
    RUNTIME_GROUP="root"
    if ensure_agent_account; then
        if [[ "$INSTALLER_TEST_MODE" != "1" ]]; then
            RUNTIME_USER="$AGENT_USER"
            RUNTIME_GROUP="$(id -gn "$AGENT_USER" 2>/dev/null || printf '%s' "$AGENT_USER")"
        fi
        return
    fi
    log_err "无法创建专用服务账号，将继续以 root 运行"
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
    openssl dgst -sha256 "$file_path" | awk '{print $NF}'
}

build_release_asset_url() {
    local asset_name="$1"
    printf '%s/latest/download/%s\n' "${RELEASE_REPO_URL%/}" "$asset_name"
}

download_release_asset() {
    local url="$1"
    local output_path="$2"
    local max_bytes="${3:-268435456}"
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 \
        --fail --location --silent --show-error \
        --connect-timeout 10 --max-time 180 --max-filesize "$max_bytes" \
        --output "$output_path" "$url"
}

download_release_checksum_sidecar() {
    local binary_name="$1"
    local checksum_path="$2"
    download_release_asset "$(build_release_asset_url "${binary_name}.sha256")" "$checksum_path" 4096
}

download_release_signature_sidecar() {
    local binary_name="$1"
    local signature_path="$2"
    download_release_asset "$(build_release_asset_url "${binary_name}.sig")" "$signature_path" 65536
}

verify_release_signature() {
    local file_path="$1"
    local file_name="$2"
    local signature_path public_key_path

    signature_path="$(mktemp)"
    track_tmp_file "$signature_path"
    if ! download_release_signature_sidecar "$file_name" "$signature_path"; then
        rm -f "$signature_path"
        log_err "无法下载 ${file_name}.sig，拒绝安装未签名二进制"
        return 1
    fi
    public_key_path="$(mktemp)"
    track_tmp_file "$public_key_path"
    printf '%s\n' "$RELEASE_PUBKEY_PEM" > "$public_key_path"
    if ! openssl dgst -sha256 -verify "$public_key_path" -signature "$signature_path" "$file_path" >/dev/null 2>&1; then
        rm -f "$signature_path" "$public_key_path"
        log_err "签名校验失败: ${file_name}"
        return 1
    fi
    rm -f "$signature_path" "$public_key_path"
    log_ok "ECDSA 签名校验通过"
}

select_release_binary_from_manifest() {
    local target_os="$1"
    local target_arch="$2"

    awk -F '\t' -v target_os="$target_os" -v target_arch="$target_arch" '
        BEGIN {
            expected_header = "schema\tos\tarch\tfilename\tci\tpublish\tinstaller\tself_update"
        }
        NR == 1 {
            if ($0 != expected_header) {
                print "invalid target manifest header" > "/dev/stderr"
                invalid = 1
                exit
            }
            next
        }
        {
            if (index($0, "\r") != 0 || NF != 8) {
                print "invalid field count in target manifest row " NR > "/dev/stderr"
                invalid = 1
                exit
            }
            if ($1 != "wait-agent-targets/v1" || $2 !~ /^[a-z0-9]+$/ ||
                $3 !~ /^[a-z0-9]+$/ || $4 !~ /^[A-Za-z0-9._-]+$/) {
                print "invalid target manifest row " NR > "/dev/stderr"
                invalid = 1
                exit
            }
            if (($5 != "true" && $5 != "false") ||
                ($6 != "true" && $6 != "false") ||
                ($8 != "true" && $8 != "false") ||
                ($7 != "none" && $7 != "systemd" && $7 != "windows-nssm")) {
                print "invalid target flags in manifest row " NR > "/dev/stderr"
                invalid = 1
                exit
            }
            key = $2 "/" $3
            if (seen_target[key]++ || seen_filename[$4]++) {
                print "duplicate target or filename in manifest row " NR > "/dev/stderr"
                invalid = 1
                exit
            }
            if ($6 == "true" && ($5 != "true" || $7 == "none" || $8 != "true")) {
                print "published target lacks ci/installer/self_update in row " NR > "/dev/stderr"
                invalid = 1
                exit
            }
            if ($2 == target_os && $3 == target_arch && $6 == "true" && $7 == "systemd") {
                selected = $4
                selected_count++
            }
        }
        END {
            if (invalid) {
                exit 1
            }
            if (NR < 2 || selected_count != 1) {
                print "manifest must contain exactly one published systemd target for " target_os "/" target_arch > "/dev/stderr"
                exit 1
            }
            print selected
        }
    ' "$TMP_TARGET_MANIFEST_PATH"
}

download_and_select_release_target() {
    local target_os="$1"
    local target_arch="$2"
    local manifest_name="wait-agent-targets.tsv"
    local selected_binary

    TMP_TARGET_MANIFEST_PATH="$(mktemp)"
    track_tmp_file "$TMP_TARGET_MANIFEST_PATH"
    if ! download_release_asset "$(build_release_asset_url "$manifest_name")" "$TMP_TARGET_MANIFEST_PATH" 262144; then
        log_err "无法下载 ${manifest_name}，拒绝猜测发布资产名称"
        return 1
    fi
    # review-2026-08-18 P2-15: target selection is itself an authorization
    # decision. It is always signature-verified, even when an operator uses the
    # emergency binary checksum/signature bypass.
    if ! verify_release_signature "$TMP_TARGET_MANIFEST_PATH" "$manifest_name"; then
        return 1
    fi
    if ! selected_binary="$(select_release_binary_from_manifest "$target_os" "$target_arch")"; then
        return 1
    fi
    BINARY_NAME="$selected_binary"
}

verify_downloaded_release_file() {
    local file_path="$1"
    local file_name="$2"
    local checksum_path expected_hash actual_hash

    if [[ "$SKIP_SIGNATURE_VERIFY" == "1" ]]; then
        if [[ "$ALLOW_UNSAFE_SKIP" != "1" ]]; then
            log_err "拒绝跳过 ECDSA 签名校验"
            return 1
        fi
        log_err "高危: 已跳过 ECDSA 签名校验"
    elif ! verify_release_signature "$file_path" "$file_name"; then
        return 1
    fi

    if [[ "$SKIP_CHECKSUM_VERIFY" == "1" ]]; then
        if [[ "$ALLOW_UNSAFE_SKIP" != "1" ]]; then
            log_err "拒绝跳过 SHA-256 校验"
            return 1
        fi
        log_err "高危: 已跳过 SHA-256 校验"
        return 0
    fi

    checksum_path="$(mktemp)"
    track_tmp_file "$checksum_path"
    if ! download_release_checksum_sidecar "$file_name" "$checksum_path"; then
        rm -f "$checksum_path"
        log_err "无法下载 ${file_name}.sha256，拒绝安装"
        return 1
    fi
    expected_hash="$(awk 'NF >= 1 {print $1; exit}' "$checksum_path")"
    rm -f "$checksum_path"
    if [[ ! "$expected_hash" =~ ^[0-9a-fA-F]{64}$ ]]; then
        log_err "${file_name}.sha256 内容无效"
        return 1
    fi
    expected_hash="$(printf '%s' "$expected_hash" | tr 'A-F' 'a-f')"
    actual_hash="$(sha256_file "$file_path")"
    if [[ "$actual_hash" != "$expected_hash" ]]; then
        log_err "SHA-256 校验失败: ${file_name}"
        return 1
    fi
    log_ok "SHA-256 校验通过"
}

quote_environment_value() {
    local value="$1"
    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    printf '"%s"' "$value"
}

quote_unit_value() {
    quote_environment_value "$1"
}

write_staged_environment() {
    TMP_ENV_PATH="$(mktemp "${INSTALL_DIR}/.${SERVICE_NAME}.env.new.XXXXXX")"
    {
        printf 'AGENT_ENDPOINT=%s\n' "$(quote_environment_value "$ENDPOINT")"
        printf 'AGENT_TOKEN=%s\n' "$(quote_environment_value "$TOKEN")"
    } > "$TMP_ENV_PATH"
    chmod 600 "$TMP_ENV_PATH"
}

write_staged_service() {
    TMP_SERVICE_PATH="$(mktemp "${SYSTEMD_DIR}/.${SERVICE_NAME}.service.new.XXXXXX")"
    # 沙箱模型：agent 是纯出站客户端（gRPC/WebSocket 到主控），采集只读 /proc、/sys
    # （gopsutil host.Info、IOCounters 读 /proc/net/dev、温度读 /sys/class/hwmon）。
    # 唯一落盘需求是自更新把 .prev/.pending_update/.update_state.json 写在二进制旁，
    # 因此 ProtectSystem=strict 下 ReadWritePaths 只放开安装目录。
    # 与主控 unit（install-wait.sh create_systemd_service）逐项对照的差异：
    #   - CAP_NET_RAW 仅用于 privileged ICMP，不授予绑低端口等其它能力。
    #     AmbientCapabilities 也覆盖自更新后的普通 exec，不依赖二进制的
    #     setcap 属性（替换文件会丢失该属性）。review-2026-10-23 R04
    #   - 额外收紧（主控 unit 没有的）：RestrictAddressFamilies、RestrictNamespaces、
    #     SystemCallArchitectures=native、MemoryDenyWriteExecute。
    #   - AF_NETLINK 必须保留：Go 标准库 net.Interfaces() 与 gopsutil
    #     net.Connections()（TCP/UDP 连接计数）在 Linux 上走 rtnetlink/inet_diag
    #     netlink 套接字（monitoring/unit/ip.go、monitoring/unit/net.go）。
    #   - MemoryDenyWriteExecute 对 Go 运行时是安全的：Go 不做运行时代码生成（无 JIT），
    #     发布产物为纯 Go 静态二进制（CGO_ENABLED=0），不依赖 W+X 映射。
    #   - 旧指令在极老 systemd 上会被忽略并告警（unit 仍可运行），与主控 unit 的
    #     LockPersonality 等既有指令同样的兼容前提。
    cat > "$TMP_SERVICE_PATH" << EOF
[Unit]
Description=Wait Agent Service
After=network.target

[Service]
Type=simple
EnvironmentFile=-${ENV_FILE}
ExecStart=$(quote_unit_value "$AGENT_PATH")
WorkingDirectory=${INSTALL_DIR}
Restart=always
User=${RUNTIME_USER}
Group=${RUNTIME_GROUP}
UMask=0077
NoNewPrivileges=true
AmbientCapabilities=CAP_NET_RAW
CapabilityBoundingSet=CAP_NET_RAW
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ProtectControlGroups=true
ProtectKernelTunables=true
ProtectKernelModules=true
RestrictSUIDSGID=true
LockPersonality=true
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK
RestrictNamespaces=true
SystemCallArchitectures=native
MemoryDenyWriteExecute=true
ReadWritePaths=$(quote_unit_value "$INSTALL_DIR")

[Install]
WantedBy=multi-user.target
EOF
    chmod 644 "$TMP_SERVICE_PATH"
}

backup_file() {
    local source_path="$1"
    local backup_var="$2"
    local existed_var="$3"
    local backup_path=""

    if [[ -f "$source_path" ]]; then
        backup_path="$(mktemp "${source_path}.rollback.XXXXXX")"
        if ! cp -p "$source_path" "$backup_path"; then
            rm -f "$backup_path"
            return 1
        fi
        printf -v "$backup_var" '%s' "$backup_path"
        printf -v "$existed_var" '%s' 1
    fi
}

process_environment_matches() {
    local pid="$1"
    local environment_path="${PROC_ROOT}/${pid}/environ"
    local entry endpoint_seen=0 token_seen=0

    [[ -r "$environment_path" ]] || return 1
    while IFS= read -r entry; do
        if [[ "$entry" == "AGENT_ENDPOINT=$ENDPOINT" ]]; then
            endpoint_seen=1
        elif [[ "$entry" == "AGENT_TOKEN=$TOKEN" ]]; then
            token_seen=1
        fi
    done < <(tr '\0' '\n' < "$environment_path")
    [[ "$endpoint_seen" == "1" && "$token_seen" == "1" ]]
}

service_health_matches_install() {
    local pid process_hash

    systemctl is-active --quiet "$SERVICE_UNIT" || return 1
    pid="$(systemctl show "$SERVICE_UNIT" --property MainPID --value 2>/dev/null)"
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
    [[ -r "${PROC_ROOT}/${pid}/exe" ]] || return 1
    process_hash="$(sha256_file "${PROC_ROOT}/${pid}/exe")"
    [[ "$process_hash" == "$EXPECTED_BINARY_HASH" ]] || return 1
    process_environment_matches "$pid"
}

wait_for_service_health() {
    local attempt
    for ((attempt = 1; attempt <= HEALTH_ATTEMPTS; attempt++)); do
        if service_health_matches_install; then
            return 0
        fi
        if ((attempt < HEALTH_ATTEMPTS)); then
            sleep "$HEALTH_POLL_INTERVAL"
        fi
    done
    return 1
}

chown_agent_runtime_files() {
    local target orig_owner
    chown "$RUNTIME_USER:$RUNTIME_GROUP" "$INSTALL_DIR" "$AGENT_PATH" || return 1
    for target in \
        "${INSTALL_DIR}/agent.prev" \
        "${INSTALL_DIR}/agent.prev.tmp" \
        "${INSTALL_DIR}/agent.restore.tmp" \
        "${INSTALL_DIR}/agent.pending_update" \
        "${INSTALL_DIR}/agent.update_state.json" \
        "${INSTALL_DIR}/agent.update_state.json.tmp" \
        "${INSTALL_DIR}/agent.failed_update.json" \
        "${INSTALL_DIR}/agent.failed_update.json.tmp" \
        "${INSTALL_DIR}/auto-discovery.json" \
        "${INSTALL_DIR}/net_static.json" \
        "${INSTALL_DIR}/.agent.new" \
        "${INSTALL_DIR}/.agent.old"; do
        if [[ -e "$target" && ! -L "$target" && "$target" != "$ENV_FILE" ]]; then
            orig_owner="$(stat_owner "$target" || true)"
            CHOWNED_STATE_FILES+=("$target")
            CHOWNED_STATE_OWNERS+=("$orig_owner")
            chown "$RUNTIME_USER:$RUNTIME_GROUP" "$target" || return 1
        fi
    done
}

commit_installation() {
    COMMIT_STARTED=1
    mv -f "$TMP_DOWNLOAD_PATH" "$AGENT_PATH" || return 1
    TMP_DOWNLOAD_PATH=""
    mv -f "$TMP_ENV_PATH" "$ENV_FILE" || return 1
    TMP_ENV_PATH=""
    mv -f "$TMP_SERVICE_PATH" "$SERVICE_FILE" || return 1
    TMP_SERVICE_PATH=""

    if [[ "$RUNTIME_USER" != "root" ]]; then
        chown_agent_runtime_files || return 1
    fi
    systemctl daemon-reload || return 1
    systemctl enable "$SERVICE_UNIT" || return 1
    systemctl restart "$SERVICE_UNIT" || return 1
    wait_for_service_health
}

agent_processes_running() {
    # pgrep 缺失或 wait-agent 用户不存在时按"无进程"处理，让文件清理继续；
    # 删除系统账号有独立的更严格判断（见 remove_agent_account）。
    command -v pgrep >/dev/null 2>&1 || return 1
    id -u "$AGENT_USER" >/dev/null 2>&1 || return 1
    pgrep -u "$AGENT_USER" >/dev/null 2>&1
}

wait_for_agent_stop() {
    local attempt
    for ((attempt = 1; attempt <= 5; attempt++)); do
        if ! agent_processes_running; then
            return 0
        fi
        sleep 1
    done
    return 1
}

remove_install_tree() {
    local dir
    dir="$(normalize_install_dir "$1")" || return 1
    rm -rf -- "$dir"
}

# Existing canonical installs have no marker file. Their root-managed unit must
# identify this exact directory, binary, environment and service instance before
# any stop/delete action. An absent installation stays idempotent; an unrelated
# nonempty directory is never recursively removed. review-2026-10-23 R01
validate_uninstall_ownership() {
    local line entry name exec_match=0 work_match=0 env_match=0
    if [[ -L "$SERVICE_FILE" || -L "$ENV_FILE" || -L "$AGENT_PATH" ]]; then
        log_err "拒绝卸载包含符号链接的安装实例"
        return 1
    fi
    if [[ ! -e "$SERVICE_FILE" ]]; then
        if [[ ! -e "$INSTALL_DIR" ]]; then
            return 0
        fi
        if [[ -d "$INSTALL_DIR" && -z "$(find "$INSTALL_DIR" -mindepth 1 -maxdepth 1 -print -quit)" ]]; then
            return 0
        fi
        log_err "无法验证安装目录归属，保留目录与服务: $INSTALL_DIR"
        return 1
    fi
    if [[ ! -f "$SERVICE_FILE" || ( -e "$INSTALL_DIR" && ! -d "$INSTALL_DIR" ) ]]; then
        log_err "安装目录或服务文件类型无效"
        return 1
    fi
    while IFS= read -r line; do
        case "$line" in
            "ExecStart=$(quote_unit_value "$AGENT_PATH")"|"ExecStart=$(quote_unit_value "$AGENT_PATH") "*|"ExecStart=${AGENT_PATH}"|"ExecStart=${AGENT_PATH} "*) exec_match=1 ;;
            "WorkingDirectory=$(quote_unit_value "$INSTALL_DIR")"|"WorkingDirectory=${INSTALL_DIR}") work_match=1 ;;
            "EnvironmentFile=-$(quote_unit_value "$ENV_FILE")"|"EnvironmentFile=$(quote_unit_value "$ENV_FILE")"|"EnvironmentFile=-${ENV_FILE}"|"EnvironmentFile=${ENV_FILE}") env_match=1 ;;
        esac
    done < "$SERVICE_FILE"
    if [[ "$exec_match" != "1" || "$work_match" != "1" || "$env_match" != "1" || ( -d "$INSTALL_DIR" && ! -f "$ENV_FILE" ) ]]; then
        log_err "安装目录与服务实例不匹配，保留目录与服务: $INSTALL_DIR"
        return 1
    fi
    # A matching unit does not make unrelated data in a shared tree disposable.
    # Refuse the whole operation before stopping the service, preserving hub
    # databases/custom files for the operator. review-2026-10-23 R01
    for entry in "$INSTALL_DIR"/* "$INSTALL_DIR"/.[!.]* "$INSTALL_DIR"/..?*; do
        [[ -e "$entry" || -L "$entry" ]] || continue
        name="${entry##*/}"
        if [[ ! -d "$entry" || -L "$entry" ]]; then
            case "$name" in
                agent|"${SERVICE_NAME}.env"|agent.prev|agent.prev.tmp|agent.restore.tmp|agent.pending_update|agent.update_state.json|agent.update_state.json.tmp|agent.failed_update.json|agent.failed_update.json.tmp|auto-discovery.json|.agent.new|.agent.old|net_static.json|install-agent.sh|install-agent.sh.sig|agent.rollback.*|"${SERVICE_NAME}.env.rollback."*|.agent.download.*|".${SERVICE_NAME}.env.new."*)
                    continue
                    ;;
            esac
        fi
        log_err "安装目录包含非 Agent 文件，保留目录与服务: $entry"
        return 1
    done
}

remove_agent_account() {
    if [[ "$INSTALLER_TEST_MODE" == "1" ]]; then
        return 0
    fi
    if ! id -u "$AGENT_USER" >/dev/null 2>&1; then
        return 0
    fi
    if [[ "$AGENT_PROCESSES_REMAIN" == "1" ]]; then
        log_err "仍有 ${AGENT_USER} 用户进程在运行，跳过删除服务账号；处理后可重跑卸载"
        return 1
    fi
    if ! command -v userdel >/dev/null 2>&1; then
        log_err "缺少 userdel 命令，服务账号 $AGENT_USER 未删除"
        return 1
    fi
    if ! userdel "$AGENT_USER" >/dev/null 2>&1; then
        log_err "删除服务账号失败: $AGENT_USER"
        return 1
    fi
    # userdel 通常会一并删除同名主组（--user-group 创建的）；兜底清理残余组。
    if command -v groupdel >/dev/null 2>&1 && getent group "$AGENT_USER" >/dev/null 2>&1; then
        groupdel "$AGENT_USER" >/dev/null 2>&1 || true
    fi
    log_ok "已删除系统用户: $AGENT_USER"
    return 0
}

clean_journal_logs() {
    # 测试模式下跳过真实 journalctl 调用：smoke test 会走完整卸载流程，
    # 不能在真实 systemd 机器上触碰宿主机 journal。
    if [[ "$INSTALLER_TEST_MODE" == "1" ]]; then
        return 0
    fi
    # journald 不支持按 unit 清理：journalctl(1) 的 --vacuum-size/--vacuum-time/
    # --vacuum-files 只作用于归档日志文件（以文件为单位），且文档明确不能与
    # --unit 过滤组合（对照 systemd 主线 journalctl(1) 手册）。因此默认只做
    # --rotate，把本 unit 的条目翻出活动文件；无痕清理交给操作员二选一：
    #   1) 默认：残留条目由机器全局保留策略接管；
    #   2) 设置 WAIT_AGENT_JOURNAL_VACUUM_TIME（如 1s）时，卸载额外执行
    #      journalctl --vacuum-time=<值>。注意这会按时间清理整机日志。
    if ! command -v journalctl >/dev/null 2>&1; then
        log_info "  未找到 journalctl，跳过日志清理"
        return 0
    fi
    journalctl --rotate >/dev/null 2>&1 || true
    local vacuum_time="${WAIT_AGENT_JOURNAL_VACUUM_TIME:-}"
    if [[ -n "$vacuum_time" ]]; then
        if journalctl --vacuum-time="$vacuum_time" >/dev/null 2>&1; then
            log_ok "已按 --vacuum-time=${vacuum_time} 清理 journald 日志（整机范围）"
        else
            log_err "journalctl --vacuum-time=${vacuum_time} 执行失败，日志未清理"
        fi
    fi
}

other_units_reference_agent_user() {
    local unit_file
    for unit_file in "${SYSTEMD_DIR}"/*.service; do
        [[ -f "$unit_file" && ! -L "$unit_file" ]] || continue
        if [[ "$unit_file" == "$SERVICE_FILE" ]]; then
            continue
        fi
        if grep -Eq "^[[:space:]]*User=${AGENT_USER}[[:space:]]*$" "$unit_file" 2>/dev/null; then
            return 0
        fi
    done
    return 1
}

uninstall_agent() {
    AGENT_PATH="${INSTALL_DIR}/agent"
    SERVICE_FILE="${SYSTEMD_DIR}/${SERVICE_NAME}.service"
    ENV_FILE="${INSTALL_DIR}/${SERVICE_NAME}.env"
    SERVICE_UNIT="${SERVICE_NAME}.service"
    AGENT_PROCESSES_REMAIN=0
    local has_other_instances=0
    validate_uninstall_ownership || return 1
    if other_units_reference_agent_user; then
        has_other_instances=1
    fi

    log_step "卸载 wait agent..."
    systemctl stop "$SERVICE_UNIT" >/dev/null 2>&1 || true
    systemctl disable "$SERVICE_UNIT" >/dev/null 2>&1 || true
    if [[ "$has_other_instances" == "0" ]]; then
        if ! wait_for_agent_stop; then
            AGENT_PROCESSES_REMAIN=1
            log_err "仍有 agent 进程在运行，将继续清理文件，但不会删除服务账号"
        fi
    fi

    rm -f "$SERVICE_FILE"
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl reset-failed "$SERVICE_UNIT" >/dev/null 2>&1 || true

    # 整目录删除覆盖：二进制、env、自更新产物（.prev/.pending_update/.update_state.json/.failed_update.json）
    # 以及落在安装目录的旧版 net_static.json 和 auto-discovery.json。目录不存在时为幂等空操作。
    if [[ -e "$INSTALL_DIR" ]] && ! remove_install_tree "$INSTALL_DIR"; then
        return 1
    fi

    if [[ "$has_other_instances" == "1" ]]; then
        log_info "  检测到其他使用 ${AGENT_USER} 的 systemd 服务，保留全局旧目录与系统用户 ${AGENT_USER}"
    else
        # 老版本部署残留（老 agent 的 netstatic 状态/配置目录，含 net_static.json）。
        # 不存在时为幂等空操作；删除失败（如权限）只告警不中断，账号删除有独立返回值。
        if [[ -e "$AGENT_DATA_DIR" ]]; then
            rm -rf -- "$AGENT_DATA_DIR" 2>/dev/null || log_err "无法删除旧状态目录: $AGENT_DATA_DIR"
        fi
        if [[ -e "$LEGACY_ETC_DIR" ]]; then
            rm -rf -- "$LEGACY_ETC_DIR" 2>/dev/null || log_err "无法删除旧配置目录: $LEGACY_ETC_DIR"
        fi

        if ! remove_agent_account; then
            return 1
        fi
    fi
    clean_journal_logs

    log_ok "卸载完成（幂等，可重复执行）"
    return 0
}

ENDPOINT=""
TOKEN=""
INSTALL_DIR="/opt/wait"
SERVICE_NAME="wait-agent"
AGENT_USER="wait-agent"
RUNTIME_USER="root"
RUNTIME_GROUP="root"
UNINSTALL=0
TOKEN_FROM_STDIN=0
TOKEN_FROM_ARGUMENT=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --uninstall) UNINSTALL=1; shift ;;
        --help|-h) usage; exit 0 ;;
        --endpoint) require_value "$1" "$#"; ENDPOINT="$2"; shift 2 ;;
        --token) require_value "$1" "$#"; TOKEN="$2"; TOKEN_FROM_ARGUMENT=1; shift 2 ;;
        --token-stdin) TOKEN_FROM_STDIN=1; shift ;;
        --install-dir) require_value "$1" "$#"; INSTALL_DIR="$2"; shift 2 ;;
        --install-service-name) require_value "$1" "$#"; SERVICE_NAME="$2"; shift 2 ;;
        *) log_err "未知参数: $1"; usage; exit 1 ;;
    esac
done

if [[ "$TOKEN_FROM_STDIN" == "1" && "$TOKEN_FROM_ARGUMENT" == "1" ]]; then
    log_err "--token 与 --token-stdin 不能同时使用"
    exit 1
fi
if [[ "$TOKEN_FROM_STDIN" == "1" ]]; then
    if ! IFS= read -r TOKEN || [[ -z "$TOKEN" ]]; then
        log_err "无法从 stdin 读取 Agent token"
        exit 1
    fi
fi

validate_inputs
preflight

if [[ "$UNINSTALL" == "1" ]]; then
    if ! uninstall_agent; then
        exit 1
    fi
    exit 0
fi
if [[ -z "$ENDPOINT" || -z "$TOKEN" ]]; then
    usage
    exit 1
fi

case "$(uname -m)" in
    x86_64) ARCH="amd64" ;;
    aarch64) ARCH="arm64" ;;
    *) log_err "不支持的架构: $(uname -m)"; exit 1 ;;
esac

if ! download_and_select_release_target linux "$ARCH"; then
    log_err "签名 target manifest 不支持 linux/${ARCH} systemd 安装"
    exit 1
fi

SERVICE_UNIT="${SERVICE_NAME}.service"
AGENT_PATH="${INSTALL_DIR}/agent"
ENV_FILE="${INSTALL_DIR}/${SERVICE_NAME}.env"
SERVICE_FILE="${SYSTEMD_DIR}/${SERVICE_UNIT}"
DOWNLOAD_URL="$(build_release_asset_url "$BINARY_NAME")"

if [[ ! -d "$INSTALL_DIR" ]]; then
    mkdir -p "$INSTALL_DIR"
    INSTALL_DIR_CREATED=1
else
    INSTALL_DIR_ORIG_OWNER="$(stat_owner "$INSTALL_DIR" || true)"
    INSTALL_DIR_ORIG_MODE="$(stat_mode "$INSTALL_DIR" || true)"
fi
chmod 700 "$INSTALL_DIR"
INSTALL_DIR_MODIFIED=1

log_step "下载并验证 agent 二进制..."
TMP_DOWNLOAD_PATH="$(mktemp "${INSTALL_DIR}/.agent.download.XXXXXX")"
download_release_asset "$DOWNLOAD_URL" "$TMP_DOWNLOAD_PATH"
verify_downloaded_release_file "$TMP_DOWNLOAD_PATH" "$BINARY_NAME"
chmod 755 "$TMP_DOWNLOAD_PATH"
EXPECTED_BINARY_HASH="$(sha256_file "$TMP_DOWNLOAD_PATH")"
select_runtime_identity

write_staged_environment
write_staged_service

if systemctl is-active --quiet "$SERVICE_UNIT"; then
    WAS_ACTIVE=1
fi
if systemctl is-enabled --quiet "$SERVICE_UNIT"; then
    WAS_ENABLED=1
fi
backup_file "$AGENT_PATH" BINARY_BACKUP_PATH HAD_BINARY
backup_file "$ENV_FILE" ENV_BACKUP_PATH HAD_ENV
backup_file "$SERVICE_FILE" SERVICE_BACKUP_PATH HAD_SERVICE

# review-2026-08-17 P2-32: atomically replace all installation files, force a
# restart, then verify the live process hash and effective credentials. Any
# failure restores the prior binary/config/unit and active/enabled state.
if ! commit_installation; then
    rollback_installation || true
    log_err "安装失败，已尝试恢复旧版本"
    exit 1
fi

INSTALL_SUCCEEDED=1
echo
log_ok "安装完成，运行进程与本次签名产物及 endpoint/token 一致。"
log_info "  服务: systemctl status $SERVICE_NAME"
log_info "  日志: journalctl -u $SERVICE_NAME -f"
echo
