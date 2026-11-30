#!/usr/bin/env bash
set -euo pipefail

# Static assertions keeping install-wait.sh's agent-uninstall menu entry (option 8)
# converged on the canonical install-agent.sh --uninstall: no second uninstall
# implementation may live in the menu path (review-2026-10-05).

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
    if ! grep -Fq "$expected" "$file_path"; then
        fail "${file_path} does not contain expected text: ${expected}"
    fi
}

assert_file_not_contains() {
    local file_path="$1"
    local unexpected="$2"
    if grep -Fq "$unexpected" "$file_path"; then
        fail "${file_path} must not contain: ${unexpected}"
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
    # 默认下载验签后执行 --uninstall；显式 WAIT_AGENT_INSTALLER 也必须先验属主/权限/签名再执行
    # shellcheck disable=SC2016  # 断言对象就是这段源码字面量
    assert_file_contains "$CANONICAL" 'bash "$tmp_installer" --uninstall'
    # shellcheck disable=SC2016
    assert_file_contains "$CANONICAL" 'bash "$installer" --uninstall'
    # 下载通道与手动回退指引均包含 .sig 签名校验
    assert_file_contains "$CANONICAL" 'build_download_url "install-agent.sh"'
    assert_file_contains "$CANONICAL" 'build_download_url "install-agent.sh.sig"'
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
    # 注：/var/lib、/etc 遗留路径的删除属于 canonical install-agent.sh 的职责，
    # 由函数体级的 'rm '/systemctl 负断言保证本脚本不碰它们。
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
printf 'EXECUTED:%s:%s\n' "$(dirname "$0")" "$*" >> "$MOCK_EXEC_LOG"
EOF
    chmod 644 "${ASSET_DIR}/install-agent.sh"
    openssl dgst -sha256 -sign "$PRIV_KEY" -out "${ASSET_DIR}/install-agent.sh.sig" "${ASSET_DIR}/install-agent.sh"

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
    assert_file_contains "$exec_log" ":--uninstall"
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
    assert_file_contains "$run_log" "openssl dgst -sha256 -verify RELEASE_PUBKEY.pem -signature install-agent.sh.sig install-agent.sh"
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

    # 5. Root-owned, non-symlink, 0644, valid .sig MUST succeed.
    if ! run_uninstall_in_subshell "$PATH" "$ASSET_DIR" "$exec_log" "$local_script" "0" > "$run_log" 2>&1; then
        cat "$run_log" >&2
        fail "valid root-owned signed WAIT_AGENT_INSTALLER failed"
    fi
    assert_file_contains "$exec_log" "EXECUTED:${local_dir}:--uninstall"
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
            INSTALL_DIR="$TEST_ROOT"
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
test_verify_binary_compatible_captures_exit_without_timeout

printf 'install-wait smoke tests passed\n'
