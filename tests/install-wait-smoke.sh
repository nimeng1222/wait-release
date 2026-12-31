#!/usr/bin/env bash
set -euo pipefail

# Smoke & security regression tests for wait-release/install-wait.sh (and its
# synced copy wait-main/install-wait.sh).

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CANONICAL="${ROOT_DIR}/install-wait.sh"
SYNC_COPY="${ROOT_DIR}/../wait-main/install-wait.sh"

fail() {
    printf '[FAIL] %s\n' "$1" >&2
    exit 1
}

assert_file_contains() {
    local file_path="$1"
    local expected="$2"
    if ! grep -Fq -- "$expected" "$file_path"; then
        fail "${file_path} does not contain expected text: ${expected}"
    fi
}

assert_file_not_contains() {
    local file_path="$1"
    local unexpected="$2"
    if grep -Fq -- "$unexpected" "$file_path"; then
        fail "${file_path} must not contain: ${unexpected}"
    fi
}

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

# 菜单路径（uninstall_agent 函数体）不得再包含任何独立清理实现。
extract_uninstall_agent_body() {
    awk '
        /^uninstall_agent\(\)/ { in_fn = 1 }
        in_fn && /^\}/ { print; exit }
        in_fn { print }
    ' "$1"
}

assert_canonical_copy_in_sync() {
    # WAIT_SKIP_INSTALLER_SYNC=1 仅在「只改 wait-release、暂不同步 wait-main 副本」时使用；
    # 默认仍然强制一致，CI / 合并前不得设置该变量。
    if [ "${WAIT_SKIP_INSTALLER_SYNC:-0}" = "1" ]; then
        if [ -f "$SYNC_COPY" ] && ! diff -q "$CANONICAL" "$SYNC_COPY" >/dev/null; then
            printf '[WARN] WAIT_SKIP_INSTALLER_SYNC=1: skipping sync check, %s has not been synced yet\n' "$SYNC_COPY" >&2
        fi
        return 0
    fi
    if ! diff -q "$CANONICAL" "$SYNC_COPY" >/dev/null; then
        fail "install-wait.sh copies diverged: ${SYNC_COPY}"
    fi
}

assert_syntax_ok() {
    bash -n "$CANONICAL" || fail "bash -n failed: ${CANONICAL}"
    bash -n "$SYNC_COPY" || fail "bash -n failed: ${SYNC_COPY}"
}

assert_menu_delegates_uninstall() {
    assert_file_contains "$CANONICAL" '8) uninstall_agent ;;'
    # 菜单文案必须表达无痕卸载语义
    assert_file_contains "$CANONICAL" '卸载 agent（无痕：删用户/数据/日志）'
    # 严禁默认执行 /opt/wait/install-agent.sh 等非特权可写目录中的未验签脚本（P0-2）
    assert_file_not_contains "$CANONICAL" 'DEFAULT_AGENT_INSTALLER_PATH'
    # 默认下载验签后执行 --uninstall；显式 WAIT_AGENT_INSTALLER 必须复制到私密 0700 目录验签后执行私有副本（[S-H2]）
    # shellcheck disable=SC2016
    assert_file_contains "$CANONICAL" 'bash "$tmp_installer" --uninstall'
    # shellcheck disable=SC2016
    assert_file_contains "$CANONICAL" 'bash "$verified_installer" --uninstall'
    # [S-H2] 二进制目录与服务可写数据目录分离
    assert_file_contains "$CANONICAL" 'BINARY_DIR="/usr/local/bin"'
    assert_file_contains "$CANONICAL" 'DATA_DIR="/opt/wait-monitor"'
    # 下载通道与手动回退指引均包含 .sig 签名校验及 DER 公钥指纹钉扎（[S-M1]）
    assert_file_contains "$CANONICAL" 'build_download_url "install-agent.sh"'
    assert_file_contains "$CANONICAL" 'build_download_url "install-agent.sh.sig"'
    assert_file_contains "$CANONICAL" 'fd23f7753c6f9865adaeed9178ed222fbf1f6e173d89334783dcacb4915c3166'
    assert_file_contains "$CANONICAL" 'openssl dgst -sha256 -verify RELEASE_PUBKEY.pem -signature install-agent.sh.sig install-agent.sh'
    assert_file_contains "$CANONICAL" 'install-agent.sh --uninstall'
}

assert_no_second_uninstall_implementation() {
    local body
    body="$(extract_uninstall_agent_body "$CANONICAL")"
    if [ -z "$body" ]; then
        fail "uninstall_agent function not found in ${CANONICAL}"
    fi
    local snippet
    snippet="${TEST_ROOT}/uninstall-agent-body.sh"
    printf '%s\n' "$body" > "$snippet"

    # 卸载函数必须纯委托：不得直接触碰 systemd/文件/用户/日志
    local forbidden
    for forbidden in \
        'systemctl' \
        'journalctl' \
        'rm ' \
        'userdel' \
        'groupdel'
    do
        assert_file_not_contains "$snippet" "$forbidden"
    done

    # 遗留清理面（多服务名 / OpenRC / launchd / 散落目录）整体不得回归。
    for forbidden in \
        'wait_monitor_agent' \
        'rc-service' \
        'rc-update' \
        'launchctl' \
        'com.wait.wait-agent' \
        'init.d' \
        '/usr/local/wait'
    do
        assert_file_not_contains "$CANONICAL" "$forbidden"
    done
}

setup_signing_fixture() {
    FIXTURE_DIR="${TEST_ROOT}/fixture"
    MOCK_BIN="${FIXTURE_DIR}/mock-bin"
    ASSET_DIR="${FIXTURE_DIR}/assets"
    mkdir -p "$MOCK_BIN" "$ASSET_DIR"

    PRIV_KEY="${FIXTURE_DIR}/test-ecdsa.pem"
    PUB_KEY="${FIXTURE_DIR}/test-ecdsa.pub.pem"
    openssl ecparam -name prime256v1 -genkey -noout -out "$PRIV_KEY" 2>/dev/null
    openssl pkey -in "$PRIV_KEY" -pubout -out "$PUB_KEY" 2>/dev/null
    TEST_PUBKEY_PEM="$(cat "$PUB_KEY")"

    cat > "${ASSET_DIR}/install-agent.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
dir_mode="$(stat -c '%a' "$(dirname "$0")" 2>/dev/null || stat -f '%Lp' "$(dirname "$0")")"
printf 'EXECUTED:%s:%s:%s\n' "$(dirname "$0")" "$dir_mode" "$*" >> "$MOCK_EXEC_LOG"
EOF
    chmod 644 "${ASSET_DIR}/install-agent.sh"
    openssl dgst -sha256 -sign "$PRIV_KEY" -out "${ASSET_DIR}/install-agent.sh.sig" "${ASSET_DIR}/install-agent.sh"

    # Signed wait-monitor binaries (amd64 + arm64) + signed SHA256SUMS.txt fixture ([S-H3])
    : > "${ASSET_DIR}/SHA256SUMS.txt"
    local arch
    for arch in amd64 arm64; do
        printf '#!/bin/sh\necho wait-monitor-test\nexit 0\n' > "${ASSET_DIR}/wait-linux-${arch}"
        chmod 755 "${ASSET_DIR}/wait-linux-${arch}"
        openssl dgst -sha256 -sign "$PRIV_KEY" -out "${ASSET_DIR}/wait-linux-${arch}.sig" "${ASSET_DIR}/wait-linux-${arch}"
        printf '%s  wait-main/wait-linux-%s\n' "$(sha256_of "${ASSET_DIR}/wait-linux-${arch}")" "$arch" >> "${ASSET_DIR}/SHA256SUMS.txt"
    done
    openssl dgst -sha256 -sign "$PRIV_KEY" -out "${ASSET_DIR}/SHA256SUMS.txt.sig" "${ASSET_DIR}/SHA256SUMS.txt"

    cat > "${MOCK_BIN}/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
output_path=""
url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        -o|--output) output_path="$2"; shift 2 ;;
        https://*) url="$1"; shift ;;
        *) shift ;;
    esac
done
[[ -n "$output_path" && -n "$url" ]]
asset_name="${url##*/}"
if [[ ! -f "${MOCK_ASSET_DIR}/${asset_name}" ]]; then
    exit 22
fi
cp "${MOCK_ASSET_DIR}/${asset_name}" "$output_path"
EOF
    chmod +x "${MOCK_BIN}/curl"
}

run_uninstall_in_subshell() {
    local mock_path="$1"
    local asset_dir="$2"
    local exec_log="$3"
    local local_override="$4"
    local fake_uid="$5"
    # shellcheck disable=SC2016
    env \
        PATH="$mock_path" \
        MOCK_ASSET_DIR="$asset_dir" \
        MOCK_EXEC_LOG="$exec_log" \
        WAIT_AGENT_INSTALLER="$local_override" \
        TEST_CANONICAL="$CANONICAL" \
        TEST_PUBKEY_PEM="$TEST_PUBKEY_PEM" \
        TEST_FAKE_UID="$fake_uid" \
        bash -c '
            set -euo pipefail
            source "$TEST_CANONICAL"
            RELEASE_PUBKEY_PEM="$TEST_PUBKEY_PEM"
            if [[ -n "$TEST_FAKE_UID" ]]; then
                file_uid() { printf "%s\n" "$TEST_FAKE_UID"; }
            fi
            uninstall_agent
        '
}

test_default_uninstall_downloads_verifies_and_executes() {
    local exec_log="${TEST_ROOT}/default-exec.log"
    local run_log="${TEST_ROOT}/default-run.log"
    if ! run_uninstall_in_subshell "${MOCK_BIN}:${PATH}" "$ASSET_DIR" "$exec_log" "" "" > "$run_log" 2>&1; then
        cat "$run_log" >&2
        fail "default verified uninstall_agent failed"
    fi
    assert_file_contains "$exec_log" ":700:--uninstall"
}

test_default_uninstall_rejects_tampered_installer() {
    local bad_assets="${TEST_ROOT}/bad-assets"
    mkdir -p "$bad_assets"
    cp "${ASSET_DIR}/install-agent.sh" "${ASSET_DIR}/install-agent.sh.sig" "$bad_assets/"
    printf '\n# tampered\n' >> "${bad_assets}/install-agent.sh"

    local exec_log="${TEST_ROOT}/tampered-exec.log"
    local run_log="${TEST_ROOT}/tampered-run.log"
    if run_uninstall_in_subshell "${MOCK_BIN}:${PATH}" "$bad_assets" "$exec_log" "" "" > "$run_log" 2>&1; then
        fail "uninstall_agent unexpectedly executed tampered downloaded script"
    fi
    if [ -e "$exec_log" ]; then
        fail "tampered downloaded script was executed"
    fi
    # [S-M1] Manual fallback must verify pinned DER SHA-256 fingerprint BEFORE trusting RELEASE_PUBKEY.pem.
    assert_file_contains "$run_log" "fd23f7753c6f9865adaeed9178ed222fbf1f6e173d89334783dcacb4915c3166"
    assert_file_contains "$run_log" "openssl dgst -sha256 -verify RELEASE_PUBKEY.pem -signature install-agent.sh.sig install-agent.sh"
    local fp_line verify_line
    fp_line="$(grep -n 'fd23f7753c6f9865adaeed9178ed222fbf1f6e173d89334783dcacb4915c3166' "$run_log" | head -n 1 | cut -d: -f1)"
    verify_line="$(grep -n 'openssl dgst -sha256 -verify RELEASE_PUBKEY.pem -signature install-agent.sh.sig install-agent.sh' "$run_log" | head -n 1 | cut -d: -f1)"
    [[ -n "$fp_line" && -n "$verify_line" && "$fp_line" -lt "$verify_line" ]] \
        || fail "manual fallback must verify pubkey fingerprint before verifying signature"
}

test_local_override_enforces_root_perms_symlink_and_signature() {
    local local_dir="${TEST_ROOT}/local-override"
    mkdir -p "$local_dir"
    local local_script="${local_dir}/install-agent.sh"
    cp "${ASSET_DIR}/install-agent.sh" "$local_script"
    cp "${ASSET_DIR}/install-agent.sh.sig" "${local_script}.sig"
    chmod 644 "$local_script"

    local exec_log="${TEST_ROOT}/local-exec.log"
    local run_log="${TEST_ROOT}/local-run.log"

    # 1. Non-root owner (simulating /opt/wait/install-agent.sh owned by wait-agent) MUST be rejected.
    if run_uninstall_in_subshell "$PATH" "$ASSET_DIR" "$exec_log" "$local_script" "999" > "$run_log" 2>&1; then
        fail "uninstall_agent accepted non-root WAIT_AGENT_INSTALLER"
    fi
    [ ! -e "$exec_log" ] || fail "non-root WAIT_AGENT_INSTALLER was executed"

    # 2. Symlink MUST be rejected even if uid=0 and target has valid signature.
    ln -s "$local_script" "${local_dir}/linked.sh"
    cp "${local_script}.sig" "${local_dir}/linked.sh.sig"
    if run_uninstall_in_subshell "$PATH" "$ASSET_DIR" "$exec_log" "${local_dir}/linked.sh" "0" > "$run_log" 2>&1; then
        fail "uninstall_agent accepted symlink WAIT_AGENT_INSTALLER"
    fi

    # 3. Group-writable or world-writable file MUST be rejected.
    chmod 664 "$local_script"
    if run_uninstall_in_subshell "$PATH" "$ASSET_DIR" "$exec_log" "$local_script" "0" > "$run_log" 2>&1; then
        fail "uninstall_agent accepted group-writable WAIT_AGENT_INSTALLER"
    fi
    chmod 646 "$local_script"
    if run_uninstall_in_subshell "$PATH" "$ASSET_DIR" "$exec_log" "$local_script" "0" > "$run_log" 2>&1; then
        fail "uninstall_agent accepted world-writable WAIT_AGENT_INSTALLER"
    fi
    chmod 644 "$local_script"

    # 4. Missing .sig MUST be rejected.
    mv "${local_script}.sig" "${local_script}.sig.bak"
    if run_uninstall_in_subshell "$PATH" "$ASSET_DIR" "$exec_log" "$local_script" "0" > "$run_log" 2>&1; then
        fail "uninstall_agent accepted unsigned WAIT_AGENT_INSTALLER"
    fi
    mv "${local_script}.sig.bak" "${local_script}.sig"
    [ ! -e "$exec_log" ] || fail "rejected WAIT_AGENT_INSTALLER was executed"

    # 5. Root-owned, non-symlink, 0644, valid .sig MUST execute ONLY the verified
    # private 0700 copy (NOT the original path in local_dir, eliminating TOCTOU [S-H2]).
    if ! run_uninstall_in_subshell "$PATH" "$ASSET_DIR" "$exec_log" "$local_script" "0" > "$run_log" 2>&1; then
        cat "$run_log" >&2
        fail "valid root-owned signed WAIT_AGENT_INSTALLER failed"
    fi
    assert_file_contains "$exec_log" ":700:--uninstall"
    assert_file_not_contains "$exec_log" "EXECUTED:${local_dir}:"
}

test_signed_sha256sums_verification() {
    run_verify() {
        local asset_dir="$1"
        local bin_path="$2"
        # shellcheck disable=SC2016
        env \
            PATH="${MOCK_BIN}:${PATH}" \
            MOCK_ASSET_DIR="$asset_dir" \
            TEST_CANONICAL="$CANONICAL" \
            TEST_PUBKEY_PEM="$TEST_PUBKEY_PEM" \
            TEST_BIN_PATH="$bin_path" \
            bash -c '
                set -euo pipefail
                source "$TEST_CANONICAL"
                RELEASE_PUBKEY_PEM="$TEST_PUBKEY_PEM"
                verify_downloaded_release_file "$TEST_BIN_PATH" "wait-linux-amd64"
            '
    }

    # 1. Valid signed SHA256SUMS.txt + signed binary succeeds.
    if ! run_verify "$ASSET_DIR" "${ASSET_DIR}/wait-linux-amd64" > "${TEST_ROOT}/verify-ok.log" 2>&1; then
        cat "${TEST_ROOT}/verify-ok.log" >&2
        fail "verify_downloaded_release_file failed on valid signed SHA256SUMS.txt"
    fi

    # 2. Tampered SHA256SUMS.txt (invalid SHA256SUMS.txt.sig) MUST be rejected.
    local tampered_sums="${TEST_ROOT}/tampered-sums"
    mkdir -p "$tampered_sums"
    cp "${ASSET_DIR}/wait-linux-amd64" "${ASSET_DIR}/wait-linux-amd64.sig" \
       "${ASSET_DIR}/SHA256SUMS.txt" "${ASSET_DIR}/SHA256SUMS.txt.sig" "$tampered_sums/"
    printf '# tampered\n' >> "${tampered_sums}/SHA256SUMS.txt"
    if run_verify "$tampered_sums" "${tampered_sums}/wait-linux-amd64" > "${TEST_ROOT}/verify-tampered-sums.log" 2>&1; then
        fail "verify_downloaded_release_file accepted tampered SHA256SUMS.txt"
    fi
    assert_file_contains "${TEST_ROOT}/verify-tampered-sums.log" "签名校验失败: SHA256SUMS.txt"

    # 3. Missing SHA256SUMS.txt.sig MUST be rejected.
    local missing_sig="${TEST_ROOT}/missing-sums-sig"
    mkdir -p "$missing_sig"
    cp "${ASSET_DIR}/wait-linux-amd64" "${ASSET_DIR}/wait-linux-amd64.sig" \
       "${ASSET_DIR}/SHA256SUMS.txt" "$missing_sig/"
    if run_verify "$missing_sig" "${missing_sig}/wait-linux-amd64" > "${TEST_ROOT}/verify-missing-sig.log" 2>&1; then
        fail "verify_downloaded_release_file accepted unsigned SHA256SUMS.txt"
    fi
    assert_file_contains "${TEST_ROOT}/verify-missing-sig.log" "无法下载 SHA256SUMS.txt.sig"
}

test_startup_env_validation() {
    local bad_url
    for bad_url in \
        'http://github.com/nimeng1222/wait-release/releases' \
        'https://github.com/nimeng1222/wait-release/releases;id' \
        'https://github.com/nimeng1222/wait-release/releases?a=1' \
        'https://github.com/nimeng1222/wait release'; do
        # shellcheck disable=SC2016
        if env WAIT_MAIN_RELEASE_REPO_URL="$bad_url" TEST_CANONICAL="$CANONICAL" \
            bash -c 'source "$TEST_CANONICAL"' >/dev/null 2>&1; then
            fail "install-wait.sh accepted invalid WAIT_MAIN_RELEASE_REPO_URL: ${bad_url}"
        fi
    done

    local bad_ver
    for bad_ver in '1.2.3' 'v1.2' 'v1.2.3-rc1' 'v1.2.3;id' '../v0.1.80'; do
        # shellcheck disable=SC2016
        if env WAIT_MAIN_RELEASE_VERSION="$bad_ver" TEST_CANONICAL="$CANONICAL" \
            bash -c 'source "$TEST_CANONICAL"' >/dev/null 2>&1; then
            fail "install-wait.sh accepted invalid WAIT_MAIN_RELEASE_VERSION: ${bad_ver}"
        fi
    done

    # Valid values succeed.
    # shellcheck disable=SC2016
    env WAIT_MAIN_RELEASE_REPO_URL="https://release.example.com/wait/releases" \
        WAIT_MAIN_RELEASE_VERSION="v0.1.80" \
        TEST_CANONICAL="$CANONICAL" \
        bash -c 'source "$TEST_CANONICAL"' >/dev/null 2>&1 \
        || fail "install-wait.sh rejected valid repo URL and version"
}

test_service_account_failure_requires_wait_allow_root() {
    # Without WAIT_ALLOW_ROOT=1, failing ensure_service_account MUST abort.
    # shellcheck disable=SC2016
    if env TEST_CANONICAL="$CANONICAL" bash -c '
        set -euo pipefail
        source "$TEST_CANONICAL"
        ensure_service_account() { return 1; }
        select_runtime_identity 25774
    ' >/dev/null 2>&1; then
        fail "select_runtime_identity silently fell back to root without WAIT_ALLOW_ROOT=1"
    fi

    # With WAIT_ALLOW_ROOT=1, explicit opt-in allows root fallback.
    # shellcheck disable=SC2016
    env WAIT_ALLOW_ROOT=1 TEST_CANONICAL="$CANONICAL" bash -c '
        set -euo pipefail
        source "$TEST_CANONICAL"
        ensure_service_account() { return 1; }
        select_runtime_identity 25774
        [ "$RUNTIME_USER" = "root" ]
    ' >/dev/null 2>&1 \
        || fail "select_runtime_identity failed even with WAIT_ALLOW_ROOT=1"
}

test_systemd_directives_and_symlink_rejection() {
    local high_caps low_caps
    # shellcheck disable=SC2016
    high_caps="$(env TEST_CANONICAL="$CANONICAL" bash -c '
        set -euo pipefail
        source "$TEST_CANONICAL"
        RUNTIME_USER=wait-monitor
        render_ambient_caps_directives 25774
    ')"
    [[ "$high_caps" == "CapabilityBoundingSet=" ]] \
        || fail "expected empty CapabilityBoundingSet= for high port, got: ${high_caps}"

    # shellcheck disable=SC2016
    low_caps="$(env TEST_CANONICAL="$CANONICAL" bash -c '
        set -euo pipefail
        source "$TEST_CANONICAL"
        RUNTIME_USER=wait-monitor
        render_ambient_caps_directives 443
    ')"
    printf '%s\n' "$low_caps" | grep -Fq 'AmbientCapabilities=CAP_NET_BIND_SERVICE' \
        || fail "missing AmbientCapabilities for low port"
    printf '%s\n' "$low_caps" | grep -Fq 'CapabilityBoundingSet=CAP_NET_BIND_SERVICE' \
        || fail "missing CapabilityBoundingSet for low port"

    local directive
    # shellcheck disable=SC2016
    for directive in \
        'RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6' \
        'RestrictNamespaces=true' \
        'SystemCallArchitectures=native' \
        'MemoryDenyWriteExecute=true' \
        'Environment=WAIT_MONITOR_SELF_UPGRADE=1' \
        'ExecStartPre=+${BINARY_PATH} apply-upgrade' \
        'ReadWritePaths=${DATA_DIR} ${BINARY_DIR}'
    do
        assert_file_contains "$CANONICAL" "$directive"
    done

    # install_binary_safe must refuse symlinks without modifying symlink target.
    local sentinel="${TEST_ROOT}/sentinel"
    local link_dst="${TEST_ROOT}/linked-bin"
    printf 'KEEP\n' > "$sentinel"
    ln -s "$sentinel" "$link_dst"
    # shellcheck disable=SC2016
    if env TEST_CANONICAL="$CANONICAL" TEST_SRC="${ASSET_DIR}/wait-linux-amd64" TEST_DST="$link_dst" bash -c '
        set -euo pipefail
        source "$TEST_CANONICAL"
        install_binary_safe "$TEST_SRC" "$TEST_DST"
    ' >/dev/null 2>&1; then
        fail "install_binary_safe unexpectedly overwrote symlink"
    fi
    [[ "$(cat "$sentinel")" == "KEEP" ]] || fail "install_binary_safe modified symlink target"
}

test_systemd_self_upgrade_hook() {
    local unit="${TEST_ROOT}/custom-wait-monitor.service"
    cat > "$unit" <<'EOF'
[Unit]
Description=Custom Wait Monitor
[Service]
Type=simple
ExecStart=/usr/local/bin/wait-monitor server -l 0.0.0.0:8443 --extra-flag keep-me
User=wait-monitor
EOF
    # shellcheck disable=SC2016
    env TEST_CANONICAL="$CANONICAL" TEST_UNIT="$unit" bash -c '
        set -euo pipefail
        source "$TEST_CANONICAL"
        SYSTEMD_UNIT_DIR="$(dirname "$TEST_UNIT")"
        ensure_self_upgrade_hook "$TEST_UNIT"
        ensure_self_upgrade_hook "$TEST_UNIT"
    ' || fail "ensure_self_upgrade_hook failed"
    assert_file_contains "$unit" "Environment=WAIT_MONITOR_SELF_UPGRADE=1"
    assert_file_contains "$unit" "ExecStartPre=+/usr/local/bin/wait-monitor apply-upgrade"
    assert_file_contains "$unit" "ExecStart=/usr/local/bin/wait-monitor server -l 0.0.0.0:8443 --extra-flag keep-me"
    [ "$(grep -Fc 'ExecStartPre=+/usr/local/bin/wait-monitor apply-upgrade' "$unit")" -eq 1 ] \
        || fail "ensure_self_upgrade_hook duplicated ExecStartPre"
    [ "$(grep -Fc 'Environment=WAIT_MONITOR_SELF_UPGRADE=1' "$unit")" -eq 1 ] \
        || fail "ensure_self_upgrade_hook duplicated Environment"
}

test_verify_binary_compatible_captures_exit_without_timeout() {
    local no_timeout_bin="${TEST_ROOT}/no-timeout-bin"
    mkdir -p "$no_timeout_bin"
    local cmd
    for cmd in bash mktemp rm grep cat sleep kill mkdir; do
        local resolved
        resolved="$(command -v "$cmd")"
        ln -s "$resolved" "${no_timeout_bin}/${cmd}"
    done
    local bad_bin="${TEST_ROOT}/failing-binary"
    printf '#!/bin/sh\necho "startup failed"\nexit 42\n' > "$bad_bin"
    chmod +x "$bad_bin"

    # shellcheck disable=SC2016
    if env PATH="$no_timeout_bin" TEST_CANONICAL="$CANONICAL" TEST_ROOT="$TEST_ROOT" TEST_BAD_BIN="$bad_bin" \
        bash -c '
            set -euo pipefail
            source "$TEST_CANONICAL"
            DATA_DIR="$TEST_ROOT"
            verify_binary_compatible "$TEST_BAD_BIN"
        '; then
        fail "verify_binary_compatible without timeout masked non-zero exit code"
    fi
}


# ── Reverse proxy (optional feature) smoke tests ───────────
# 手法：source 安装脚本后把 BINARY_DIR / DATA_DIR / SYSTEMD_UNIT_DIR / NGINX_CONF_DIR /
# CADDY_CONF_DIR / RP_STATE_DIR 等全部指向 $TEST_ROOT 下的临时根目录，并用假二进制
# mock systemctl / nginx / caddy / ss / certbot / apt-get / dnf / gpg / curl / sleep。
# 绝不触碰本机真实的 /etc、systemd、nginx、caddy。

RP_MARKER_TEXT="# Managed by install-wait.sh (wait-monitor reverse proxy). DO NOT EDIT."
RP_CADDY_COMMENT_TEXT="# wait-monitor: import added by install-wait.sh"
RP_CADDY_IMPORT_TEXT="import conf.d/*.caddy"
RP_BASE_TOOLS="bash env mktemp dirname sed awk grep find install cat cp rm mkdir chmod ln readlink tr head wc id uname hostname shasum sha256sum openssl sh sort tail"

assert_path_absent() {
    local path="$1"
    if [ -e "$path" ] || [ -L "$path" ]; then
        fail "path must not exist: ${path}"
    fi
}

assert_files_equal() {
    local left="$1" right="$2"
    if ! cmp -s "$left" "$right"; then
        fail "files differ: ${left} vs ${right}"
    fi
}

rp_reset_log() {
    : > "$MOCK_LOG"
    rm -f "${MOCK_LOG}.updated" "${MOCK_LOG}.dnf-makecache"
}

assert_log_count() {
    local pattern="$1" expected="$2" actual
    actual="$(grep -Fc -- "$pattern" "$MOCK_LOG" || true)"
    if [ "$actual" -ne "$expected" ]; then
        printf '%s\n' "--- mock log ---" >&2
        cat "$MOCK_LOG" >&2
        fail "expected ${expected} occurrence(s) of '${pattern}' in mock log, got ${actual}"
    fi
}

assert_log_order() {
    local first="$1" second="$2" first_line second_line
    first_line="$(grep -Fn -- "$first" "$MOCK_LOG" | head -n 1 | cut -d: -f1)"
    second_line="$(grep -Fn -- "$second" "$MOCK_LOG" | head -n 1 | cut -d: -f1)"
    if [ -z "$first_line" ] || [ -z "$second_line" ] || [ "$first_line" -ge "$second_line" ]; then
        printf '%s\n' "--- mock log ---" >&2
        cat "$MOCK_LOG" >&2
        fail "expected '$first' (line ${first_line:-none}) before '$second' (line ${second_line:-none})"
    fi
}

# 第 $2 次出现 $1 的行号必须早于 $3 首次出现的行号。
assert_log_index_before() {
    local first="$1" occurrence="$2" second="$3" first_line second_line
    first_line="$(grep -Fn -- "$first" "$MOCK_LOG" | sed -n "${occurrence}p" | cut -d: -f1)"
    second_line="$(grep -Fn -- "$second" "$MOCK_LOG" | head -n 1 | cut -d: -f1)"
    if [ -z "$first_line" ] || [ -z "$second_line" ] || [ "$first_line" -ge "$second_line" ]; then
        printf '%s\n' "--- mock log ---" >&2
        cat "$MOCK_LOG" >&2
        fail "expected occurrence #${occurrence} of '$first' (line ${first_line:-none}) before '$second' (line ${second_line:-none})"
    fi
}

rp_list_dir() {
    find "$1" -mindepth 1 -maxdepth 1 -exec basename {} \; | sort | tr '\n' ' '
}

assert_log_contains() {
    if ! grep -Fq -- "$1" "$MOCK_LOG"; then
        printf '%s\n' "--- mock log ---" >&2
        cat "$MOCK_LOG" >&2
        fail "mock log does not contain: $1"
    fi
}

assert_log_not_contains() {
    if grep -Fq -- "$1" "$MOCK_LOG"; then
        printf '%s\n' "--- mock log ---" >&2
        cat "$MOCK_LOG" >&2
        fail "mock log unexpectedly contains: $1"
    fi
}

setup_reverse_proxy_fixture() {
    RP_MOCK_BIN="${FIXTURE_DIR}/rp-mock-bin"
    mkdir -p "$RP_MOCK_BIN"
    MOCK_LOG="${TEST_ROOT}/rp-mock.log"
    : > "$MOCK_LOG"

    cat > "${RP_MOCK_BIN}/systemctl" <<'EOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "$MOCK_LOG"
cmd="${1:-}"
shift || true
unit=""
for arg in "$@"; do
    case "$arg" in
        -*) ;;
        *) unit="$arg"; break ;;
    esac
done
case "$cmd" in
    is-active)
        case "$unit" in
            nginx.service) [ "${MOCK_NGINX_ACTIVE:-1}" = "1" ] ;;
            caddy.service) [ "${MOCK_CADDY_ACTIVE:-1}" = "1" ] ;;
            wait-monitor.service) [ "${MOCK_WAIT_ACTIVE:-1}" = "1" ] ;;
            *) exit 1 ;;
        esac
        ;;
    cat) exit 0 ;;
    reload)
        case "$unit" in
            nginx.service) exit "${MOCK_NGINX_RELOAD_EXIT:-0}" ;;
            caddy.service) exit "${MOCK_CADDY_RELOAD_EXIT:-0}" ;;
        esac
        exit 1
        ;;
    start)
        case "$unit" in
            caddy.service) exit "${MOCK_CADDY_START_EXIT:-0}" ;;
            nginx.service) exit "${MOCK_NGINX_START_EXIT:-0}" ;;
        esac
        exit 0
        ;;
    *) exit 0 ;;
esac
EOF
    chmod +x "${RP_MOCK_BIN}/systemctl"

    cat > "${RP_MOCK_BIN}/nginx" <<'EOF'
#!/usr/bin/env bash
printf 'nginx %s\n' "$*" >> "$MOCK_LOG"
if [ "${1:-}" = "-t" ] && [ "${MOCK_NGINX_T_EXIT:-0}" != "0" ]; then
    echo "nginx: [emerg] simulated configuration error" >&2
    exit "${MOCK_NGINX_T_EXIT}"
fi
exit 0
EOF
    chmod +x "${RP_MOCK_BIN}/nginx"

    cat > "${RP_MOCK_BIN}/caddy" <<'EOF'
#!/usr/bin/env bash
printf 'caddy %s\n' "$*" >> "$MOCK_LOG"
case "${1:-}" in
    validate)
        if [ "${MOCK_CADDY_VALIDATE_EXIT:-0}" != "0" ]; then
            echo "Error: adapting config: simulated invalid config" >&2
            exit "${MOCK_CADDY_VALIDATE_EXIT}"
        fi
        ;;
    reload) exit "${MOCK_CADDY_RELOAD_EXIT:-0}" ;;
esac
exit 0
EOF
    chmod +x "${RP_MOCK_BIN}/caddy"

    cat > "${RP_MOCK_BIN}/ss" <<'EOF'
#!/usr/bin/env bash
printf 'ss %s\n' "$*" >> "$MOCK_LOG"
if [ -n "${MOCK_SS_OUTPUT:-}" ]; then
    printf '%s\n' "$MOCK_SS_OUTPUT"
fi
exit 0
EOF
    chmod +x "${RP_MOCK_BIN}/ss"

    cat > "${RP_MOCK_BIN}/sleep" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
    chmod +x "${RP_MOCK_BIN}/sleep"

    cat > "${RP_MOCK_BIN}/certbot" <<'EOF'
#!/usr/bin/env bash
printf 'certbot %s\n' "$*" >> "$MOCK_LOG"
if [ "${MOCK_CERTBOT_EXIT:-0}" != "0" ]; then
    echo "simulated certbot failure" >&2
    exit "${MOCK_CERTBOT_EXIT}"
fi
if [ -n "${MOCK_CERTBOT_CERT_DIR:-}" ]; then
    domain=""
    prev=""
    for arg in "$@"; do
        if [ "$prev" = "-d" ]; then
            domain="$arg"
        fi
        prev="$arg"
    done
    if [ -n "$domain" ]; then
        mkdir -p "${MOCK_CERTBOT_CERT_DIR}/${domain}"
        printf 'CERT\n' > "${MOCK_CERTBOT_CERT_DIR}/${domain}/fullchain.pem"
        printf 'KEY\n' > "${MOCK_CERTBOT_CERT_DIR}/${domain}/privkey.pem"
    fi
fi
exit 0
EOF
    chmod +x "${RP_MOCK_BIN}/certbot"

    cat > "${RP_MOCK_BIN}/apt-get" <<'EOF'
#!/usr/bin/env bash
printf 'apt-get %s\n' "$*" >> "$MOCK_LOG"
if [ "${1:-}" = "--version" ]; then
    if [ -n "${MOCK_APT_VERSION:-}" ]; then
        printf '%s\n' "$MOCK_APT_VERSION"
    fi
    exit 0
fi
if [ -n "${MOCK_APT_FAIL_PATTERN:-}" ] && [[ "$*" == *"${MOCK_APT_FAIL_PATTERN}"* ]]; then
    printf 'E: mock apt failure (%s)\n' "${MOCK_APT_FAIL_PATTERN}" >&2
    exit 100
fi
has_update=0
has_install=0
for arg in "$@"; do
    case "$arg" in
        update) has_update=1 ;;
        install) has_install=1 ;;
    esac
done
if [ "$has_update" -eq 1 ]; then
    : > "${MOCK_LOG}.updated"
    exit 0
fi
if [ "$has_install" -eq 1 ]; then
    if [ "${MOCK_APT_REQUIRE_UPDATE:-0}" = "1" ] && [ ! -f "${MOCK_LOG}.updated" ]; then
        printf 'E: mock: apt-get install ran before apt-get update (stale index)\n' >&2
        exit 100
    fi
    if [ "${MOCK_APT_TRANSPORT_404:-0}" = "1" ] && [[ "$*" == *"apt-transport-https"* ]]; then
        printf 'Err:1 http://ftp.debian.org/debian trixie/main amd64 apt-transport-https 3.0.3\n  404  Not Found\n' >&2
        exit 100
    fi
    if [[ " $* " == *" caddy "* ]]; then
        cp "$MOCK_CADDY_TEMPLATE" "${RP_TEST_BIN}/caddy"
        chmod +x "${RP_TEST_BIN}/caddy"
    fi
fi
exit "${MOCK_APT_EXIT:-0}"
EOF
    chmod +x "${RP_MOCK_BIN}/apt-get"

    cat > "${RP_MOCK_BIN}/gpg" <<'EOF'
#!/usr/bin/env bash
printf 'gpg %s\n' "$*" >> "$MOCK_LOG"
cat > /dev/null
out=""
while [ $# -gt 0 ]; do
    case "$1" in
        -o) out="$2"; shift 2 ;;
        *) shift ;;
    esac
done
if [ -n "$out" ]; then
    printf 'DEARMORED-KEY\n' > "$out"
fi
exit 0
EOF
    chmod +x "${RP_MOCK_BIN}/gpg"


    cat > "${RP_MOCK_BIN}/dnf" <<'EOF'
#!/usr/bin/env bash
printf 'dnf %s\n' "$*" >> "$MOCK_LOG"
case " $* " in
    *" makecache "*)
        : > "${MOCK_LOG}.dnf-makecache"
        exit 0
        ;;
esac
if [ -n "${MOCK_DNF_FAIL_PATTERN:-}" ] && [[ "$*" == *"${MOCK_DNF_FAIL_PATTERN}"* ]]; then
    printf 'Error: mock dnf failure (%s)\n' "${MOCK_DNF_FAIL_PATTERN}" >&2
    exit 1
fi
if [ "${MOCK_DNF_REQUIRE_MAKECACHE:-0}" = "1" ] && [[ " $* " == *" install "* ]] && [ ! -f "${MOCK_LOG}.dnf-makecache" ]; then
    printf 'Error: mock: dnf makecache was not run before install\n' >&2
    exit 1
fi
if [ "${1:-}" = "install" ] && [[ " $* " == *" caddy "* ]]; then
    cp "$MOCK_CADDY_TEMPLATE" "${RP_TEST_BIN}/caddy"
    chmod +x "${RP_TEST_BIN}/caddy"
fi
exit "${MOCK_DNF_EXIT:-0}"
EOF
    chmod +x "${RP_MOCK_BIN}/dnf"

    MOCK_CADDY_TEMPLATE="${RP_MOCK_BIN}/caddy"
}

# rp_make_toolbox <dir> <mock 名称...>：最小 PATH，含基础工具符号链接 + 指定 mock。
rp_make_toolbox() {
    local dir="$1"
    shift
    rm -rf "$dir"
    mkdir -p "$dir"
    local cmd resolved
    for cmd in $RP_BASE_TOOLS; do
        resolved="$(command -v "$cmd" 2>/dev/null || true)"
        if [ -n "$resolved" ]; then
            ln -sf "$resolved" "${dir}/${cmd}"
        fi
    done
    for cmd in "$@"; do
        cp "${RP_MOCK_BIN}/${cmd}" "${dir}/${cmd}"
        chmod +x "${dir}/${cmd}"
    done
}

# 在子 shell 里 source 安装脚本，把所有系统路径指到临时根目录，再执行指定命令。
# shellcheck disable=SC2016
RP_PRELUDE='
set -euo pipefail
source "$TEST_CANONICAL"
RELEASE_PUBKEY_PEM="$TEST_PUBKEY_PEM"
check_root() { :; }
ensure_service_account() { return 1; }
FAKE_ROOT="$TEST_FAKE_ROOT"
BINARY_DIR="${FAKE_ROOT}/usr/local/bin"
BINARY_PATH="${BINARY_DIR}/wait-monitor"
DATA_DIR="${FAKE_ROOT}/opt/wait-monitor"
LEGACY_BINARY_PATH="${DATA_DIR}/wait-monitor"
SERVICE_DATA_DIR="${DATA_DIR}/data"
SYSTEMD_UNIT_DIR="${FAKE_ROOT}/etc/systemd/system"
RP_STATE_DIR="${FAKE_ROOT}/etc/wait-monitor"
RP_STATE_FILE="${RP_STATE_DIR}/reverse-proxy.state"
NGINX_CONF_DIR="${FAKE_ROOT}/etc/nginx"
CADDY_CONF_DIR="${FAKE_ROOT}/etc/caddy"
LETSENCRYPT_LIVE_DIR="${FAKE_ROOT}/etc/letsencrypt/live"
CADDY_APT_KEYRING="${FAKE_ROOT}/usr/share/keyrings/caddy-stable-archive-keyring.gpg"
CADDY_APT_LIST="${FAKE_ROOT}/etc/apt/sources.list.d/caddy-stable.list"
'

rp_run() {
    local fake_root="$1" script="$2" path
    if [ "${RP_TEST_PATH_ONLY:-0}" = "1" ]; then
        path="${RP_TEST_BIN}"
    else
        path="${RP_TEST_BIN:-${RP_MOCK_BIN}}:${MOCK_BIN}:${PATH}"
    fi
    env \
        PATH="$path" \
        TMPDIR="${RP_TMPDIR:-${TMPDIR:-/tmp}}" \
        MOCK_LOG="$MOCK_LOG" \
        MOCK_ASSET_DIR="$ASSET_DIR" \
        TEST_CANONICAL="$CANONICAL" \
        TEST_PUBKEY_PEM="$TEST_PUBKEY_PEM" \
        TEST_FAKE_ROOT="$fake_root" \
        RP_TEST_BIN="${RP_TEST_BIN:-${RP_MOCK_BIN}}" \
        MOCK_CADDY_TEMPLATE="${MOCK_CADDY_TEMPLATE:-}" \
        WAIT_ALLOW_ROOT=1 \
        bash -c "${RP_PRELUDE}
${script}"
}

rp_run_ok() {
    local root="$1" script="$2"
    RP_LAST_LOG="${TEST_ROOT}/rp-last-run.log"
    if ! rp_run "$root" "$script" > "$RP_LAST_LOG" 2>&1; then
        cat "$RP_LAST_LOG" >&2
        fail "installer command failed: ${script}"
    fi
}

rp_run_fail() {
    local root="$1" script="$2"
    RP_LAST_LOG="${TEST_ROOT}/rp-last-run.log"
    if rp_run "$root" "$script" > "$RP_LAST_LOG" 2>&1; then
        cat "$RP_LAST_LOG" >&2
        fail "installer command unexpectedly succeeded: ${script}"
    fi
}

rp_new_root() {
    local name="$1"
    local root="${TEST_ROOT}/rp-${name}"
    rm -rf "$root"
    mkdir -p "${root}/etc/systemd/system" "${root}/etc/nginx/conf.d" "${root}/etc/caddy/conf.d"
    cat > "${root}/etc/systemd/system/wait-monitor.service" <<'EOF'
[Unit]
Description=Wait Monitor Service
After=network.target

[Service]
Type=simple
ExecStart=/usr/local/bin/wait-monitor server -l 0.0.0.0:25774 --extra-flag keep-me
WorkingDirectory=/opt/wait-monitor
Restart=always
User=wait-monitor
Group=wait-monitor
CapabilityBoundingSet=

[Install]
WantedBy=multi-user.target
EOF
    printf '%s' "$root"
}

# a) 默认安装流程不变：不创建任何反向代理文件，也不调用 nginx / caddy / certbot。
test_install_default_creates_no_reverse_proxy() {
    local root
    root="$(rp_new_root install-default)"
    rp_reset_log
    rp_run_ok "$root" 'install_default'
    [ -f "${root}/usr/local/bin/wait-monitor" ] || fail "default install did not place the binary"
    assert_file_contains "${root}/etc/systemd/system/wait-monitor.service" \
        "ExecStart=${root}/usr/local/bin/wait-monitor server -l 0.0.0.0:25774"
    assert_path_absent "${root}/etc/nginx/conf.d/wait-monitor.conf"
    assert_path_absent "${root}/etc/nginx/sites-available/wait-monitor.conf"
    assert_path_absent "${root}/etc/nginx/sites-enabled/wait-monitor.conf"
    assert_path_absent "${root}/etc/caddy/conf.d/wait-monitor.caddy"
    assert_path_absent "${root}/etc/caddy/Caddyfile"
    assert_path_absent "${root}/etc/wait-monitor"
    assert_log_not_contains "nginx "
    assert_log_not_contains "caddy "
    assert_log_not_contains "certbot"
    assert_log_not_contains "apt-get"
    assert_log_not_contains "dnf "
}

# b) Caddy：配置、修改域名/端口幂等更新、主 Caddyfile 的 import 处理与授权门控。
test_caddy_configure_is_idempotent() {
    local root main frag frag_backup other
    root="$(rp_new_root caddy)"
    main="${root}/etc/caddy/Caddyfile"
    frag="${root}/etc/caddy/conf.d/wait-monitor.caddy"
    other="${root}/etc/caddy/conf.d/other.caddy"
    printf 'example.org {\n\trespond "ok"\n}\n' > "$main"
    cp "$main" "${root}/Caddyfile.orig"
    printf 'other.example.net {\n\trespond "other"\n}\n' > "$other"
    cp "$other" "${root}/other.orig"

    # 1. 主 Caddyfile 未 import conf.d 且没有 --yes：拒绝修改主配置，不写任何文件
    rp_reset_log
    rp_run_fail "$root" 'main --reverse-proxy caddy --domain monitor.example.com --email admin@example.com'
    assert_files_equal "$main" "${root}/Caddyfile.orig"
    assert_path_absent "$frag"
    assert_path_absent "${root}/etc/wait-monitor/reverse-proxy.state"
    assert_log_not_contains "caddy validate"
    assert_log_not_contains "systemctl reload"
    assert_file_contains "$RP_LAST_LOG" "未加 --yes，不会修改主配置"

    # 2. 带 --yes：写入片段 + 追加 import + validate + reload
    rp_reset_log
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain Monitor.Example.com --email admin@example.com --yes'
    assert_file_contains "$frag" "$RP_MARKER_TEXT"
    assert_file_contains "$frag" "monitor.example.com {"
    assert_file_contains "$frag" 'tls "admin@example.com"'
    assert_file_contains "$frag" "reverse_proxy 127.0.0.1:25774"
    assert_file_contains "$main" "example.org {"
    assert_file_contains "$main" "$RP_CADDY_COMMENT_TEXT"
    assert_file_contains "$main" "$RP_CADDY_IMPORT_TEXT"
    assert_files_equal "$other" "${root}/other.orig"
    assert_file_contains "${root}/etc/wait-monitor/reverse-proxy.state" "RP_TYPE=caddy"
    assert_file_contains "${root}/etc/wait-monitor/reverse-proxy.state" "RP_DOMAIN=monitor.example.com"
    assert_file_contains "${root}/etc/wait-monitor/reverse-proxy.state" "RP_PORT=25774"
    assert_file_contains "${root}/etc/wait-monitor/reverse-proxy.state" "RP_CADDY_MAIN_CHANGED=import-added"
    assert_log_contains "caddy validate --config ${main} --adapter caddyfile"
    assert_log_contains "systemctl reload caddy.service"

    # 3. 修改域名与端口：不再需要 --yes（主配置已 import），原地覆盖，import 不重复
    cp "$frag" "${root}/frag.before"
    rp_reset_log
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain panel.example.net --port 30000'
    assert_file_contains "$frag" "panel.example.net {"
    assert_file_not_contains "$frag" "monitor.example.com"
    assert_file_contains "$frag" "reverse_proxy 127.0.0.1:30000"
    assert_file_not_contains "$frag" "tls "
    [ "$(grep -Fc -- "$RP_CADDY_IMPORT_TEXT" "$main")" -eq 1 ] \
        || fail "import line duplicated in main Caddyfile after update"
    [ "$(grep -Fc -- "$RP_CADDY_COMMENT_TEXT" "$main")" -eq 1 ] \
        || fail "import comment duplicated in main Caddyfile after update"
    assert_files_equal "$other" "${root}/other.orig"
    [ "$(rp_list_dir "${root}/etc/caddy/conf.d")" = "other.caddy wait-monitor.caddy " ] \
        || fail "unexpected files left in caddy conf.d: $(rp_list_dir "${root}/etc/caddy/conf.d")"
    assert_file_contains "${root}/etc/wait-monitor/reverse-proxy.state" "RP_DOMAIN=panel.example.net"
    assert_file_contains "${root}/etc/wait-monitor/reverse-proxy.state" "RP_PORT=30000"
    assert_log_contains "systemctl reload caddy.service"
    frag_backup="${root}/frag.before"
    [ -f "$frag_backup" ] || fail "test setup lost frag backup"

    # 4. 状态查询命令
    rp_reset_log
    rp_run_ok "$root" 'main --reverse-proxy-status'
    assert_file_contains "$RP_LAST_LOG" "panel.example.net"
    assert_file_contains "$RP_LAST_LOG" "$frag"
}

# d) Caddy：validate 失败、reload 失败都要回滚到原配置。
test_caddy_validate_and_reload_failure_roll_back() {
    local root main frag
    root="$(rp_new_root caddy-rollback)"
    main="${root}/etc/caddy/Caddyfile"
    frag="${root}/etc/caddy/conf.d/wait-monitor.caddy"
    printf 'example.org {\n\trespond "ok"\n}\n' > "$main"
    cp "$main" "${root}/Caddyfile.orig"

    # 1. 首次配置就 validate 失败：不留下片段，也不留下对主 Caddyfile 的修改
    export MOCK_CADDY_VALIDATE_EXIT=1
    rp_reset_log
    rp_run_fail "$root" 'main --reverse-proxy caddy --domain monitor.example.com --yes'
    unset MOCK_CADDY_VALIDATE_EXIT
    assert_path_absent "$frag"
    assert_files_equal "$main" "${root}/Caddyfile.orig"
    assert_path_absent "${root}/etc/wait-monitor/reverse-proxy.state"
    assert_log_not_contains "systemctl reload"
    assert_file_contains "$RP_LAST_LOG" "配置校验失败，已恢复原配置"
    assert_file_contains "$RP_LAST_LOG" "simulated invalid config"

    # 2. 已有一份正常配置，修改时 validate 失败：旧片段原样保留
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain first.example.com --yes'
    cp "$frag" "${root}/frag.good"
    export MOCK_CADDY_VALIDATE_EXIT=1
    rp_run_fail "$root" 'main --reverse-proxy caddy --domain second.example.com --port 30000'
    unset MOCK_CADDY_VALIDATE_EXIT
    assert_files_equal "$frag" "${root}/frag.good"
    assert_file_contains "${root}/etc/wait-monitor/reverse-proxy.state" "RP_DOMAIN=first.example.com"
    assert_file_contains "$main" "$RP_CADDY_IMPORT_TEXT"

    # 3. reload 失败：同样回滚
    export MOCK_CADDY_RELOAD_EXIT=1
    rp_run_fail "$root" 'main --reverse-proxy caddy --domain third.example.com'
    unset MOCK_CADDY_RELOAD_EXIT
    assert_files_equal "$frag" "${root}/frag.good"
    assert_file_contains "${root}/etc/wait-monitor/reverse-proxy.state" "RP_DOMAIN=first.example.com"
    assert_file_contains "$RP_LAST_LOG" "reload/启动失败，已恢复原配置"

    # 4. 反代服务未运行：不带 --yes 不自动启动，配置仍写入
    rp_reset_log
    export MOCK_CADDY_ACTIVE=0
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain fourth.example.com'
    assert_file_contains "$frag" "fourth.example.com {"
    assert_log_not_contains "systemctl start caddy.service"
    # 带 --yes 时启动；启动失败则回滚
    rp_reset_log
    export MOCK_CADDY_START_EXIT=1
    rp_run_fail "$root" 'main --reverse-proxy caddy --domain fifth.example.com --yes'
    unset MOCK_CADDY_START_EXIT MOCK_CADDY_ACTIVE
    assert_file_contains "$frag" "fourth.example.com {"
    assert_log_contains "systemctl start caddy.service"
    assert_file_contains "$RP_LAST_LOG" "reload/启动失败，已恢复原配置"
}

# c) Nginx：WebSocket 头、独立配置文件、不碰别人的 conf.d 与 server_name。
test_nginx_config_has_websocket_headers_and_keeps_other_sites() {
    local root conf other expected
    root="$(rp_new_root nginx)"
    conf="${root}/etc/nginx/conf.d/wait-monitor.conf"
    other="${root}/etc/nginx/conf.d/other.conf"
    cat > "$other" <<'EOF'
server {
    listen 80;
    server_name other.example.com;
    root /var/www/other;
}
EOF
    cp "$other" "${root}/other.orig"

    # 1. 域名冲突：拒绝抢占别人的 server_name
    rp_reset_log
    rp_run_fail "$root" 'main --reverse-proxy nginx --domain other.example.com'
    assert_path_absent "$conf"
    assert_files_equal "$other" "${root}/other.orig"
    assert_file_contains "$RP_LAST_LOG" "域名 other.example.com 已被"
    assert_file_contains "$RP_LAST_LOG" "拒绝覆盖"

    # 2. 正常配置：写入独立 conf.d 文件，带 WebSocket 与转发头
    rp_reset_log
    rp_run_ok "$root" 'main --reverse-proxy nginx --domain monitor.example.com'
    # shellcheck disable=SC2016
    for expected in \
        "$RP_MARKER_TEXT" \
        'server_name monitor.example.com;' \
        'proxy_pass http://127.0.0.1:25774;' \
        'proxy_http_version 1.1;' \
        'proxy_set_header Upgrade $http_upgrade;' \
        'proxy_set_header Connection $wait_monitor_connection_upgrade;' \
        'proxy_set_header Host $host;' \
        'proxy_set_header X-Real-IP $remote_addr;' \
        'proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;' \
        'proxy_set_header X-Forwarded-Proto $scheme;' \
        'map $http_upgrade $wait_monitor_connection_upgrade {' \
        'listen 80;'
    do
        assert_file_contains "$conf" "$expected"
    done
    assert_file_not_contains "$conf" "listen 443"
    assert_files_equal "$other" "${root}/other.orig"
    assert_log_contains "nginx -t"
    assert_log_contains "systemctl reload nginx.service"
    assert_log_not_contains "certbot"
    assert_file_contains "$RP_LAST_LOG" "当前仅监听 HTTP 80"
    assert_file_contains "$RP_LAST_LOG" "certbot --nginx -d monitor.example.com"

    # 3. 修改端口幂等覆盖，同样不碰 other.conf
    rp_run_ok "$root" 'main --reverse-proxy nginx --domain monitor.example.com --port 31000'
    assert_file_contains "$conf" "proxy_pass http://127.0.0.1:31000;"
    assert_file_not_contains "$conf" "25774"
    assert_files_equal "$other" "${root}/other.orig"
    [ "$(rp_list_dir "${root}/etc/nginx/conf.d")" = "other.conf wait-monitor.conf " ] \
        || fail "unexpected files in nginx conf.d: $(rp_list_dir "${root}/etc/nginx/conf.d")"

    # 4. 目标路径上已存在非本脚本的同名文件：拒绝覆盖，文件原样保留
    local root2 conf2
    root2="$(rp_new_root nginx-foreign)"
    conf2="${root2}/etc/nginx/conf.d/wait-monitor.conf"
    printf 'server {\n    listen 80;\n    server_name handmade.example.com;\n}\n' > "$conf2"
    cp "$conf2" "${root2}/foreign.orig"
    rp_run_fail "$root2" 'main --reverse-proxy nginx --domain monitor.example.com'
    assert_files_equal "$conf2" "${root2}/foreign.orig"
    assert_file_contains "$RP_LAST_LOG" "拒绝覆盖"
}

# c/Debian 布局 + 已有证书 + 清除只删自己的文件
test_nginx_sites_layout_tls_and_clear() {
    local root conf link foreign
    root="$(rp_new_root nginx-sites)"
    mkdir -p "${root}/etc/nginx/sites-available" "${root}/etc/nginx/sites-enabled"
    foreign="${root}/etc/nginx/sites-enabled/foreign"
    printf 'server {\n    listen 80;\n    server_name foreign.example.com;\n}\n' > "$foreign"
    cp "$foreign" "${root}/foreign.orig"
    mkdir -p "${root}/etc/letsencrypt/live/secure.example.com"
    printf 'CERT\n' > "${root}/etc/letsencrypt/live/secure.example.com/fullchain.pem"
    printf 'KEY\n' > "${root}/etc/letsencrypt/live/secure.example.com/privkey.pem"

    rp_run_ok "$root" 'main --reverse-proxy nginx --domain secure.example.com'
    conf="${root}/etc/nginx/sites-available/wait-monitor.conf"
    link="${root}/etc/nginx/sites-enabled/wait-monitor.conf"
    [ -f "$conf" ] || fail "sites-available config missing"
    [ -L "$link" ] || fail "sites-enabled symlink missing"
    [ "$(readlink "$link")" = "$conf" ] || fail "sites-enabled symlink points to wrong target"
    assert_path_absent "${root}/etc/nginx/conf.d/wait-monitor.conf"
    assert_file_contains "$conf" "listen 443 ssl;"
    assert_file_contains "$conf" "ssl_certificate ${root}/etc/letsencrypt/live/secure.example.com/fullchain.pem;"
    assert_file_contains "$conf" "ssl_certificate_key ${root}/etc/letsencrypt/live/secure.example.com/privkey.pem;"
    assert_file_contains "$conf" "return 301 https://\$host\$request_uri;"
    assert_file_contains "$conf" "proxy_set_header Upgrade \$http_upgrade;"
    assert_file_contains "$conf" "proxy_set_header X-Forwarded-Proto \$scheme;"
    assert_file_contains "${root}/etc/wait-monitor/reverse-proxy.state" "RP_CONF_PATH=${conf}"
    assert_files_equal "$foreign" "${root}/foreign.orig"

    # 复用已有证书时不应调用 certbot
    rp_reset_log
    rp_run_ok "$root" 'main --remove-reverse-proxy'
    assert_path_absent "$conf"
    assert_path_absent "$link"
    assert_files_equal "$foreign" "${root}/foreign.orig"
    assert_path_absent "${root}/etc/wait-monitor/reverse-proxy.state"
    assert_log_contains "nginx -t"
    assert_log_contains "systemctl reload nginx.service"
    assert_log_not_contains "certbot"

    # 清除后再次清除：幂等，什么都不删
    rp_reset_log
    rp_run_ok "$root" 'main --remove-reverse-proxy'
    assert_file_contains "$RP_LAST_LOG" "未发现本脚本管理的反向代理配置"
    assert_files_equal "$foreign" "${root}/foreign.orig"
}

# 证书接入：certbot 需显式同意；成功后会重新生成 TLS 配置；失败时保留 HTTP 配置并报错
test_nginx_certbot_consent_and_tls_upgrade() {
    local root conf
    root="$(rp_new_root nginx-certbot)"
    conf="${root}/etc/nginx/conf.d/wait-monitor.conf"

    # 1. 未加 --certbot：不调用 certbot，配置为 HTTP 80
    rp_reset_log
    rp_run_ok "$root" 'main --reverse-proxy nginx --domain monitor.example.com'
    assert_log_not_contains "certbot"
    assert_file_not_contains "$conf" "listen 443"

    # 2. 显式 --certbot：调用 certbot，签发后重新生成配置接入 TLS
    rp_reset_log
    export MOCK_CERTBOT_CERT_DIR="${root}/etc/letsencrypt/live"
    rp_run_ok "$root" 'main --reverse-proxy nginx --domain monitor.example.com --certbot --email admin@example.com'
    assert_log_contains "certbot --nginx -d monitor.example.com --non-interactive --agree-tos --redirect --email admin@example.com"
    assert_file_contains "$conf" "listen 443 ssl;"
    assert_file_contains "$conf" "ssl_certificate ${root}/etc/letsencrypt/live/monitor.example.com/fullchain.pem;"
    assert_file_contains "$conf" "proxy_set_header Upgrade \$http_upgrade;"

    # 3. certbot 失败：报错返回非零，但 HTTP 反代配置仍然保留可用
    local root2 conf2
    root2="$(rp_new_root nginx-certbot-fail)"
    conf2="${root2}/etc/nginx/conf.d/wait-monitor.conf"
    export MOCK_CERTBOT_EXIT=1
    rp_reset_log
    rp_run_fail "$root2" 'main --reverse-proxy nginx --domain monitor.example.com --certbot'
    unset MOCK_CERTBOT_EXIT MOCK_CERTBOT_CERT_DIR
    assert_log_contains "certbot --nginx"
    [ -f "$conf2" ] || fail "HTTP config should remain after certbot failure"
    assert_file_contains "$conf2" "listen 80;"
    assert_file_not_contains "$conf2" "listen 443"
    assert_file_contains "$RP_LAST_LOG" "HTTP(80) 反向代理配置仍然生效"
}

# d) Nginx：validate / reload 失败回滚（含新建时清理软链）
test_nginx_validate_and_reload_failure_roll_back() {
    local root conf
    root="$(rp_new_root nginx-rollback)"
    conf="${root}/etc/nginx/conf.d/wait-monitor.conf"

    # 1. 首次即失败：不留配置
    export MOCK_NGINX_T_EXIT=1
    rp_reset_log
    rp_run_fail "$root" 'main --reverse-proxy nginx --domain monitor.example.com'
    unset MOCK_NGINX_T_EXIT
    assert_path_absent "$conf"
    assert_log_not_contains "systemctl reload"
    assert_file_contains "$RP_LAST_LOG" "配置校验失败，已恢复原配置"

    # 2. 已有一份正常配置，修改时失败：旧配置原样保留
    rp_run_ok "$root" 'main --reverse-proxy nginx --domain first.example.com'
    cp "$conf" "${root}/conf.good"
    export MOCK_NGINX_T_EXIT=1
    rp_run_fail "$root" 'main --reverse-proxy nginx --domain second.example.com --port 30000'
    unset MOCK_NGINX_T_EXIT
    assert_files_equal "$conf" "${root}/conf.good"
    assert_file_contains "${root}/etc/wait-monitor/reverse-proxy.state" "RP_DOMAIN=first.example.com"

    # 3. reload 失败：回滚
    export MOCK_NGINX_RELOAD_EXIT=1
    rp_run_fail "$root" 'main --reverse-proxy nginx --domain third.example.com'
    unset MOCK_NGINX_RELOAD_EXIT
    assert_files_equal "$conf" "${root}/conf.good"
    assert_file_contains "$RP_LAST_LOG" "reload/启动失败，已恢复原配置"

    # 4. Debian 布局首次失败时要连软链一起清理
    local root2
    root2="$(rp_new_root nginx-rollback-sites)"
    mkdir -p "${root2}/etc/nginx/sites-available" "${root2}/etc/nginx/sites-enabled"
    export MOCK_NGINX_T_EXIT=1
    rp_run_fail "$root2" 'main --reverse-proxy nginx --domain monitor.example.com'
    unset MOCK_NGINX_T_EXIT
    assert_path_absent "${root2}/etc/nginx/sites-available/wait-monitor.conf"
    assert_path_absent "${root2}/etc/nginx/sites-enabled/wait-monitor.conf"
}

# e) 清除反代：只删本脚本文件，保留其他站点配置；主 Caddyfile 精确还原
test_clear_removes_only_managed_config() {
    local root main frag other conf
    root="$(rp_new_root clear-caddy-other)"
    main="${root}/etc/caddy/Caddyfile"
    frag="${root}/etc/caddy/conf.d/wait-monitor.caddy"
    other="${root}/etc/caddy/conf.d/other.caddy"
    printf 'example.org {\n\trespond "ok"\n}\n' > "$main"
    printf 'other.example.net {\n\trespond "other"\n}\n' > "$other"
    cp "$other" "${root}/other.orig"
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain monitor.example.com --yes'
    assert_file_contains "$main" "$RP_CADDY_IMPORT_TEXT"
    rp_reset_log
    rp_run_ok "$root" 'main --remove-reverse-proxy'
    assert_path_absent "$frag"
    assert_path_absent "${root}/etc/wait-monitor/reverse-proxy.state"
    assert_files_equal "$other" "${root}/other.orig"
    # conf.d 里还有其他站点 → 保留 import 行，避免误伤其他站点
    assert_file_contains "$main" "$RP_CADDY_IMPORT_TEXT"
    assert_file_contains "$main" "example.org {"
    assert_log_contains "systemctl reload caddy.service"

    # 没有其他 conf.d 文件时：import 行连同注释精确移除，主文件逐字节还原
    root="$(rp_new_root clear-caddy-only)"
    main="${root}/etc/caddy/Caddyfile"
    frag="${root}/etc/caddy/conf.d/wait-monitor.caddy"
    printf 'example.org {\n\trespond "ok"\n}\n' > "$main"
    cp "$main" "${root}/Caddyfile.orig"
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain monitor.example.com --yes'
    assert_file_contains "$main" "$RP_CADDY_IMPORT_TEXT"
    rp_run_ok "$root" 'main --remove-reverse-proxy'
    assert_path_absent "$frag"
    assert_files_equal "$main" "${root}/Caddyfile.orig"

    # 主 Caddyfile 由脚本创建：清除后删除空主配置
    root="$(rp_new_root clear-caddy-created)"
    main="${root}/etc/caddy/Caddyfile"
    frag="${root}/etc/caddy/conf.d/wait-monitor.caddy"
    rm -f "$main"
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain monitor.example.com --yes'
    assert_file_contains "$main" "$RP_CADDY_IMPORT_TEXT"
    rp_run_ok "$root" 'main --remove-reverse-proxy'
    assert_path_absent "$frag"
    assert_path_absent "$main"

    # 目标路径上是别人的文件（没有本脚本标记）且无状态：清除时不删除
    root="$(rp_new_root clear-foreign)"
    frag="${root}/etc/caddy/conf.d/wait-monitor.caddy"
    printf 'handmade.example.com {\n\trespond "mine"\n}\n' > "$frag"
    cp "$frag" "${root}/foreign.orig"
    rp_run_ok "$root" 'main --remove-reverse-proxy'
    assert_file_contains "$RP_LAST_LOG" "未发现本脚本管理的反向代理配置"
    assert_files_equal "$frag" "${root}/foreign.orig"

    # Nginx：只删 wait-monitor.conf
    root="$(rp_new_root clear-nginx)"
    conf="${root}/etc/nginx/conf.d/wait-monitor.conf"
    other="${root}/etc/nginx/conf.d/other.conf"
    printf 'server {\n    listen 80;\n    server_name other.example.com;\n}\n' > "$other"
    cp "$other" "${root}/other.orig"
    rp_run_ok "$root" 'main --reverse-proxy nginx --domain monitor.example.com'
    rp_run_ok "$root" 'main --remove-reverse-proxy'
    assert_path_absent "$conf"
    assert_files_equal "$other" "${root}/other.orig"

    # 清除过程中 reload 失败 → 回滚，配置与状态都恢复
    root="$(rp_new_root clear-rollback)"
    frag="${root}/etc/caddy/conf.d/wait-monitor.caddy"
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain monitor.example.com --yes'
    cp "$frag" "${root}/frag.good"
    export MOCK_CADDY_RELOAD_EXIT=1
    rp_run_fail "$root" 'main --remove-reverse-proxy'
    unset MOCK_CADDY_RELOAD_EXIT
    assert_files_equal "$frag" "${root}/frag.good"
    assert_file_contains "${root}/etc/wait-monitor/reverse-proxy.state" "RP_DOMAIN=monitor.example.com"
}

# f) 卸载主程序时联动清理反代配置
test_uninstall_cleans_reverse_proxy() {
    local root frag
    root="$(rp_new_root uninstall-rp)"
    frag="${root}/etc/caddy/conf.d/wait-monitor.caddy"
    rp_run_ok "$root" 'install_default'
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain monitor.example.com --yes'
    [ -f "$frag" ] || fail "reverse proxy not configured before uninstall"

    # 非交互卸载必须带 --yes
    rp_run_fail "$root" 'main --uninstall'
    [ -f "${root}/usr/local/bin/wait-monitor" ] || fail "uninstall without --yes removed the binary"

    # --uninstall --yes：删除服务/二进制，并联动清理反代
    rp_reset_log
    rp_run_ok "$root" 'main --uninstall --yes'
    assert_path_absent "${root}/usr/local/bin/wait-monitor"
    assert_path_absent "${root}/etc/systemd/system/wait-monitor.service"
    assert_path_absent "$frag"
    assert_path_absent "${root}/etc/caddy/Caddyfile"
    assert_path_absent "${root}/etc/wait-monitor/reverse-proxy.state"
    assert_log_contains "systemctl reload caddy.service"

    # --keep-reverse-proxy：保留反代配置
    root="$(rp_new_root uninstall-rp-keep)"
    frag="${root}/etc/caddy/conf.d/wait-monitor.caddy"
    rp_run_ok "$root" 'install_default'
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain monitor.example.com --yes'
    rp_run_ok "$root" 'main --uninstall --yes --keep-reverse-proxy'
    assert_path_absent "${root}/usr/local/bin/wait-monitor"
    [ -f "$frag" ] || fail "--keep-reverse-proxy did not keep the reverse proxy config"

    # 主程序已不在但残留反代配置：--uninstall --yes 仍能清理
    root="$(rp_new_root uninstall-rp-orphan)"
    frag="${root}/etc/caddy/conf.d/wait-monitor.caddy"
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain monitor.example.com --yes'
    rp_run_ok "$root" 'main --uninstall --yes'
    assert_path_absent "$frag"
    assert_path_absent "${root}/etc/wait-monitor/reverse-proxy.state"
}

# 交互式卸载：确认提示仍默认 Y；同意后联动询问是否清除反代配置
test_interactive_uninstall_prompts_for_reverse_proxy() {
    local root frag
    root="$(rp_new_root uninstall-interactive)"
    frag="${root}/etc/caddy/conf.d/wait-monitor.caddy"
    rp_run_ok "$root" 'install_default'
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain monitor.example.com --yes'

    # 回答 n → 取消卸载，二进制与反代配置都保留
    printf 'n\n' | rp_run "$root" 'uninstall_wait' > "${TEST_ROOT}/rp-uninstall-n.log" 2>&1 \
        || fail "interactive uninstall cancel failed"
    assert_file_contains "${TEST_ROOT}/rp-uninstall-n.log" "已取消"
    [ -f "${root}/usr/local/bin/wait-monitor" ] || fail "cancelled uninstall removed the binary"
    [ -f "$frag" ] || fail "cancelled uninstall removed the reverse proxy config"

    # 回答 y(卸载) + n(保留数据目录) + n(保留反代) → 二进制删除，数据和反代保留
    printf 'y\nn\nn\n' | rp_run "$root" 'uninstall_wait' > "${TEST_ROOT}/rp-uninstall-y-n.log" 2>&1 \
        || { cat "${TEST_ROOT}/rp-uninstall-y-n.log" >&2; fail "interactive uninstall (keep rp) failed"; }
    assert_path_absent "${root}/usr/local/bin/wait-monitor"
    [ -f "$frag" ] || fail "declined reverse-proxy cleanup still removed the config"

    # 回答 y(卸载) + n(保留数据目录) + y(清除反代) → 二进制与反代删除，数据保留
    root="$(rp_new_root uninstall-interactive-both)"
    frag="${root}/etc/caddy/conf.d/wait-monitor.caddy"
    rp_run_ok "$root" 'install_default'
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain monitor.example.com --yes'
    printf 'y\nn\ny\n' | rp_run "$root" 'uninstall_wait' > "${TEST_ROOT}/rp-uninstall-y-y.log" 2>&1 \
        || { cat "${TEST_ROOT}/rp-uninstall-y-y.log" >&2; fail "interactive uninstall (clear rp) failed"; }
    assert_path_absent "${root}/usr/local/bin/wait-monitor"
    assert_path_absent "$frag"
    assert_path_absent "${root}/etc/wait-monitor/reverse-proxy.state"
}

# 已有旧数据但缺少初始凭据文件：安装收尾应明确说明沿用原账户并提示重置管理员密码
test_install_existing_data_without_credentials_shows_reset_hint() {
    local root
    root="$(rp_new_root existing-data-no-creds)"
    mkdir -p "${root}/opt/wait-monitor/data"
    printf 'db' > "${root}/opt/wait-monitor/data/wait.db"
    rp_run_ok "$root" 'install_default'
    assert_file_contains "$RP_LAST_LOG" "检测到已有旧数据"
    assert_file_contains "$RP_LAST_LOG" "沿用原账户"
    assert_file_contains "$RP_LAST_LOG" "初始密码只在首次全新安装时生成"
    assert_file_contains "$RP_LAST_LOG" "重置管理员密码"
    assert_file_contains "$RP_LAST_LOG" "--reset-password"
    assert_file_not_contains "$RP_LAST_LOG" "未能读取初始凭据文件"
}

rp_write_reset_mock_binary() {
    local path="$1"
    mkdir -p "$(dirname "$path")"
    cat > "$path" <<'EOF'
#!/usr/bin/env bash
printf 'wait-monitor cwd=%s args=%s\n' "$PWD" "$*" >> "$MOCK_LOG"
if [ -n "${MOCK_WAIT_RESET_STDIN_FILE:-}" ]; then
    cat > "$MOCK_WAIT_RESET_STDIN_FILE"
else
    cat > /dev/null
fi
if [ -n "${MOCK_WAIT_RESET_OUTPUT:-}" ]; then
    printf '%s\n' "$MOCK_WAIT_RESET_OUTPUT"
fi
exit "${MOCK_WAIT_RESET_EXIT:-0}"
EOF
    chmod +x "$path"
}

rp_prepare_reset_root() {
    local root="$1"
    mkdir -p "${root}/opt/wait-monitor/data"
    printf 'db' > "${root}/opt/wait-monitor/data/wait.db"
    rp_write_reset_mock_binary "${root}/usr/local/bin/wait-monitor"
}

# 重置管理员密码：CLI 默认 admin / 指定用户、隐藏输入二次确认、stdin 传递、校验与失败原因、服务用户 & 工作目录
test_reset_admin_password_flow() {
    local root bin root_cwd
    root="$(rp_new_root reset-password)"
    rp_prepare_reset_root "$root"
    root_cwd="$(printf '%s' "${root}/opt/wait-monitor" | sed 's|//|/|g')"
    export MOCK_WAIT_RESET_STDIN_FILE="${root}/reset-stdin.txt"

    # 1. 默认 admin：密码经 stdin 传给 chpasswd，命令行参数与 mock 日志中不出现密码
    rp_reset_log
    printf 'newpass123\nnewpass123\n' | rp_run "$root" 'main --reset-password' > "${TEST_ROOT}/reset-ok.log" 2>&1 \
        || { cat "${TEST_ROOT}/reset-ok.log" >&2; fail "reset-password default user failed"; }
    assert_file_contains "$MOCK_LOG" "wait-monitor cwd=${root_cwd} args=chpasswd --user admin --password-stdin"
    assert_file_contains "$MOCK_WAIT_RESET_STDIN_FILE" "newpass123"
    assert_file_not_contains "$MOCK_LOG" "newpass123"
    assert_file_contains "${TEST_ROOT}/reset-ok.log" "管理员 admin 的密码已重置"
    assert_file_contains "${TEST_ROOT}/reset-ok.log" "登录会话已失效"
    # 隐藏输入必须有明确中文提示，避免看起来卡住
    assert_file_contains "${TEST_ROOT}/reset-ok.log" "请输入新密码（至少 8 位，输入时不回显）"
    assert_file_contains "${TEST_ROOT}/reset-ok.log" "请再次输入新密码以确认"

    # 2. 指定用户名
    rp_reset_log
    printf 'anotherpass9\nanotherpass9\n' | rp_run "$root" 'main --reset-password operator' > "${TEST_ROOT}/reset-operator.log" 2>&1 \
        || { cat "${TEST_ROOT}/reset-operator.log" >&2; fail "reset-password custom user failed"; }
    assert_file_contains "$MOCK_LOG" "args=chpasswd --user operator --password-stdin"
    assert_file_contains "${TEST_ROOT}/reset-operator.log" "管理员 operator 的密码已重置"

    # 3. 空密码被拒绝，随后可重新输入合法密码
    rp_reset_log
    printf '\nnewpass123\nnewpass123\n' | rp_run "$root" 'main --reset-password' > "${TEST_ROOT}/reset-empty.log" 2>&1 \
        || { cat "${TEST_ROOT}/reset-empty.log" >&2; fail "reset-password after empty password failed"; }
    assert_file_contains "${TEST_ROOT}/reset-empty.log" "密码不能为空"
    assert_file_contains "${TEST_ROOT}/reset-empty.log" "管理员 admin 的密码已重置"

    # 4. 过短密码被拒绝
    rp_reset_log
    printf 'short\nnewpass123\nnewpass123\n' | rp_run "$root" 'main --reset-password' > "${TEST_ROOT}/reset-short.log" 2>&1 \
        || { cat "${TEST_ROOT}/reset-short.log" >&2; fail "reset-password after short password failed"; }
    assert_file_contains "${TEST_ROOT}/reset-short.log" "密码长度至少 8 位"
    assert_file_contains "${TEST_ROOT}/reset-short.log" "管理员 admin 的密码已重置"

    # 5. 两次输入不一致：提示后重试成功
    rp_reset_log
    printf 'newpass123\nwrongpass1\nnewpass456\nnewpass456\n' | rp_run "$root" 'main --reset-password' > "${TEST_ROOT}/reset-mismatch.log" 2>&1 \
        || { cat "${TEST_ROOT}/reset-mismatch.log" >&2; fail "reset-password after mismatch failed"; }
    assert_file_contains "${TEST_ROOT}/reset-mismatch.log" "两次输入的密码不一致"
    assert_file_contains "${TEST_ROOT}/reset-mismatch.log" "管理员 admin 的密码已重置"
    assert_file_contains "$MOCK_WAIT_RESET_STDIN_FILE" "newpass456"

    # 6. 连续 3 次不一致：失败且不调用 wait-monitor
    rp_reset_log
    if printf 'aaaa1111\nbbbb2222\ncccc3333\ndddd4444\neeee5555\nffff6666\n' \
        | rp_run "$root" 'main --reset-password' > "${TEST_ROOT}/reset-mismatch-fail.log" 2>&1; then
        fail "reset-password succeeded after 3 mismatches"
    fi
    assert_file_contains "${TEST_ROOT}/reset-mismatch-fail.log" "密码输入失败次数过多"
    assert_log_not_contains "wait-monitor"

    # 7. stdin EOF：明确报错
    rp_reset_log
    if rp_run "$root" 'main --reset-password' </dev/null > "${TEST_ROOT}/reset-eof.log" 2>&1; then
        fail "reset-password with EOF stdin unexpectedly succeeded"
    fi
    assert_file_contains "${TEST_ROOT}/reset-eof.log" "无法读取密码输入"
    assert_log_not_contains "wait-monitor"

    # 8. 非法用户名
    rp_run_fail "$root" 'main --reset-password bad/name'
    assert_file_contains "$RP_LAST_LOG" "用户名格式无效"

    # 9. chpasswd 失败：透出原因并提示用户名不存在
    rp_reset_log
    export MOCK_WAIT_RESET_EXIT=1 MOCK_WAIT_RESET_OUTPUT='user "ghost" not found'
    reset_status=0
    printf 'newpass123\nnewpass123\n' | rp_run "$root" 'main --reset-password ghost' > "${TEST_ROOT}/reset-fail.log" 2>&1 || reset_status=$?
    unset MOCK_WAIT_RESET_EXIT MOCK_WAIT_RESET_OUTPUT
    [ "$reset_status" -ne 0 ] || fail "reset-password unexpectedly succeeded when chpasswd failed"
    assert_file_contains "${TEST_ROOT}/reset-fail.log" "重置管理员密码失败"
    assert_file_contains "${TEST_ROOT}/reset-fail.log" "用户 ghost 不存在"
    assert_file_not_contains "${TEST_ROOT}/reset-fail.log" "sudo -u"

    # 10. 数据库文件不存在 / 未安装
    local root_nodb
    root_nodb="$(rp_new_root reset-password-nodb)"
    rp_write_reset_mock_binary "${root_nodb}/usr/local/bin/wait-monitor"
    rp_run_fail "$root_nodb" 'main --reset-password'
    assert_file_contains "$RP_LAST_LOG" "未找到数据库文件"
    rp_run_fail "$(rp_new_root reset-password-noinstall)" 'main --reset-password'
    assert_file_contains "$RP_LAST_LOG" "未检测到 wait-monitor 可执行文件"

    # 11. 以服务用户执行：id/runuser mock → runuser -u wait-monitor -- ... chpasswd（保持工作目录）
    bin="${TEST_ROOT}/rp-reset-user-bin"
    rm -rf "$bin"
    mkdir -p "$bin"
    cat > "${bin}/id" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "-u" ] && [ "${2:-}" = "wait-monitor" ]; then
    echo 0
    exit 0
fi
exec /usr/bin/id "$@"
EOF
    chmod +x "${bin}/id"
    cat > "${bin}/runuser" <<'EOF'
#!/usr/bin/env bash
printf 'runuser %s\n' "$*" >> "$MOCK_LOG"
while [ $# -gt 0 ] && [ "$1" != "--" ]; do
    shift
done
shift || true
exec "$@"
EOF
    chmod +x "${bin}/runuser"
    export RP_TEST_BIN="$bin"
    rp_reset_log
    printf 'asuserpass7\nasuserpass7\n' | rp_run "$root" 'main --reset-password' > "${TEST_ROOT}/reset-runuser.log" 2>&1 \
        || { cat "${TEST_ROOT}/reset-runuser.log" >&2; fail "reset-password via service user failed"; }
    assert_file_contains "$MOCK_LOG" "runuser -u wait-monitor -- ${root}/usr/local/bin/wait-monitor chpasswd --user admin --password-stdin"
    assert_file_contains "$MOCK_LOG" "wait-monitor cwd=${root_cwd} args=chpasswd --user admin --password-stdin"
    assert_file_contains "$MOCK_WAIT_RESET_STDIN_FILE" "asuserpass7"

    unset RP_TEST_BIN MOCK_WAIT_RESET_STDIN_FILE
}

# 无 sudo 依赖：脚本本身不得直接调用 sudo；最小 PATH（不含 sudo/su/runuser）下重置密码仍可成功。
test_installer_does_not_depend_on_sudo() {
    if grep -Eq '(^|[;&|(])[[:space:]]*sudo[[:space:]]' "$CANONICAL"; then
        fail "install-wait.sh must not invoke sudo directly (root without sudo must work)"
    fi

    local root bin
    root="$(rp_new_root reset-password-no-sudo)"
    rp_prepare_reset_root "$root"
    bin="${TEST_ROOT}/rp-nosudo-bin"
    rp_make_toolbox "$bin" systemctl nginx ss sleep certbot
    if [ -e "${bin}/sudo" ] || [ -e "${bin}/runuser" ] || [ -e "${bin}/su" ]; then
        fail "no-sudo toolbox unexpectedly contains sudo/runuser/su"
    fi
    export RP_TEST_BIN="$bin" RP_TEST_PATH_ONLY=1
    export MOCK_WAIT_RESET_STDIN_FILE="${root}/reset-nosudo-stdin.txt"
    rp_reset_log
    if ! printf 'nosudopass1\nnosudopass1\n' | rp_run "$root" 'main --reset-password' \
        > "${TEST_ROOT}/reset-nosudo.log" 2>&1; then
        cat "${TEST_ROOT}/reset-nosudo.log" >&2
        unset RP_TEST_BIN RP_TEST_PATH_ONLY MOCK_WAIT_RESET_STDIN_FILE
        fail "reset-password failed when sudo is unavailable"
    fi
    assert_file_contains "${TEST_ROOT}/reset-nosudo.log" "请输入新密码（至少 8 位，输入时不回显）"
    assert_file_contains "${TEST_ROOT}/reset-nosudo.log" "管理员 admin 的密码已重置"
    assert_file_contains "$MOCK_WAIT_RESET_STDIN_FILE" "nosudopass1"
    unset RP_TEST_BIN RP_TEST_PATH_ONLY MOCK_WAIT_RESET_STDIN_FILE

    # 已是 root（ROOT_CMD_PREFIX 为空）时，帮助与提示中的命令不带 sudo。
    rp_run "$(rp_new_root hint-root)" 'ROOT_CMD_PREFIX=""; rp_show_help' \
        > "${TEST_ROOT}/rp-help-root.log" 2>&1 || { cat "${TEST_ROOT}/rp-help-root.log" >&2; fail "rp_show_help failed"; }
    assert_file_contains "${TEST_ROOT}/rp-help-root.log" "bash install-wait.sh --reverse-proxy caddy"
    assert_file_not_contains "${TEST_ROOT}/rp-help-root.log" "sudo bash"
}

rp_seed_wait_data() {
    local root="$1"
    mkdir -p "${root}/opt/wait-monitor/data"
    printf 'db' > "${root}/opt/wait-monitor/data/wait.db"
    printf '{"username":"admin","password":"x"}\n' > "${root}/opt/wait-monitor/data/initial-admin-credentials.json"
    printf 'secret' > "${root}/opt/wait-monitor/data/.wait-secrets.key"
}

# 卸载数据目录选择：交互询问 + CLI --purge-data/--keep-data，--uninstall --yes 默认保留
test_uninstall_data_purge_and_keep() {
    local root data_dir
    # 1. --uninstall --yes 不带选项：保留数据目录（兼容旧行为）
    root="$(rp_new_root uninstall-data-keep-default)"
    rp_run_ok "$root" 'install_default'
    rp_seed_wait_data "$root"
    data_dir="${root}/opt/wait-monitor/data"
    rp_run_ok "$root" 'main --uninstall --yes'
    assert_path_absent "${root}/usr/local/bin/wait-monitor"
    [ -f "${data_dir}/wait.db" ] || fail "--uninstall --yes must keep data by default"
    assert_file_contains "$RP_LAST_LOG" "已保留: 数据目录"
    assert_file_contains "$RP_LAST_LOG" "初始密码不会重新生成"

    # 2. --keep-data 显式保留
    root="$(rp_new_root uninstall-data-keep-flag)"
    rp_run_ok "$root" 'install_default'
    rp_seed_wait_data "$root"
    data_dir="${root}/opt/wait-monitor/data"
    rp_run_ok "$root" 'main --uninstall --yes --keep-data'
    [ -f "${data_dir}/wait.db" ] || fail "--keep-data removed data"
    assert_file_contains "$RP_LAST_LOG" "已保留: 数据目录"

    # 3. --purge-data 彻底删除
    root="$(rp_new_root uninstall-data-purge-flag)"
    rp_run_ok "$root" 'install_default'
    rp_seed_wait_data "$root"
    data_dir="${root}/opt/wait-monitor/data"
    rp_run_ok "$root" 'main --uninstall --yes --purge-data'
    assert_path_absent "$data_dir"
    assert_path_absent "${root}/opt/wait-monitor"
    assert_file_contains "$RP_LAST_LOG" "数据目录已删除"
    assert_file_contains "$RP_LAST_LOG" "已删除: systemd 服务、二进制文件、数据目录"

    # 4. 交互式：询问是否删除数据，回答 n 保留
    root="$(rp_new_root uninstall-data-interactive-keep)"
    rp_run_ok "$root" 'install_default'
    rp_seed_wait_data "$root"
    data_dir="${root}/opt/wait-monitor/data"
    printf 'y\nn\n' | rp_run "$root" 'uninstall_wait' > "${TEST_ROOT}/uninstall-keep-data.log" 2>&1 \
        || { cat "${TEST_ROOT}/uninstall-keep-data.log" >&2; fail "interactive uninstall keep-data failed"; }
    [ -f "${data_dir}/wait.db" ] || fail "interactive keep-data removed data"
    assert_file_contains "${TEST_ROOT}/uninstall-keep-data.log" "是否同时删除数据目录"
    assert_file_contains "${TEST_ROOT}/uninstall-keep-data.log" "不可恢复"
    assert_file_contains "${TEST_ROOT}/uninstall-keep-data.log" "已保留: 数据目录"

    # 5. 交互式：回答 y 彻底删除
    root="$(rp_new_root uninstall-data-interactive-purge)"
    rp_run_ok "$root" 'install_default'
    rp_seed_wait_data "$root"
    data_dir="${root}/opt/wait-monitor/data"
    printf 'y\ny\n' | rp_run "$root" 'uninstall_wait' > "${TEST_ROOT}/uninstall-purge-data.log" 2>&1 \
        || { cat "${TEST_ROOT}/uninstall-purge-data.log" >&2; fail "interactive uninstall purge-data failed"; }
    assert_path_absent "$data_dir"
    assert_file_contains "${TEST_ROOT}/uninstall-purge-data.log" "数据目录已删除"
    assert_file_contains "${TEST_ROOT}/uninstall-purge-data.log" "已删除: systemd 服务、二进制文件、数据目录"

    # 6. 未安装但残留数据：--purge-data 仍可清除
    root="$(rp_new_root uninstall-data-orphan)"
    rp_seed_wait_data "$root"
    data_dir="${root}/opt/wait-monitor/data"
    rp_run_ok "$root" 'main --uninstall --yes --purge-data'
    assert_path_absent "$data_dir"
    assert_file_contains "$RP_LAST_LOG" "数据目录已删除"

    # 7. 选项校验：互斥 & 只能与 --uninstall 搭配
    rp_run_fail "$root" 'main --uninstall --yes --purge-data --keep-data'
    assert_file_contains "$RP_LAST_LOG" "不能同时使用"
    rp_run_fail "$root" 'main --reverse-proxy-status --purge-data'
    assert_file_contains "$RP_LAST_LOG" "只能与 --uninstall 一起使用"
}

# 监听地址：--bind-localhost 只改 ExecStart 的 -l 主机部分，保留其余参数与低端口能力配置
test_bind_localhost_and_restore_public_port() {
    local root unit
    root="$(rp_new_root bind)"
    unit="${root}/etc/systemd/system/wait-monitor.service"
    rp_reset_log
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain monitor.example.com --yes --bind-localhost'
    assert_file_contains "$unit" "ExecStart=/usr/local/bin/wait-monitor server -l 127.0.0.1:25774 --extra-flag keep-me"
    assert_file_contains "$unit" "CapabilityBoundingSet="
    assert_file_contains "$unit" "User=wait-monitor"
    assert_log_contains "systemctl restart wait-monitor.service"
    assert_file_contains "${root}/etc/caddy/conf.d/wait-monitor.caddy" "reverse_proxy 127.0.0.1:25774"

    # 未指定 --bind-localhost 的默认行为：保持 0.0.0.0
    root="$(rp_new_root bind-default)"
    unit="${root}/etc/systemd/system/wait-monitor.service"
    rp_reset_log
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain monitor.example.com --yes'
    assert_file_contains "$unit" "ExecStart=/usr/local/bin/wait-monitor server -l 0.0.0.0:25774 --extra-flag keep-me"
    assert_log_not_contains "systemctl restart wait-monitor.service"

    # 清除时未带 --restore-public-port：保持 127.0.0.1
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain monitor.example.com --yes --bind-localhost'
    assert_file_contains "$unit" "-l 127.0.0.1:25774"
    rp_run_ok "$root" 'main --remove-reverse-proxy'
    assert_file_contains "$unit" "-l 127.0.0.1:25774"

    # 清除时带 --restore-public-port：恢复 0.0.0.0
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain monitor.example.com --yes --bind-localhost'
    rp_run_ok "$root" 'main --remove-reverse-proxy --restore-public-port'
    assert_file_contains "$unit" "-l 0.0.0.0:25774 --extra-flag keep-me"

    # 低端口：保留 AmbientCapabilities / CapabilityBoundingSet=CAP_NET_BIND_SERVICE
    root="$(rp_new_root bind-lowport)"
    unit="${root}/etc/systemd/system/wait-monitor.service"
    cat > "$unit" <<'EOF'
[Unit]
Description=Wait Monitor Service

[Service]
Type=simple
ExecStart=/usr/local/bin/wait-monitor server -l 0.0.0.0:443
WorkingDirectory=/opt/wait-monitor
User=wait-monitor
Group=wait-monitor
NoNewPrivileges=true
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
PrivateTmp=true

[Install]
WantedBy=multi-user.target
EOF
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain monitor.example.com --port 443 --yes --bind-localhost'
    assert_file_contains "$unit" "ExecStart=/usr/local/bin/wait-monitor server -l 127.0.0.1:443"
    assert_file_contains "$unit" "AmbientCapabilities=CAP_NET_BIND_SERVICE"
    assert_file_contains "$unit" "CapabilityBoundingSet=CAP_NET_BIND_SERVICE"
    assert_file_contains "${root}/etc/caddy/conf.d/wait-monitor.caddy" "reverse_proxy 127.0.0.1:443"
}

# 用户输入严格校验：命令注入 / 非法域名、邮箱、端口、类型全部拒绝且不执行任何外部命令
test_reverse_proxy_rejects_unsafe_input() {
    local root bad
    root="$(rp_new_root validate)"
    cp "${root}/etc/caddy/Caddyfile" "${root}/none" 2>/dev/null || true

    # shellcheck disable=SC2016
    for bad in 'a.com;id' '$(id).com' '`id`.com' 'a b.com' '-n.com' '*.example.com' \
               'example.com/path' 'https://example.com' 'example.com:443' 'a..com' \
               '.example.com' 'example.com.' '1.2.3.4' 'localhost' 'a.com\nid' \
               'a.com|id' 'a.com&id'; do
        rp_reset_log
        rp_run_fail "$root" "main --reverse-proxy caddy --domain '${bad}' --yes"
        assert_path_absent "${root}/etc/caddy/conf.d/wait-monitor.caddy"
        assert_path_absent "${root}/etc/caddy/Caddyfile"
        if [ -s "$MOCK_LOG" ]; then
            cat "$MOCK_LOG" >&2
            fail "external commands were invoked for invalid domain: ${bad}"
        fi
    done

    # shellcheck disable=SC2016
    for bad in 'a@b.com;id' 'a"b@c.com' 'a b@c.com' 'a@$(id).com' 'a@b' 'a@b..com' '@b.com'; do
        rp_reset_log
        rp_run_fail "$root" "main --reverse-proxy caddy --domain ok.example.com --email '${bad}' --yes"
        assert_path_absent "${root}/etc/caddy/conf.d/wait-monitor.caddy"
        if [ -s "$MOCK_LOG" ]; then
            fail "external commands were invoked for invalid email: ${bad}"
        fi
    done

    for bad in '80;id' '0' '65536' 'abc' '-1' '99999' '25 774'; do
        rp_reset_log
        rp_run_fail "$root" "main --reverse-proxy caddy --domain ok.example.com --port '${bad}' --yes"
        assert_path_absent "${root}/etc/caddy/conf.d/wait-monitor.caddy"
        if [ -s "$MOCK_LOG" ]; then
            fail "external commands were invoked for invalid port: ${bad}"
        fi
    done

    for bad in apache haproxy ''; do
        rp_reset_log
        rp_run_fail "$root" "main --reverse-proxy '${bad}' --domain ok.example.com --yes"
        assert_path_absent "${root}/etc/caddy/conf.d/wait-monitor.caddy"
        if [ -s "$MOCK_LOG" ]; then
            fail "external commands were invoked for invalid proxy type: ${bad}"
        fi
    done

    # 缺少 --domain、缺少动作、未知参数
    rp_run_fail "$root" 'main --reverse-proxy caddy --yes'
    rp_run_fail "$root" 'main --domain ok.example.com'
    rp_run_fail "$root" 'main --bogus-flag'
    assert_path_absent "${root}/etc/caddy/conf.d/wait-monitor.caddy"
}

# Caddy 域名冲突与通配符提示
test_caddy_domain_conflict_and_wildcard() {
    local root main frag
    root="$(rp_new_root caddy-conflict)"
    main="${root}/etc/caddy/Caddyfile"
    frag="${root}/etc/caddy/conf.d/wait-monitor.caddy"
    printf 'monitor.example.com {\n\trespond "someone else"\n}\n' > "$main"
    cp "$main" "${root}/Caddyfile.orig"
    rp_run_fail "$root" 'main --reverse-proxy caddy --domain monitor.example.com --yes'
    assert_path_absent "$frag"
    assert_files_equal "$main" "${root}/Caddyfile.orig"
    assert_file_contains "$RP_LAST_LOG" "已被"
    assert_file_contains "$RP_LAST_LOG" "占用，拒绝覆盖"

    root="$(rp_new_root caddy-wildcard)"
    main="${root}/etc/caddy/Caddyfile"
    frag="${root}/etc/caddy/conf.d/wait-monitor.caddy"
    printf '*.example.com {\n\trespond "wildcard"\n}\n' > "$main"
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain sub.example.com --yes'
    assert_file_contains "$frag" "sub.example.com {"
    assert_file_contains "$RP_LAST_LOG" "通配符站点重叠"
    assert_file_contains "$main" "$RP_CADDY_IMPORT_TEXT"
}

# 80/443 被其他非反代服务占用：明确报错，不写配置
test_reverse_proxy_port_conflict() {
    local root
    root="$(rp_new_root port-conflict)"
    export MOCK_SS_OUTPUT='LISTEN 0 511 0.0.0.0:80 0.0.0.0:* users:(("apache2",pid=123,fd=5))
LISTEN 0 511 [::]:443 [::]:* users:(("nginx",pid=456,fd=6))'
    rp_run_fail "$root" 'main --reverse-proxy nginx --domain monitor.example.com'
    assert_path_absent "${root}/etc/nginx/conf.d/wait-monitor.conf"
    assert_file_contains "$RP_LAST_LOG" "端口 80 已被其他服务占用（进程: apache2）"
    rp_run_fail "$root" 'main --reverse-proxy caddy --domain monitor.example.com --yes'
    assert_path_absent "${root}/etc/caddy/conf.d/wait-monitor.caddy"
    unset MOCK_SS_OUTPUT

    export MOCK_SS_OUTPUT='LISTEN 0 511 0.0.0.0:80 0.0.0.0:* users:(("nginx",pid=1,fd=6))
LISTEN 0 511 0.0.0.0:443 0.0.0.0:* users:(("nginx",pid=2,fd=6))'
    rp_run_ok "$root" 'main --reverse-proxy nginx --domain monitor.example.com'
    [ -f "${root}/etc/nginx/conf.d/wait-monitor.conf" ] || fail "nginx config missing despite only nginx listening"
    unset MOCK_SS_OUTPUT
}

# 两种反代互切：未授权时拒绝；带 --yes 时先清除旧的再写新的
test_switching_reverse_proxy_type() {
    local root
    root="$(rp_new_root switch)"
    rp_run_ok "$root" 'main --reverse-proxy nginx --domain monitor.example.com'
    rp_run_fail "$root" 'main --reverse-proxy caddy --domain monitor.example.com'
    [ -f "${root}/etc/nginx/conf.d/wait-monitor.conf" ] || fail "nginx config removed without consent"
    assert_path_absent "${root}/etc/caddy/conf.d/wait-monitor.caddy"
    assert_file_contains "$RP_LAST_LOG" "需要先清除它"

    rp_run_ok "$root" 'main --reverse-proxy caddy --domain monitor.example.com --yes'
    assert_path_absent "${root}/etc/nginx/conf.d/wait-monitor.conf"
    assert_file_contains "${root}/etc/caddy/conf.d/wait-monitor.caddy" "monitor.example.com {"
    assert_file_contains "${root}/etc/wait-monitor/reverse-proxy.state" "RP_TYPE=caddy"
}

# 构造最小 PATH：apt-get/gpg 用共享 mock，curl 用只响应 Cloudsmith 的 mock，
# 避免遮蔽其它测试的 release 下载 curl mock。
rp_make_apt_caddy_toolbox() {
    local bin="$1"
    rp_make_toolbox "$bin" systemctl nginx ss sleep apt-get gpg
    cat > "${bin}/curl" <<'EOF'
#!/usr/bin/env bash
printf 'curl %s\n' "$*" >> "$MOCK_LOG"
out=""
url=""
while [ $# -gt 0 ]; do
    case "$1" in
        -o) out="$2"; shift 2 ;;
        http://*|https://*) url="$1"; shift ;;
        *) shift ;;
    esac
done
case "$url" in
    *caddy*gpg.key)
        if [ -n "$out" ]; then printf 'KEY\n' > "$out"; else printf 'KEY\n'; fi
        ;;
    *caddy*debian.deb.txt)
        line="deb [signed-by=/usr/share/keyrings/caddy-stable-archive-keyring.gpg] https://dl.cloudsmith.io/public/caddy/stable/deb/debian any-version main"
        if [ -n "$out" ]; then printf '%s\n' "$line" > "$out"; else printf '%s\n' "$line"; fi
        ;;
    *) exit 22 ;;
esac
EOF
    chmod +x "${bin}/curl"
}

# Caddy 未安装：无 --yes 拒绝安装（给指引）；带 --yes 用官方 apt/dnf 源安装
test_caddy_install_requires_consent_and_uses_official_repo() {
    local root bin
    root="$(rp_new_root caddy-install-apt)"
    mkdir -p "${root}/usr/share/keyrings" "${root}/etc/apt/sources.list.d"
    bin="${TEST_ROOT}/rp-apt-bin"
    rp_make_apt_caddy_toolbox "$bin"
    export RP_TEST_BIN="$bin" RP_TEST_PATH_ONLY=1

    # 1. 未加 --yes：不装，给出手动安装指引
    rp_reset_log
    rp_run_fail "$root" 'main --reverse-proxy caddy --domain monitor.example.com'
    assert_log_not_contains "apt-get"
    assert_file_contains "$RP_LAST_LOG" "未加 --yes，不会自动安装"
    assert_file_contains "$RP_LAST_LOG" "caddyserver.com/docs/install"
    assert_path_absent "${root}/etc/caddy/conf.d/wait-monitor.caddy"

    # 2. 带 --yes：先 apt-get update 再安装依赖；官方 Cloudsmith apt 源 + 校验后的配置
    rp_reset_log
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain monitor.example.com --yes'
    assert_log_count "apt-get -o Acquire::Retries=3 update" 2
    assert_log_contains "apt-get install -y ca-certificates curl gnupg"
    assert_log_not_contains "apt-transport-https"
    assert_log_order "apt-get -o Acquire::Retries=3 update" "apt-get install -y ca-certificates curl gnupg"
    assert_log_index_before "apt-get -o Acquire::Retries=3 update" 2 "apt-get install -y caddy"
    assert_log_index_before "apt-get install -y ca-certificates curl gnupg" 1 "apt-get install -y caddy"
    assert_log_contains "curl --proto =https --proto-redir =https --tlsv1.2 -fsSL https://dl.cloudsmith.io/public/caddy/stable/gpg.key"
    assert_log_contains "gpg --dearmor --yes -o ${root}/usr/share/keyrings/caddy-stable-archive-keyring.gpg"
    assert_log_contains "curl --proto =https --proto-redir =https --tlsv1.2 -fsSL https://dl.cloudsmith.io/public/caddy/stable/debian.deb.txt -o ${root}/etc/apt/sources.list.d/caddy-stable.list"
    assert_log_contains "apt-get install -y caddy"
    assert_file_contains "${root}/usr/share/keyrings/caddy-stable-archive-keyring.gpg" "DEARMORED-KEY"
    assert_file_contains "${root}/etc/apt/sources.list.d/caddy-stable.list" "dl.cloudsmith.io/public/caddy/stable"
    assert_file_contains "${root}/etc/caddy/conf.d/wait-monitor.caddy" "monitor.example.com {"
    assert_file_contains "${root}/etc/wait-monitor/reverse-proxy.state" "RP_CADDY_INSTALLED=1"

    # 2b. 再次修改配置（此时 caddy 已存在）：保留 RP_CADDY_INSTALLED=1
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain second.example.com'
    assert_file_contains "${root}/etc/caddy/conf.d/wait-monitor.caddy" "second.example.com {"
    assert_file_contains "${root}/etc/wait-monitor/reverse-proxy.state" "RP_CADDY_INSTALLED=1"

    # 2c. 交互式清除：Caddy 是本脚本装的且无其他站点 → 询问是否卸载；回车=N 默认保留
    local root_keep
    rm -f "${bin}/caddy"
    root_keep="$(rp_new_root caddy-keep)"
    mkdir -p "${root_keep}/usr/share/keyrings" "${root_keep}/etc/apt/sources.list.d"
    rp_run_ok "$root_keep" 'main --reverse-proxy caddy --domain keep.example.com --yes'
    assert_file_contains "${root_keep}/etc/wait-monitor/reverse-proxy.state" "RP_CADDY_INSTALLED=1"
    rp_reset_log
    printf '3\n\n' | rp_run "$root_keep" 'reverse_proxy_menu' > "${TEST_ROOT}/rp-keep-clear.log" 2>&1 \
        || { cat "${TEST_ROOT}/rp-keep-clear.log" >&2; fail "interactive clear (keep caddy) failed"; }
    assert_file_contains "${TEST_ROOT}/rp-keep-clear.log" "已保留 Caddy"
    assert_log_not_contains "apt-get remove"
    assert_path_absent "${root_keep}/etc/caddy/conf.d/wait-monitor.caddy"
    assert_path_absent "${root_keep}/etc/wait-monitor/reverse-proxy.state"

    # 2d. 回答 y：停用并卸载由脚本安装的 Caddy
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain uninstall.example.com --yes'
    assert_file_contains "${root}/etc/wait-monitor/reverse-proxy.state" "RP_CADDY_INSTALLED=1"
    rp_reset_log
    printf '3\ny\n' | rp_run "$root" 'reverse_proxy_menu' > "${TEST_ROOT}/rp-uninstall-caddy.log" 2>&1 \
        || { cat "${TEST_ROOT}/rp-uninstall-caddy.log" >&2; fail "interactive clear + caddy uninstall failed"; }
    assert_log_contains "systemctl disable --now caddy"
    assert_log_contains "apt-get remove -y caddy"
    assert_file_contains "${TEST_ROOT}/rp-uninstall-caddy.log" "Caddy 已卸载"
    assert_path_absent "${root}/etc/caddy/conf.d/wait-monitor.caddy"
    assert_path_absent "${root}/etc/wait-monitor/reverse-proxy.state"

    # 3. dnf 分支（官方 COPR）：先 makecache 再安装，启用 COPR 后再次 makecache
    local root_dnf bin_dnf
    root_dnf="$(rp_new_root caddy-install-dnf)"
    bin_dnf="${TEST_ROOT}/rp-dnf-bin"
    rp_make_toolbox "$bin_dnf" systemctl nginx ss sleep dnf
    export RP_TEST_BIN="$bin_dnf" RP_TEST_PATH_ONLY=1 MOCK_DNF_REQUIRE_MAKECACHE=1
    rp_reset_log
    rp_run_ok "$root_dnf" 'main --reverse-proxy caddy --domain monitor.example.com --yes'
    assert_log_count "dnf -y makecache" 2
    assert_log_order "dnf -y makecache" "dnf install -y dnf-command(copr)"
    assert_log_index_before "dnf -y makecache" 2 "dnf install -y caddy"
    assert_log_contains "dnf install -y dnf-command(copr)"
    assert_log_contains "dnf copr enable -y @caddy/caddy"
    assert_log_contains "dnf install -y caddy"
    assert_file_contains "${root_dnf}/etc/caddy/conf.d/wait-monitor.caddy" "monitor.example.com {"
    assert_file_contains "${root_dnf}/etc/wait-monitor/reverse-proxy.state" "RP_CADDY_INSTALLED=1"

    unset RP_TEST_BIN RP_TEST_PATH_ONLY MOCK_DNF_REQUIRE_MAKECACHE
}

# 回归：Debian 13 (trixie) 索引过期时 apt-transport-https 404。
# 现代 apt 不再安装 apt-transport-https，且 apt-get update 必须先于 apt-get install；
# 旧版 apt 仍会安装该包，但同样先 update；若仍 404 则报错并给出下一步。
test_caddy_apt_dependency_ordering_and_transport_https() {
    local root bin
    bin="${TEST_ROOT}/rp-apt-order-bin"
    rp_make_apt_caddy_toolbox "$bin"
    export RP_TEST_BIN="$bin" RP_TEST_PATH_ONLY=1
    export MOCK_APT_REQUIRE_UPDATE=1 MOCK_APT_TRANSPORT_404=1

    # 1. 现代 apt（mock --version 无输出 → 视为现代）：即使 apt-transport-https 会 404 也不请求它
    root="$(rp_new_root caddy-apt-order-modern)"
    mkdir -p "${root}/usr/share/keyrings" "${root}/etc/apt/sources.list.d"
    rm -f "${bin}/caddy"
    rp_reset_log
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain monitor.example.com --yes'
    assert_log_count "apt-get -o Acquire::Retries=3 update" 2
    assert_log_not_contains "apt-transport-https"
    assert_log_order "apt-get -o Acquire::Retries=3 update" "apt-get install -y ca-certificates curl gnupg"
    assert_log_index_before "apt-get -o Acquire::Retries=3 update" 2 "apt-get install -y caddy"
    assert_file_contains "${root}/etc/caddy/conf.d/wait-monitor.caddy" "monitor.example.com {"

    # 2. 旧版 apt（1.4）：仍安装 apt-transport-https，但 update 已在 install 之前
    unset MOCK_APT_TRANSPORT_404
    export MOCK_APT_VERSION="apt 1.4.11 (amd64)"
    root="$(rp_new_root caddy-apt-order-old)"
    mkdir -p "${root}/usr/share/keyrings" "${root}/etc/apt/sources.list.d"
    rm -f "${bin}/caddy"
    rp_reset_log
    rp_run_ok "$root" 'main --reverse-proxy caddy --domain monitor.example.com --yes'
    assert_log_contains "apt-get install -y ca-certificates curl gnupg apt-transport-https"
    assert_log_order "apt-get -o Acquire::Retries=3 update" "apt-get install -y ca-certificates curl gnupg apt-transport-https"

    # 3. 旧版 apt + apt-transport-https 404：失败但提示下一步（更新索引 / 手动安装）
    export MOCK_APT_TRANSPORT_404=1
    root="$(rp_new_root caddy-apt-order-404)"
    mkdir -p "${root}/usr/share/keyrings" "${root}/etc/apt/sources.list.d"
    rm -f "${bin}/caddy"
    rp_reset_log
    rp_run_fail "$root" 'main --reverse-proxy caddy --domain monitor.example.com --yes'
    assert_log_order "apt-get -o Acquire::Retries=3 update" "apt-get install -y ca-certificates curl gnupg apt-transport-https"
    assert_file_contains "$RP_LAST_LOG" "安装 apt 依赖失败"
    assert_file_contains "$RP_LAST_LOG" "apt-get update"
    assert_file_contains "$RP_LAST_LOG" "caddyserver.com/docs/install"
    assert_log_not_contains "gpg --dearmor"

    # 4. apt-get update 本身失败：明确报错且不继续 install
    unset MOCK_APT_VERSION MOCK_APT_TRANSPORT_404 MOCK_APT_REQUIRE_UPDATE
    export MOCK_APT_FAIL_PATTERN="Acquire::Retries=3 update"
    root="$(rp_new_root caddy-apt-update-fail)"
    rp_reset_log
    rp_run_fail "$root" 'main --reverse-proxy caddy --domain monitor.example.com --yes'
    assert_file_contains "$RP_LAST_LOG" "apt-get update 失败"
    assert_file_contains "$RP_LAST_LOG" "caddyserver.com/docs/install"
    assert_log_not_contains "apt-get install"
    unset MOCK_APT_FAIL_PATTERN RP_TEST_BIN RP_TEST_PATH_ONLY
}

# 交互菜单：9) 反向代理管理 → 配置 / 状态 / 清除 / 帮助
test_reverse_proxy_menu_flow() {
    local root frag main
    root="$(rp_new_root menu)"
    frag="${root}/etc/caddy/conf.d/wait-monitor.caddy"
    main="${root}/etc/caddy/Caddyfile"

    printf '2\n' | rp_run "$root" 'reverse_proxy_menu' > "${TEST_ROOT}/menu-status.log" 2>&1 \
        || fail "menu status failed"
    assert_file_contains "${TEST_ROOT}/menu-status.log" "未配置反向代理"

    printf '4\n' | rp_run "$root" 'reverse_proxy_menu' > "${TEST_ROOT}/menu-help.log" 2>&1 \
        || fail "menu help failed"
    assert_file_contains "${TEST_ROOT}/menu-help.log" "反向代理帮助"

    # 1(Caddy) → 域名 → 邮箱(空) → 端口(空) → 确认 y → 创建主配置(回车=Y) → 仅监听 127.0.0.1(n)
    printf '1\n1\nmenu.example.com\n\n\ny\n\nn\n' | rp_run "$root" 'reverse_proxy_menu' > "${TEST_ROOT}/menu-config.log" 2>&1 \
        || { cat "${TEST_ROOT}/menu-config.log" >&2; fail "menu configure failed"; }
    assert_file_contains "$frag" "menu.example.com {"
    assert_file_contains "$frag" "reverse_proxy 127.0.0.1:25774"
    assert_file_contains "$main" "$RP_CADDY_IMPORT_TEXT"
    assert_file_contains "${root}/etc/systemd/system/wait-monitor.service" "-l 0.0.0.0:25774"

    # 3(清除) → 恢复监听回答 N（默认）
    printf '3\n\n' | rp_run "$root" 'reverse_proxy_menu' > "${TEST_ROOT}/menu-clear.log" 2>&1 \
        || { cat "${TEST_ROOT}/menu-clear.log" >&2; fail "menu clear failed"; }
    assert_path_absent "$frag"
    assert_path_absent "$main"
    assert_path_absent "${root}/etc/wait-monitor/reverse-proxy.state"

    # 主菜单接线：9) 进入反向代理子菜单，10) 重置管理员密码，11) 退出
    assert_file_contains "$CANONICAL" '9) reverse_proxy_menu ;;'
    assert_file_contains "$CANONICAL" '反向代理管理（可选：Caddy / Nginx）'
    assert_file_contains "$CANONICAL" '10) reset_admin_password ;;'
    assert_file_contains "$CANONICAL" '重置管理员密码'
    assert_file_contains "$CANONICAL" '11) exit 0 ;;'
    # 不使用 eval 拼接用户输入
    assert_file_not_contains "$CANONICAL" 'eval '
}

# ── Upgrade pre-check / cleanup smoke tests ───────────────
upgrade_new_root() {
    local name="$1" installed_version="$2" root
    root="$(rp_new_root "upgrade-${name}")"
    mkdir -p "${root}/usr/local/bin" "${root}/opt/wait-monitor/data" "${root}/tmp"
    cat > "${root}/etc/systemd/system/wait-monitor.service" <<'EOF'
[Unit]
Description=Wait Monitor Service
After=network.target

[Service]
Type=simple
ExecStart=/usr/local/bin/wait-monitor server -l 0.0.0.0:25774 --extra-flag keep-me
WorkingDirectory=/opt/wait-monitor
Restart=always
User=root
Group=root
EOF
    cat > "${root}/usr/local/bin/wait-monitor" <<EOF
#!/usr/bin/env bash
case "\${1:-}" in
    --help)
        printf 'Available Commands:\n  server   Start server\n  version  Print wait-monitor version\n'
        exit 0
        ;;
    version)
        printf '%s\n' "${installed_version}"
        exit 0
        ;;
esac
printf 'wait-monitor-test\n'
exit 0
EOF
    chmod 755 "${root}/usr/local/bin/wait-monitor"
    printf 'SENTINEL-DB\n' > "${root}/opt/wait-monitor/data/wait.db"
    printf '%s' "$root"
}

# shellcheck disable=SC2016
UPGRADE_PRELUDE='
RELEASE_REPO_URL="https://github.com/example/wait-release/releases"
RELEASE_VERSION=""
stop_service_quickly() { return 0; }
configure_binary_runtime_privileges() { :; }
curl() {
    if [[ "$*" == *"%{url_effective}"* ]]; then
        if [ "${UPGRADE_LATEST_MODE:-ok}" = "ok" ]; then
            printf "https://github.com/example/wait-release/releases/tag/%s\n" "${UPGRADE_LATEST_TAG:-v0.1.87}"
            return 0
        fi
        return 22
    fi
    if [[ "$*" == *"http://127.0.0.1:"*"/api/version"* ]]; then
        printf "{\"status\":\"success\",\"data\":{\"version\":\"%s\",\"hash\":\"test\"}}\n" "${UPGRADE_API_VERSION:-0.1.86}"
        return 0
    fi
    printf "curl %s\n" "$*" >> "${MOCK_LOG}"
    command curl "$@"
}
'

upgrade_run() {
    local root="$1" latest_mode="$2" latest_tag="$3" script="$4"
    RP_TMPDIR="${root}/tmp" rp_run "$root" "UPGRADE_LATEST_MODE=\"${latest_mode}\" UPGRADE_LATEST_TAG=\"${latest_tag}\"
${UPGRADE_PRELUDE}
${script}"
}

test_upgrade_version_comparison_and_detection() {
    local out
    # shellcheck disable=SC2016
    out="$(env TEST_CANONICAL="$CANONICAL" bash -c 'source "$TEST_CANONICAL"; printf "%s %s %s\n" "$(semver_compare v0.1.87 0.1.86)" "$(semver_compare 0.1.86 v0.1.86)" "$(semver_compare v0.1.85 v0.1.86)"')"
    [ "$out" = "1 0 -1" ] || fail "semver_compare results wrong: $out"
    # shellcheck disable=SC2016
    if env TEST_CANONICAL="$CANONICAL" bash -c 'source "$TEST_CANONICAL"; semver_compare 1.2 1.2.3' >/dev/null 2>&1; then
        fail "semver_compare accepted invalid version"
    fi

    local root
    root="$(upgrade_new_root version-cli 0.1.86)"
    upgrade_run "$root" ok v0.1.87 'read_installed_wait_version "'"${root}"'/usr/local/bin/wait-monitor" 25774' \
        > "${TEST_ROOT}/upgrade-version-cli.log" 2>&1
    assert_file_contains "${TEST_ROOT}/upgrade-version-cli.log" "0.1.86"

    # Old binary without version subcommand falls back to the local /api/version endpoint.
    root="$(upgrade_new_root version-api 0.1.86)"
    cat > "${root}/usr/local/bin/wait-monitor" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--help" ]; then
    printf 'Available Commands:\n  server  Start server\n'
    exit 0
fi
printf 'wait-monitor-test\n'
exit 0
EOF
    chmod 755 "${root}/usr/local/bin/wait-monitor"
    upgrade_run "$root" ok v0.1.87 'UPGRADE_API_VERSION=0.1.86 read_installed_wait_version "'"${root}"'/usr/local/bin/wait-monitor" 25774' \
        > "${TEST_ROOT}/upgrade-version-api.log" 2>&1
    assert_file_contains "${TEST_ROOT}/upgrade-version-api.log" "0.1.86"
}

test_upgrade_already_latest_skips_download() {
    local root
    root="$(upgrade_new_root latest 0.1.87)"
    rp_reset_log
    upgrade_run "$root" ok v0.1.87 'upgrade_wait' > "${TEST_ROOT}/upgrade-latest.log" 2>&1 \
        || { cat "${TEST_ROOT}/upgrade-latest.log" >&2; fail "already-latest upgrade should succeed without downloading"; }
    assert_file_contains "${TEST_ROOT}/upgrade-latest.log" "当前已是最新版本 (v0.1.87)"
    assert_log_not_contains "wait-linux"
    assert_log_not_contains "SHA256SUMS"
}

test_upgrade_new_version_succeeds_and_cleans_residue() {
    local root stale_tmp stale_install unrelated_tmp
    root="$(upgrade_new_root new-version 0.1.86)"
    stale_tmp="${root}/tmp/wait-monitor-upgrade.stale"
    stale_install="${root}/tmp/wait-monitor-install.stale"
    unrelated_tmp="${root}/tmp/unrelated-user-file.txt"
    mkdir -p "$stale_tmp" "$stale_install"
    printf 'stale' > "${stale_tmp}/old.bin"
    printf 'stale' > "${stale_install}/old.bin"
    printf 'keep-me' > "$unrelated_tmp"
    printf 'old-backup' > "${root}/usr/local/bin/wait-monitor.backup"
    printf 'old-prev' > "${root}/usr/local/bin/wait-monitor.prev"
    printf 'legacy-backup' > "${root}/opt/wait-monitor/wait-monitor.backup"
    printf 'legacy-prev' > "${root}/opt/wait-monitor/wait-monitor.prev"

    rp_reset_log
    upgrade_run "$root" ok v0.1.87 'upgrade_wait' > "${TEST_ROOT}/upgrade-success.log" 2>&1 \
        || { cat "${TEST_ROOT}/upgrade-success.log" >&2; fail "new-version upgrade failed"; }
    assert_file_contains "${TEST_ROOT}/upgrade-success.log" "当前版本 v0.1.86 → 新版本 v0.1.87"
    assert_file_contains "${TEST_ROOT}/upgrade-success.log" "wait-monitor 升级成功"
    assert_file_contains "${TEST_ROOT}/upgrade-success.log" "已清理升级临时/残留文件"
    assert_log_contains "download/v0.1.87/wait-linux-"
    assert_file_contains "${root}/usr/local/bin/wait-monitor" "wait-monitor-test"
    assert_file_contains "${root}/etc/systemd/system/wait-monitor.service" \
        "ExecStartPre=+${root}/usr/local/bin/wait-monitor apply-upgrade"

    assert_path_absent "$stale_tmp"
    assert_path_absent "$stale_install"
    assert_path_absent "${root}/usr/local/bin/wait-monitor.backup"
    assert_path_absent "${root}/usr/local/bin/wait-monitor.prev"
    assert_path_absent "${root}/opt/wait-monitor/wait-monitor.backup"
    assert_path_absent "${root}/opt/wait-monitor/wait-monitor.prev"
    [ -f "$unrelated_tmp" ] || fail "cleanup removed unrelated tmp file"
    assert_file_contains "${root}/opt/wait-monitor/data/wait.db" "SENTINEL-DB"
    if find "${root}/tmp" -maxdepth 1 -mindepth 1 -name 'wait-monitor-*' -print -quit | grep -q .; then
        fail "successful upgrade left wait-monitor temp directories behind in ${root}/tmp"
    fi
}

test_upgrade_query_failure_asks_before_download() {
    local root
    root="$(upgrade_new_root query-fail-no 0.1.86)"
    rp_reset_log
    if printf 'n\n' | upgrade_run "$root" fail v0.1.87 'upgrade_wait' > "${TEST_ROOT}/upgrade-query-no.log" 2>&1; then
        fail "query failure with interactive 'n' should cancel upgrade"
    fi
    assert_file_contains "${TEST_ROOT}/upgrade-query-no.log" "检查最新版本失败"
    assert_file_contains "${TEST_ROOT}/upgrade-query-no.log" "已取消升级"
    assert_log_not_contains "wait-linux"

    root="$(upgrade_new_root query-fail-noninteractive 0.1.86)"
    rp_reset_log
    if upgrade_run "$root" fail v0.1.87 'NON_INTERACTIVE=1; upgrade_wait' > "${TEST_ROOT}/upgrade-query-noninteractive.log" 2>&1; then
        fail "non-interactive query failure without --yes should cancel upgrade"
    fi
    assert_file_contains "${TEST_ROOT}/upgrade-query-noninteractive.log" "已取消升级"
    assert_log_not_contains "wait-linux"

    root="$(upgrade_new_root query-fail-yes 0.1.86)"
    rp_reset_log
    upgrade_run "$root" fail v0.1.87 'ASSUME_YES=1; upgrade_wait' > "${TEST_ROOT}/upgrade-query-yes.log" 2>&1 \
        || { cat "${TEST_ROOT}/upgrade-query-yes.log" >&2; fail "query failure with --yes should still upgrade after verification"; }
    assert_file_contains "${TEST_ROOT}/upgrade-query-yes.log" "将继续下载最新版本"
    assert_file_contains "${TEST_ROOT}/upgrade-query-yes.log" "wait-monitor 升级成功"
    assert_log_contains "wait-linux-"
}

test_upgrade_refuses_downgrade() {
    local root
    root="$(upgrade_new_root downgrade 0.1.87)"
    rp_reset_log
    if upgrade_run "$root" ok v0.1.86 'upgrade_wait' > "${TEST_ROOT}/upgrade-downgrade.log" 2>&1; then
        fail "downgrade should be refused"
    fi
    assert_file_contains "${TEST_ROOT}/upgrade-downgrade.log" "禁止降级"
    assert_log_not_contains "wait-linux"
}

test_upgrade_failure_rolls_back_and_preserves_data() {
    local root
    root="$(upgrade_new_root rollback 0.1.86)"
    rp_reset_log
    if upgrade_run "$root" ok v0.1.87 'export MOCK_WAIT_ACTIVE=0; upgrade_wait' > "${TEST_ROOT}/upgrade-rollback.log" 2>&1; then
        fail "upgrade should fail when new service is not active"
    fi
    assert_file_contains "${TEST_ROOT}/upgrade-rollback.log" "服务升级后未能启动"
    assert_file_contains "${TEST_ROOT}/upgrade-rollback.log" "已回滚到备份版本"
    assert_file_contains "${root}/usr/local/bin/wait-monitor" "0.1.86"
    assert_file_contains "${root}/opt/wait-monitor/data/wait.db" "SENTINEL-DB"
    if find "${root}/tmp" -maxdepth 1 -mindepth 1 -name 'wait-monitor-upgrade.*' -print -quit | grep -q .; then
        fail "successful rollback left upgrade backup directory behind"
    fi
}

test_upgrade_rollback_failure_preserves_backup() {
    local root backup_file
    root="$(upgrade_new_root rollback-fail 0.1.86)"
    rp_reset_log
    if upgrade_run "$root" ok v0.1.87 'export MOCK_WAIT_ACTIVE=0; restore_backup_verified() { return 1; }; upgrade_wait' \
        > "${TEST_ROOT}/upgrade-rollback-fail.log" 2>&1; then
        fail "rollback failure should return non-zero"
    fi
    assert_file_contains "${TEST_ROOT}/upgrade-rollback-fail.log" "恢复备份失败，已保留备份文件"
    backup_file="$(find "${root}/tmp" -maxdepth 2 -name 'wait-monitor.backup' -print -quit)"
    [ -n "$backup_file" ] || fail "failed rollback did not preserve backup file"
    assert_file_contains "$backup_file" "0.1.86"
    assert_file_contains "${root}/opt/wait-monitor/data/wait.db" "SENTINEL-DB"
}

TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/wait-installer-smoke.XXXXXX")"
cleanup() {
    rm -rf "$TEST_ROOT"
}
trap cleanup EXIT

assert_canonical_copy_in_sync
assert_syntax_ok
assert_menu_delegates_uninstall
assert_no_second_uninstall_implementation
setup_signing_fixture
test_default_uninstall_downloads_verifies_and_executes
test_default_uninstall_rejects_tampered_installer
test_local_override_enforces_root_perms_symlink_and_signature
test_signed_sha256sums_verification
test_startup_env_validation
test_service_account_failure_requires_wait_allow_root
test_systemd_directives_and_symlink_rejection
test_systemd_self_upgrade_hook
test_verify_binary_compatible_captures_exit_without_timeout

setup_reverse_proxy_fixture
test_upgrade_version_comparison_and_detection
test_upgrade_already_latest_skips_download
test_upgrade_new_version_succeeds_and_cleans_residue
test_upgrade_query_failure_asks_before_download
test_upgrade_refuses_downgrade
test_upgrade_failure_rolls_back_and_preserves_data
test_upgrade_rollback_failure_preserves_backup
test_install_default_creates_no_reverse_proxy
test_caddy_configure_is_idempotent
test_caddy_validate_and_reload_failure_roll_back
test_nginx_config_has_websocket_headers_and_keeps_other_sites
test_nginx_sites_layout_tls_and_clear
test_nginx_certbot_consent_and_tls_upgrade
test_nginx_validate_and_reload_failure_roll_back
test_clear_removes_only_managed_config
test_uninstall_cleans_reverse_proxy
test_interactive_uninstall_prompts_for_reverse_proxy
test_install_existing_data_without_credentials_shows_reset_hint
test_reset_admin_password_flow
test_installer_does_not_depend_on_sudo
test_uninstall_data_purge_and_keep
test_bind_localhost_and_restore_public_port
test_reverse_proxy_rejects_unsafe_input
test_caddy_domain_conflict_and_wildcard
test_reverse_proxy_port_conflict
test_switching_reverse_proxy_type
test_caddy_install_requires_consent_and_uses_official_repo
test_caddy_apt_dependency_ordering_and_transport_https
test_reverse_proxy_menu_flow

printf 'install-wait smoke tests passed\n'
