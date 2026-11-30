#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALLER="${ROOT_DIR}/install-agent.sh"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/wait-agent-installer-smoke.XXXXXX")"
TEST_ROOT="$(cd -P "$TEST_ROOT" && pwd)" # R01: fixture paths must not contain host /var symlinks.

cleanup() {
    rm -rf "$TEST_ROOT"
}
trap cleanup EXIT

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
        fail "${file_path} must not contain text: ${unexpected}"
    fi
}

write_mock_commands() {
    local mock_bin="$1"
    mkdir -p "$mock_bin"

    cat > "${mock_bin}/uname" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
    -s) printf 'Linux\n' ;;
    -m) printf 'x86_64\n' ;;
    *) printf 'Linux\n' ;;
esac
EOF

    cat > "${mock_bin}/curl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
output_path=""
url=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --output|-o) output_path="$2"; shift 2 ;;
        https://*) url="$1"; shift ;;
        *) shift ;;
    esac
done
[[ -n "$output_path" && -n "$url" ]]
asset_name="${url##*/}"
printf '%s\n' "$asset_name" >> "$MOCK_DOWNLOAD_LOG"
cp "${MOCK_RELEASE_ASSET_DIR}/${asset_name}" "$output_path"
EOF

    cat > "${mock_bin}/openssl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
if [[ "${1:-}" != "dgst" || "${2:-}" != "-sha256" || "${3:-}" != "-verify" ]]; then
    printf 'unexpected openssl command: %s\n' "$*" >&2
    exit 1
fi
signature_path="${6:-}"
file_path="${7:-}"
[[ -s "$signature_path" && -s "$file_path" ]]
if head -n 1 "$file_path" | grep -Fq $'schema\tos\tarch\tfilename'; then
    printf 'wait-agent-targets.tsv\n' >> "$MOCK_SIGNATURE_LOG"
else
    printf '%s\n' "$(basename "$file_path")" >> "$MOCK_SIGNATURE_LOG"
fi
EOF

    cat > "${mock_bin}/systemctl" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
command_name="${1:-}"
active_path="${MOCK_SYSTEMCTL_STATE_DIR}/active"
enabled_path="${MOCK_SYSTEMCTL_STATE_DIR}/enabled"
restart_count_path="${MOCK_SYSTEMCTL_STATE_DIR}/restart-count"
pid=4242

case "$command_name" in
    list-units|daemon-reload|reset-failed)
        exit 0
        ;;
    is-active)
        [[ -f "$active_path" ]]
        ;;
    is-enabled)
        [[ -f "$enabled_path" ]]
        ;;
    enable)
        : > "$enabled_path"
        ;;
    disable)
        rm -f "$enabled_path"
        ;;
    stop)
        rm -f "$active_path"
        rm -rf "${MOCK_PROC_ROOT:?}/${pid}"
        ;;
    restart)
        restart_count=0
        if [[ -f "$restart_count_path" ]]; then
            restart_count="$(<"$restart_count_path")"
        fi
        restart_count=$((restart_count + 1))
        printf '%s\n' "$restart_count" > "$restart_count_path"
        : > "$active_path"
        rm -rf "${MOCK_PROC_ROOT:?}/${pid}"
        mkdir -p "${MOCK_PROC_ROOT}/${pid}"
        ln -s "$MOCK_AGENT_PATH" "${MOCK_PROC_ROOT}/${pid}/exe"

        unset AGENT_ENDPOINT AGENT_TOKEN
        # The generated EnvironmentFile uses shell-compatible double quotes.
        # shellcheck disable=SC1090
        source "$MOCK_ENV_FILE"
        if [[ "${MOCK_HEALTH_FAIL_ON_RESTART:-0}" == "$restart_count" ]]; then
            AGENT_TOKEN="health-check-mismatch"
        fi
        printf 'AGENT_ENDPOINT=%s\0AGENT_TOKEN=%s\0' \
            "$AGENT_ENDPOINT" "$AGENT_TOKEN" > "${MOCK_PROC_ROOT}/${pid}/environ"
        ;;
    show)
        if [[ -f "$active_path" ]]; then
            printf '%s\n' "$pid"
        else
            printf '0\n'
        fi
        ;;
    *)
        printf 'unexpected systemctl command: %s\n' "$*" >&2
        exit 1
        ;;
esac
EOF

    cat > "${mock_bin}/chown" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${MOCK_CHOWN_LOG:-}" ]]; then
    printf '%s\n' "$*" >> "$MOCK_CHOWN_LOG"
fi
exit 0
EOF
    chmod +x "${mock_bin}/uname" "${mock_bin}/curl" "${mock_bin}/openssl" "${mock_bin}/systemctl" "${mock_bin}/chown"
}

new_case() {
    local name="$1"
    CASE_ROOT="${TEST_ROOT}/${name}"
    INSTALL_DIR="${CASE_ROOT}/install"
    SYSTEMD_DIR="${CASE_ROOT}/systemd"
    PROC_ROOT="${CASE_ROOT}/proc"
    STATE_DIR="${CASE_ROOT}/state"
    MOCK_BIN="${CASE_ROOT}/mock-bin"
    NEW_BINARY="${CASE_ROOT}/new-agent"
    RELEASE_ASSET_DIR="${CASE_ROOT}/release-assets"
    DOWNLOAD_LOG="${CASE_ROOT}/downloads.log"
    SIGNATURE_LOG="${CASE_ROOT}/signatures.log"
    CHOWN_LOG="${CASE_ROOT}/chown.log"
    mkdir -p "$SYSTEMD_DIR" "$PROC_ROOT" "$STATE_DIR" "$RELEASE_ASSET_DIR"
    printf '#!/bin/sh\n# new signed agent\nexit 0\n' > "$NEW_BINARY"
    chmod +x "$NEW_BINARY"
    cp "$NEW_BINARY" "${RELEASE_ASSET_DIR}/wait-agent-linux-amd64"
    sha256sum "${RELEASE_ASSET_DIR}/wait-agent-linux-amd64" | awk '{print $1}' \
        > "${RELEASE_ASSET_DIR}/wait-agent-linux-amd64.sha256"
    printf 'mock binary signature\n' > "${RELEASE_ASSET_DIR}/wait-agent-linux-amd64.sig"
    cp "${ROOT_DIR}/../wait-agent-main/update/release-targets.tsv" \
        "${RELEASE_ASSET_DIR}/wait-agent-targets.tsv"
    printf 'mock manifest signature\n' > "${RELEASE_ASSET_DIR}/wait-agent-targets.tsv.sig"
    write_mock_commands "$MOCK_BIN"
}

seed_existing_install() {
    mkdir -p "$INSTALL_DIR"
    printf '#!/bin/sh\n# old agent\nexit 0\n' > "${INSTALL_DIR}/agent"
    chmod +x "${INSTALL_DIR}/agent"
    cat > "${INSTALL_DIR}/wait-agent.env" <<'EOF'
AGENT_ENDPOINT="https://old.example"
AGENT_TOKEN="old-token"
EOF
    cat > "${SYSTEMD_DIR}/wait-agent.service" <<EOF
[Service]
ExecStart="${INSTALL_DIR}/agent"
WorkingDirectory="${INSTALL_DIR}"
EnvironmentFile=-"${INSTALL_DIR}/wait-agent.env"
# old unit marker
EOF
    : > "${STATE_DIR}/active"
    : > "${STATE_DIR}/enabled"
}

run_installer() {
    local endpoint="$1"
    local token="$2"
    env \
        PATH="${MOCK_BIN}:/usr/bin:/bin:/usr/sbin:/sbin" \
        WAIT_AGENT_INSTALLER_TEST_MODE=1 \
        WAIT_AGENT_INSTALLER_RUNTIME_USER="${MOCK_RUNTIME_USER:-root}" \
        WAIT_AGENT_INSTALLER_RUNTIME_GROUP="${MOCK_RUNTIME_GROUP:-root}" \
        WAIT_AGENT_INSTALLER_SYSTEMD_DIR="$SYSTEMD_DIR" \
        WAIT_AGENT_INSTALLER_PROC_ROOT="$PROC_ROOT" \
        WAIT_AGENT_INSTALLER_AGENT_DATA_DIR="${CASE_ROOT}/legacy-state" \
        WAIT_AGENT_INSTALLER_LEGACY_ETC_DIR="${CASE_ROOT}/legacy-etc" \
        WAIT_AGENT_INSTALLER_HEALTH_ATTEMPTS=2 \
        WAIT_AGENT_INSTALLER_HEALTH_POLL_INTERVAL=0 \
        WAIT_AGENT_RELEASE_REPO_URL="https://release.test/releases" \
        MOCK_RELEASE_ASSET_DIR="$RELEASE_ASSET_DIR" \
        MOCK_DOWNLOAD_LOG="$DOWNLOAD_LOG" \
        MOCK_SIGNATURE_LOG="$SIGNATURE_LOG" \
        MOCK_CHOWN_LOG="$CHOWN_LOG" \
        MOCK_SYSTEMCTL_STATE_DIR="$STATE_DIR" \
        MOCK_PROC_ROOT="$PROC_ROOT" \
        MOCK_AGENT_PATH="${INSTALL_DIR}/agent" \
        MOCK_ENV_FILE="${INSTALL_DIR}/wait-agent.env" \
        MOCK_HEALTH_FAIL_ON_RESTART="${MOCK_HEALTH_FAIL_ON_RESTART:-0}" \
        "$INSTALLER" \
        --endpoint "$endpoint" \
        --token "$token" \
        --install-dir "$INSTALL_DIR"
}

run_uninstaller() {
    env \
        PATH="${MOCK_BIN}:/usr/bin:/bin:/usr/sbin:/sbin" \
        WAIT_AGENT_INSTALLER_TEST_MODE=1 \
        WAIT_AGENT_INSTALLER_SYSTEMD_DIR="$SYSTEMD_DIR" \
        WAIT_AGENT_INSTALLER_PROC_ROOT="$PROC_ROOT" \
        WAIT_AGENT_INSTALLER_AGENT_DATA_DIR="${CASE_ROOT}/legacy-state" \
        WAIT_AGENT_INSTALLER_LEGACY_ETC_DIR="${CASE_ROOT}/legacy-etc" \
        WAIT_AGENT_RELEASE_REPO_URL="https://release.test/releases" \
        MOCK_SYSTEMCTL_STATE_DIR="$STATE_DIR" \
        MOCK_PROC_ROOT="$PROC_ROOT" \
        "$INSTALLER" \
        --uninstall \
        --install-dir "$INSTALL_DIR"
}

test_first_install() {
    new_case first-install
    run_installer "https://first.example" "first-token" > "${CASE_ROOT}/installer.log" 2>&1
    cmp "$NEW_BINARY" "${INSTALL_DIR}/agent"
    assert_file_contains "${INSTALL_DIR}/wait-agent.env" 'AGENT_ENDPOINT="https://first.example"'
    assert_file_contains "${INSTALL_DIR}/wait-agent.env" 'AGENT_TOKEN="first-token"'
    [[ -f "${STATE_DIR}/active" && -f "${STATE_DIR}/enabled" ]]
    [[ "$(<"${STATE_DIR}/restart-count")" == "1" ]]
    assert_file_contains "$DOWNLOAD_LOG" 'wait-agent-targets.tsv'
    assert_file_contains "$DOWNLOAD_LOG" 'wait-agent-targets.tsv.sig'
    assert_file_contains "$DOWNLOAD_LOG" 'wait-agent-linux-amd64'
    assert_file_contains "$SIGNATURE_LOG" 'wait-agent-targets.tsv'
    assert_file_contains "$SIGNATURE_LOG" '.agent.download.'
}

test_upgrade() {
    new_case upgrade
    seed_existing_install
    run_installer "https://upgrade.example" "upgrade-token" > "${CASE_ROOT}/installer.log" 2>&1
    cmp "$NEW_BINARY" "${INSTALL_DIR}/agent"
    assert_file_contains "${INSTALL_DIR}/wait-agent.env" 'AGENT_ENDPOINT="https://upgrade.example"'
    assert_file_contains "${INSTALL_DIR}/wait-agent.env" 'AGENT_TOKEN="upgrade-token"'
    if grep -Fq 'old unit marker' "${SYSTEMD_DIR}/wait-agent.service"; then
        fail "upgrade retained the old unit file"
    fi
    [[ "$(<"${STATE_DIR}/restart-count")" == "1" ]]
}

test_credential_rotation_restarts() {
    new_case credential-rotation
    seed_existing_install
    cp "$NEW_BINARY" "${INSTALL_DIR}/agent"
    run_installer "https://rotated.example" "rotated-token" > "${CASE_ROOT}/installer.log" 2>&1
    assert_file_contains "${PROC_ROOT}/4242/environ" 'AGENT_ENDPOINT=https://rotated.example'
    assert_file_contains "${PROC_ROOT}/4242/environ" 'AGENT_TOKEN=rotated-token'
    [[ "$(<"${STATE_DIR}/restart-count")" == "1" ]]
}

test_health_failure_rolls_back() {
    new_case rollback
    seed_existing_install
    cp "${INSTALL_DIR}/agent" "${CASE_ROOT}/expected-old-agent"
    cp "${INSTALL_DIR}/wait-agent.env" "${CASE_ROOT}/expected-old-env"
    cp "${SYSTEMD_DIR}/wait-agent.service" "${CASE_ROOT}/expected-old-unit"

    MOCK_HEALTH_FAIL_ON_RESTART=1
    if run_installer "https://broken.example" "broken-token" > "${CASE_ROOT}/installer.log" 2>&1; then
        fail "health mismatch unexpectedly succeeded"
    fi
    unset MOCK_HEALTH_FAIL_ON_RESTART

    cmp "${CASE_ROOT}/expected-old-agent" "${INSTALL_DIR}/agent"
    cmp "${CASE_ROOT}/expected-old-env" "${INSTALL_DIR}/wait-agent.env"
    cmp "${CASE_ROOT}/expected-old-unit" "${SYSTEMD_DIR}/wait-agent.service"
    [[ -f "${STATE_DIR}/active" && -f "${STATE_DIR}/enabled" ]]
    [[ "$(<"${STATE_DIR}/restart-count")" == "2" ]]
    if find "$CASE_ROOT" -name '*.rollback.*' -print -quit | grep -q .; then
        fail "successful rollback left backup files behind"
    fi
}

test_special_character_serialization() {
    new_case 'special-chars'
    local endpoint='https://special.example/a path?x=<node>&q="quoted"'
    local token='token with spaces "quotes" \ backslash <xml>&'

    run_installer "$endpoint" "$token" > "${CASE_ROOT}/installer.log" 2>&1
    assert_file_contains "${INSTALL_DIR}/wait-agent.env" \
        'AGENT_ENDPOINT="https://special.example/a path?x=<node>&q=\"quoted\""'
    assert_file_contains "${INSTALL_DIR}/wait-agent.env" \
        'AGENT_TOKEN="token with spaces \"quotes\" \\ backslash <xml>&"'
    assert_file_contains "${SYSTEMD_DIR}/wait-agent.service" "EnvironmentFile=-${INSTALL_DIR}/wait-agent.env"
    assert_file_contains "${SYSTEMD_DIR}/wait-agent.service" "WorkingDirectory=${INSTALL_DIR}"
    assert_file_contains "${SYSTEMD_DIR}/wait-agent.service" "ExecStart=\"${INSTALL_DIR}/agent\""
    assert_file_contains "${SYSTEMD_DIR}/wait-agent.service" "ReadWritePaths=\"${INSTALL_DIR}\""
    assert_file_not_contains "${SYSTEMD_DIR}/wait-agent.service" 'EnvironmentFile=-"'
    assert_file_not_contains "${SYSTEMD_DIR}/wait-agent.service" 'WorkingDirectory="'

    tr '\0' '\n' < "${PROC_ROOT}/4242/environ" > "${CASE_ROOT}/effective-environ"
    assert_file_contains "${CASE_ROOT}/effective-environ" "AGENT_ENDPOINT=$endpoint"
    assert_file_contains "${CASE_ROOT}/effective-environ" "AGENT_TOKEN=$token"
}

run_installer_with_args() {
    local install_dir="$1"
    local service_name="${2:-wait-agent}"
    env \
        PATH="${MOCK_BIN}:/usr/bin:/bin:/usr/sbin:/sbin" \
        WAIT_AGENT_INSTALLER_TEST_MODE=1 \
        WAIT_AGENT_INSTALLER_RUNTIME_USER="${MOCK_RUNTIME_USER:-root}" \
        WAIT_AGENT_INSTALLER_RUNTIME_GROUP="${MOCK_RUNTIME_GROUP:-root}" \
        WAIT_AGENT_INSTALLER_SYSTEMD_DIR="$SYSTEMD_DIR" \
        WAIT_AGENT_INSTALLER_PROC_ROOT="$PROC_ROOT" \
        WAIT_AGENT_INSTALLER_AGENT_DATA_DIR="${CASE_ROOT}/legacy-state" \
        WAIT_AGENT_INSTALLER_LEGACY_ETC_DIR="${CASE_ROOT}/legacy-etc" \
        WAIT_AGENT_INSTALLER_HEALTH_ATTEMPTS=2 \
        WAIT_AGENT_INSTALLER_HEALTH_POLL_INTERVAL=0 \
        WAIT_AGENT_RELEASE_REPO_URL="https://release.test/releases" \
        MOCK_RELEASE_ASSET_DIR="$RELEASE_ASSET_DIR" \
        MOCK_DOWNLOAD_LOG="$DOWNLOAD_LOG" \
        MOCK_SIGNATURE_LOG="$SIGNATURE_LOG" \
        MOCK_CHOWN_LOG="$CHOWN_LOG" \
        MOCK_SYSTEMCTL_STATE_DIR="$STATE_DIR" \
        MOCK_PROC_ROOT="$PROC_ROOT" \
        MOCK_AGENT_PATH="${install_dir}/agent" \
        MOCK_ENV_FILE="${install_dir}/${service_name}.env" \
        "$INSTALLER" \
        --endpoint "https://validate.example" \
        --token "validate-token" \
        --install-dir "$install_dir" \
        --install-service-name "$service_name"
}

test_rejects_unsafe_install_dir_and_home_paths() {
    new_case reject-unsafe-inputs
    local bad_dir
    for bad_dir in \
        "${CASE_ROOT}/bad%specifier" \
        "${CASE_ROOT}/bad space" \
        "${CASE_ROOT}/bad\"quote" \
        "${CASE_ROOT}/bad'single" \
        "${CASE_ROOT}/bad\\slash" \
        "${CASE_ROOT}/bad"$'\t'"tab" \
        "${CASE_ROOT}/bad"$'\x01'"ctrl"; do
        if run_installer_with_args "$bad_dir" > "${CASE_ROOT}/reject.log" 2>&1; then
            fail "installer accepted unsafe INSTALL_DIR: ${bad_dir}"
        fi
        assert_file_contains "${CASE_ROOT}/reject.log" "安装目录不能包含空白字符"
    done

    local home_dir
    for home_dir in /home /home/alice /home/alice/wait /root /root/wait /opt/../root/wait; do
        if run_installer_with_args "$home_dir" > "${CASE_ROOT}/reject.log" 2>&1; then
            fail "installer accepted ProtectHome-incompatible INSTALL_DIR: ${home_dir}"
        fi
        assert_file_contains "${CASE_ROOT}/reject.log" "ProtectHome=true"
    done

    local bad_svc
    for bad_svc in 'bad%svc' 'bad svc' 'bad"svc' '../evil' 'wait..agent'; do
        if run_installer_with_args "$INSTALL_DIR" "$bad_svc" > "${CASE_ROOT}/reject.log" 2>&1; then
            fail "installer accepted unsafe SERVICE_NAME: ${bad_svc}"
        fi
    done
}

test_unit_hardening() {
    new_case unit-hardening
    # Verify the ordinary service identity too; test mode must not hide the
    # capability needed by non-root ICMP or lose it after upgrades. R04.
    MOCK_RUNTIME_USER=wait-agent MOCK_RUNTIME_GROUP=wait-agent \
        run_installer "https://hardening.example" "hardening-token" > "${CASE_ROOT}/installer.log" 2>&1
    local unit="${SYSTEMD_DIR}/wait-agent.service"
    local directive
    for directive in \
        'ProtectSystem=strict' \
        'NoNewPrivileges=true' \
        'User=wait-agent' \
        'Group=wait-agent' \
        'AmbientCapabilities=CAP_NET_RAW' \
        'CapabilityBoundingSet=CAP_NET_RAW' \
        'PrivateTmp=true' \
        'ProtectHome=true' \
        'ProtectControlGroups=true' \
        'ProtectKernelTunables=true' \
        'ProtectKernelModules=true' \
        'RestrictSUIDSGID=true' \
        'LockPersonality=true' \
        'RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK' \
        'RestrictNamespaces=true' \
        'SystemCallArchitectures=native' \
        'MemoryDenyWriteExecute=true'
    do
        assert_file_contains "$unit" "$directive"
    done
    assert_file_contains "$unit" "ReadWritePaths=\"${INSTALL_DIR}\""
    if [[ "$(grep -c '^ReadWritePaths=' "$unit")" != "1" ]]; then
        fail "unit must declare exactly one ReadWritePaths"
    fi
    if grep -Eq 'ProtectSystem=full|var/lib' "$unit"; then
        fail "unit must not use ProtectSystem=full or reference var/lib"
    fi
}

test_uninstall() {
    new_case uninstall
    seed_existing_install
    # 自更新产物 + 运行状态 + 旧版残留（目录路径经测试模式变量重定向到临时目录）
    printf 'stale' > "${INSTALL_DIR}/agent.prev"
    printf 'stale' > "${INSTALL_DIR}/agent.pending_update"
    printf '{}' > "${INSTALL_DIR}/agent.update_state.json"
    printf '{}' > "${INSTALL_DIR}/agent.failed_update.json"
    printf '{}' > "${INSTALL_DIR}/agent.failed_update.json.tmp"
    printf '{}' > "${INSTALL_DIR}/auto-discovery.json"
    printf 'netstatic' > "${INSTALL_DIR}/net_static.json"
    mkdir -p "${CASE_ROOT}/legacy-state" "${CASE_ROOT}/legacy-etc"
    printf 'netstatic' > "${CASE_ROOT}/legacy-state/net_static.json"
    printf 'netstatic' > "${CASE_ROOT}/legacy-etc/net_static.json"

    if ! run_uninstaller > "${CASE_ROOT}/uninstall.log" 2>&1; then
        cat "${CASE_ROOT}/uninstall.log" >&2
        fail "uninstaller failed on legacy quoted unit"
    fi

    [[ ! -e "$INSTALL_DIR" ]] || fail "install dir survived uninstall"
    [[ ! -f "${SYSTEMD_DIR}/wait-agent.service" ]] || fail "unit file survived uninstall"
    [[ ! -f "${STATE_DIR}/active" && ! -f "${STATE_DIR}/enabled" ]] \
        || fail "service was not stopped/disabled"
    [[ ! -e "${CASE_ROOT}/legacy-state" ]] || fail "legacy state dir survived uninstall"
    [[ ! -e "${CASE_ROOT}/legacy-etc" ]] || fail "legacy etc dir survived uninstall"

    # 幂等：对已卸载干净的环境重复执行仍成功
    run_uninstaller > "${CASE_ROOT}/uninstall-again.log" 2>&1
    [[ ! -e "$INSTALL_DIR" ]] || fail "idempotent reinstall of artifacts happened"

    # 同样验证新版（无引号 EnvironmentFile/WorkingDirectory）安装后的卸载
    new_case uninstall-unquoted
    run_installer "https://unquoted.example" "unquoted-token" > "${CASE_ROOT}/installer.log" 2>&1
    printf '{}' > "${INSTALL_DIR}/agent.failed_update.json"
    printf '{}' > "${INSTALL_DIR}/auto-discovery.json"
    if ! run_uninstaller > "${CASE_ROOT}/uninstall.log" 2>&1; then
        cat "${CASE_ROOT}/uninstall.log" >&2
        fail "uninstaller failed on new unquoted unit"
    fi
    [[ ! -e "$INSTALL_DIR" && ! -f "${SYSTEMD_DIR}/wait-agent.service" ]] || fail "unquoted install survived uninstall"
}

test_nonroot_chown_and_rollback_metadata() {
    new_case nonroot-chown
    seed_existing_install
    chmod 755 "$INSTALL_DIR"
    printf 'prev' > "${INSTALL_DIR}/agent.prev"
    printf 'v1' > "${INSTALL_DIR}/agent.pending_update"
    printf '{}' > "${INSTALL_DIR}/agent.update_state.json"
    printf '{}' > "${INSTALL_DIR}/agent.failed_update.json"
    printf '{}' > "${INSTALL_DIR}/auto-discovery.json"

    MOCK_RUNTIME_USER=wait-agent MOCK_RUNTIME_GROUP=wait-agent \
        run_installer "https://nonroot.example" "nonroot-token" > "${CASE_ROOT}/installer.log" 2>&1

    assert_file_contains "$CHOWN_LOG" "wait-agent:wait-agent ${INSTALL_DIR} ${INSTALL_DIR}/agent"
    assert_file_contains "$CHOWN_LOG" "wait-agent:wait-agent ${INSTALL_DIR}/agent.prev"
    assert_file_contains "$CHOWN_LOG" "wait-agent:wait-agent ${INSTALL_DIR}/agent.pending_update"
    assert_file_contains "$CHOWN_LOG" "wait-agent:wait-agent ${INSTALL_DIR}/agent.update_state.json"
    assert_file_contains "$CHOWN_LOG" "wait-agent:wait-agent ${INSTALL_DIR}/agent.failed_update.json"
    assert_file_contains "$CHOWN_LOG" "wait-agent:wait-agent ${INSTALL_DIR}/auto-discovery.json"
    assert_file_not_contains "$CHOWN_LOG" "${INSTALL_DIR}/wait-agent.env"

    # Rollback must restore directory mode and state-file ownership.
    new_case nonroot-rollback
    seed_existing_install
    chmod 755 "$INSTALL_DIR"
    printf 'prev' > "${INSTALL_DIR}/agent.prev"
    local orig_mode
    orig_mode="$(stat -c '%a' "$INSTALL_DIR" 2>/dev/null || stat -f '%Lp' "$INSTALL_DIR")"
    [[ "$orig_mode" == "755" ]] || fail "expected initial mode 755, got ${orig_mode}"

    MOCK_RUNTIME_USER=wait-agent MOCK_RUNTIME_GROUP=wait-agent MOCK_HEALTH_FAIL_ON_RESTART=1 \
        run_installer "https://broken.example" "broken-token" > "${CASE_ROOT}/installer.log" 2>&1 && \
        fail "nonroot rollback test unexpectedly succeeded"

    local restored_mode
    restored_mode="$(stat -c '%a' "$INSTALL_DIR" 2>/dev/null || stat -f '%Lp' "$INSTALL_DIR")"
    [[ "$restored_mode" == "755" ]] || fail "rollback did not restore install dir mode (got ${restored_mode})"
    local orig_owner
    orig_owner="$(stat -c '%u:%g' "$INSTALL_DIR" 2>/dev/null || stat -f '%u:%g' "$INSTALL_DIR")"
    assert_file_contains "$CHOWN_LOG" "${orig_owner} ${INSTALL_DIR}"
    assert_file_contains "$CHOWN_LOG" "${orig_owner} ${INSTALL_DIR}/agent.prev"
}

test_multi_instance_uninstall_preserves_shared_dirs() {
    new_case multi-instance-uninstall
    seed_existing_install
    printf 'User=wait-agent\n' >> "${SYSTEMD_DIR}/wait-agent.service"

    local install_dir_2="${CASE_ROOT}/install-2"
    mkdir -p "$install_dir_2"
    printf '#!/bin/sh\nexit 0\n' > "${install_dir_2}/agent"
    chmod +x "${install_dir_2}/agent"
    cat > "${install_dir_2}/wait-agent-2.env" <<'EOF'
AGENT_ENDPOINT="https://second.example"
AGENT_TOKEN="second-token"
EOF
    cat > "${SYSTEMD_DIR}/wait-agent-2.service" <<EOF
[Service]
ExecStart="${install_dir_2}/agent"
WorkingDirectory=${install_dir_2}
EnvironmentFile=-${install_dir_2}/wait-agent-2.env
User=wait-agent
EOF

    mkdir -p "${CASE_ROOT}/legacy-state" "${CASE_ROOT}/legacy-etc"
    printf 'netstatic' > "${CASE_ROOT}/legacy-state/net_static.json"
    printf 'netstatic' > "${CASE_ROOT}/legacy-etc/net_static.json"

    run_uninstaller_with_dir "$INSTALL_DIR" wait-agent > "${CASE_ROOT}/uninstall-1.log" 2>&1
    [[ ! -e "$INSTALL_DIR" && ! -f "${SYSTEMD_DIR}/wait-agent.service" ]] \
        || fail "first instance was not removed"
    [[ -d "$install_dir_2" && -f "${SYSTEMD_DIR}/wait-agent-2.service" ]] \
        || fail "second instance was affected"
    [[ -d "${CASE_ROOT}/legacy-state" && -d "${CASE_ROOT}/legacy-etc" ]] \
        || fail "shared legacy dirs were deleted while second instance still exists"

    run_uninstaller_with_dir "$install_dir_2" wait-agent-2 > "${CASE_ROOT}/uninstall-2.log" 2>&1
    [[ ! -e "$install_dir_2" && ! -f "${SYSTEMD_DIR}/wait-agent-2.service" ]] \
        || fail "second instance was not removed"
    [[ ! -e "${CASE_ROOT}/legacy-state" && ! -e "${CASE_ROOT}/legacy-etc" ]] \
        || fail "shared legacy dirs were not removed after last instance uninstalled"
}

test_uninstall_rejects_protected_dir() {
    new_case uninstall-protected
    seed_existing_install
    local path
    for path in /opt /opt/ //opt/// /opt/wait/.. /etc/ /var/lib/ /usr/local/; do
        if run_uninstaller_with_dir "$path" > "${CASE_ROOT}/uninstall.log" 2>&1; then
            fail "uninstall must refuse protected path $path"
        fi
        if ! grep -Eq '受保护路径|不能包含符号链接' "${CASE_ROOT}/uninstall.log"; then
            fail "protected/symlink path was not rejected explicitly: $path"
        fi
        [[ -f "${STATE_DIR}/active" ]] || fail "invalid path stopped an existing service"
    done
}

test_uninstall_normalizes_owned_path() {
    local suffix
    for suffix in '///' '/child/..'; do
        new_case "uninstall-normalized-${RANDOM}"
        seed_existing_install
        run_uninstaller_with_dir "${INSTALL_DIR}${suffix}" > "${CASE_ROOT}/uninstall.log" 2>&1
        [[ ! -e "$INSTALL_DIR" ]] || fail "normalized owned path survived uninstall"
    done
}

test_uninstall_rejects_symlinks_and_unrelated_instances() {
    new_case uninstall-symlink
    seed_existing_install
    ln -s "$INSTALL_DIR" "${CASE_ROOT}/linked-install"
    ln -s "$CASE_ROOT" "${CASE_ROOT}/linked-parent"
    local path
    for path in "${CASE_ROOT}/linked-install/" "${CASE_ROOT}/linked-parent/install" "${CASE_ROOT}/linked-install/../install"; do
        if run_uninstaller_with_dir "$path" > "${CASE_ROOT}/uninstall.log" 2>&1; then
            fail "uninstall followed symlink $path"
        fi
        [[ -f "${STATE_DIR}/active" && -f "${INSTALL_DIR}/agent" ]] || fail "symlink rejection modified installation"
    done
    mkdir -p "${CASE_ROOT}/unrelated"
    printf 'keep' > "${CASE_ROOT}/unrelated/sentinel"
    if run_uninstaller_with_dir "${CASE_ROOT}/unrelated" > "${CASE_ROOT}/uninstall.log" 2>&1; then
        fail "uninstall accepted unrelated directory"
    fi
    if run_uninstaller_with_dir "$INSTALL_DIR" other-instance > "${CASE_ROOT}/uninstall.log" 2>&1; then
        fail "uninstall accepted directory belonging to another service"
    fi
    [[ -f "${CASE_ROOT}/unrelated/sentinel" && -f "${INSTALL_DIR}/agent" && -f "${STATE_DIR}/active" ]] || fail "ownership rejection modified files or service"

    # Even a matching Agent unit must not authorize deleting a shared hub DB.
    mkdir -p "${INSTALL_DIR}/data"
    printf 'keep database' > "${INSTALL_DIR}/data/wait.db"
    if run_uninstaller > "${CASE_ROOT}/uninstall-shared.log" 2>&1; then
        fail "uninstall accepted a shared directory containing a database"
    fi
    [[ -f "${INSTALL_DIR}/data/wait.db" && -f "${INSTALL_DIR}/agent" && -f "${STATE_DIR}/active" ]] || fail "shared directory rejection modified files or service"
}

run_uninstaller_with_dir() {
    env \
        PATH="${MOCK_BIN}:/usr/bin:/bin:/usr/sbin:/sbin" \
        WAIT_AGENT_INSTALLER_TEST_MODE=1 \
        WAIT_AGENT_INSTALLER_SYSTEMD_DIR="$SYSTEMD_DIR" \
        WAIT_AGENT_INSTALLER_PROC_ROOT="$PROC_ROOT" \
        WAIT_AGENT_INSTALLER_AGENT_DATA_DIR="${CASE_ROOT}/legacy-state" \
        WAIT_AGENT_INSTALLER_LEGACY_ETC_DIR="${CASE_ROOT}/legacy-etc" \
        WAIT_AGENT_RELEASE_REPO_URL="https://release.test/releases" \
        MOCK_SYSTEMCTL_STATE_DIR="$STATE_DIR" \
        MOCK_PROC_ROOT="$PROC_ROOT" \
        "$INSTALLER" \
        --uninstall \
        --install-dir "$1" \
        --install-service-name "${2:-wait-agent}"
}

test_first_install
test_upgrade
test_credential_rotation_restarts
test_health_failure_rolls_back
test_special_character_serialization
test_rejects_unsafe_install_dir_and_home_paths
test_unit_hardening
test_uninstall
test_nonroot_chown_and_rollback_metadata
test_multi_instance_uninstall_preserves_shared_dirs
test_uninstall_rejects_protected_dir
test_uninstall_normalizes_owned_path
test_uninstall_rejects_symlinks_and_unrelated_instances

printf 'install-agent smoke tests passed\n'
