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

    # Signed wait-monitor binary + signed SHA256SUMS.txt fixture ([S-H3])
    printf '#!/bin/sh\necho wait-monitor-test\nexit 0\n' > "${ASSET_DIR}/wait-linux-amd64"
    chmod 755 "${ASSET_DIR}/wait-linux-amd64"
    openssl dgst -sha256 -sign "$PRIV_KEY" -out "${ASSET_DIR}/wait-linux-amd64.sig" "${ASSET_DIR}/wait-linux-amd64"
    printf '%s  wait-main/wait-linux-amd64\n' "$(sha256_of "${ASSET_DIR}/wait-linux-amd64")" > "${ASSET_DIR}/SHA256SUMS.txt"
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
    for directive in \
        'RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6' \
        'RestrictNamespaces=true' \
        'SystemCallArchitectures=native' \
        'MemoryDenyWriteExecute=true'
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
test_verify_binary_compatible_captures_exit_without_timeout

printf 'install-wait smoke tests passed\n'
