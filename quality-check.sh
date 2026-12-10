#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
if [[ -z "${ROOT_DIR:-}" ]]; then
  if [[ -d "${SCRIPT_DIR}/wait-main" ]]; then
    ROOT_DIR="${SCRIPT_DIR}"
  elif [[ -d "${SCRIPT_DIR}/../wait-main" ]]; then
    ROOT_DIR="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
  else
    ROOT_DIR="${SCRIPT_DIR}"
  fi
fi

run_step() {
  local name="$1"
  shift
  echo ""
  echo "===== ${name} ====="
  "$@"
}

run_in_dir() {
  local dir="$1"
  shift
  (
    cd "$dir"
    "$@"
  )
}

require_dir() {
  local dir="$1"
  if [[ ! -d "$dir" ]]; then
    echo "[ERROR] Missing directory: $dir" >&2
    exit 1
  fi
}

require_executable() {
  local path="$1"
  local install_hint="$2"
  if [[ ! -x "$path" ]]; then
    echo "[ERROR] Missing executable: $path" >&2
    echo "        Install with: $install_hint" >&2
    exit 1
  fi
}

check_root_wrapper() {
  local wrapper_path="$1"
  local target_rel="$2"
  local mode="$3"

  if [[ ! -f "$wrapper_path" || -L "$wrapper_path" ]]; then
    echo "[ERROR] Missing or invalid root wrapper: $wrapper_path" >&2
    return 1
  fi
  if [[ ! -f "${ROOT_DIR}/${target_rel}" ]]; then
    echo "[ERROR] Missing canonical script: ${ROOT_DIR}/${target_rel}" >&2
    return 1
  fi
  case "$mode" in
    exec)
      if [[ ! -x "$wrapper_path" ]]; then
        echo "[ERROR] Root exec wrapper is not executable: $wrapper_path" >&2
        return 1
      fi
      if ! grep -Fq "exec \"\${ROOT_DIR}/${target_rel}\" \"\$@\"" "$wrapper_path"; then
        echo "[ERROR] Root wrapper ${wrapper_path} must delegate via exec to ${target_rel}" >&2
        return 1
      fi
      ;;
    source)
      if ! grep -Fq "source " "$wrapper_path" || ! grep -Fq "/${target_rel}" "$wrapper_path"; then
        echo "[ERROR] Root wrapper ${wrapper_path} must delegate via source to ${target_rel}" >&2
        return 1
      fi
      ;;
    *)
      echo "[ERROR] Unsupported wrapper mode: $mode" >&2
      return 1
      ;;
  esac
}

check_action_pins() {
  local workflow_file line line_number action_ref
  local failed=0

  for workflow_file in "$@"; do
    line_number=0
    while IFS= read -r line; do
      ((line_number += 1))
      if [[ ! "$line" =~ ^[[:space:]-]*uses:[[:space:]]*([^[:space:]#]+) ]]; then
        continue
      fi

      action_ref="${BASH_REMATCH[1]}"
      if [[ "$action_ref" == ./* ]]; then
        continue
      fi
      if [[ "$action_ref" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(/[^@[:space:]]+)?@[0-9a-f]{40}$ ]]; then
        continue
      fi
      if [[ "$action_ref" =~ ^docker://[^@[:space:]]+@sha256:[0-9a-f]{64}$ ]]; then
        continue
      fi

      echo "[ERROR] Mutable or invalid action reference: ${workflow_file}:${line_number}: ${action_ref}" >&2
      failed=1
    done < "$workflow_file"
  done

  if [[ "$failed" -ne 0 ]]; then
    return 1
  fi
}

require_dir "${ROOT_DIR}/wait-main"
require_dir "${ROOT_DIR}/wait-agent-main"
require_dir "${ROOT_DIR}/wait-web-next"

GOVULNCHECK_BIN="${GOVULNCHECK_BIN:-$(go env GOPATH)/bin/govulncheck}"
ACTIONLINT_BIN="${ACTIONLINT_BIN:-$(go env GOPATH)/bin/actionlint}"
require_executable "$GOVULNCHECK_BIN" "go install golang.org/x/vuln/cmd/govulncheck@v1.6.0"
require_executable "$ACTIONLINT_BIN" "go install github.com/rhysd/actionlint/cmd/actionlint@v1.7.7"
govulncheck_version="$("$GOVULNCHECK_BIN" -version 2>&1)"
if [[ "$govulncheck_version" != *"Scanner: govulncheck@v1.6.0"* ]]; then
  echo "[ERROR] govulncheck must be v1.6.0" >&2
  echo "        Install with: go install golang.org/x/vuln/cmd/govulncheck@v1.6.0" >&2
  exit 1
fi
actionlint_version="$("$ACTIONLINT_BIN" -version 2>&1)"
if [[ "$actionlint_version" != *"v1.7.7"* ]]; then
  echo "[ERROR] actionlint must be v1.7.7" >&2
  echo "        Install with: go install github.com/rhysd/actionlint/cmd/actionlint@v1.7.7" >&2
  exit 1
fi

# review-2026-08-17 P2-2: record the exact local toolchain used by the gate.
run_step "toolchain: wait-main Go" run_in_dir "${ROOT_DIR}/wait-main" go version
run_step "toolchain: wait-agent-main Go" run_in_dir "${ROOT_DIR}/wait-agent-main" go version
run_step "toolchain: govulncheck" "$GOVULNCHECK_BIN" -version
run_step "toolchain: Node" node --version
run_step "toolchain: npm" npm --version
run_step "toolchain: actionlint" "$ACTIONLINT_BIN" -version

shopt -s nullglob
workflow_files=()
for workflow_dir in \
  "${ROOT_DIR}/wait-main/.github/workflows" \
  "${ROOT_DIR}/wait-agent-main/.github/workflows" \
  "${ROOT_DIR}/wait-web-next/.github/workflows" \
  "${ROOT_DIR}/wait-website/.github/workflows" \
  "${ROOT_DIR}/wait-release/.github/workflows"; do
  if [[ -d "$workflow_dir" ]]; then
    workflow_files+=("$workflow_dir"/*.yml "$workflow_dir"/*.yaml)
  fi
done
shopt -u nullglob
if [[ ${#workflow_files[@]} -eq 0 ]]; then
  echo "[ERROR] No GitHub Actions workflows found" >&2
  exit 1
fi
# review-2026-08-17 P2-3: third-party Actions must be immutable commits (or image digests).
run_step "workflows: immutable action refs" check_action_pins "${workflow_files[@]}"
actionlint_args=()
if ! command -v shellcheck >/dev/null 2>&1; then
  actionlint_args+=(-shellcheck=)
fi
run_step "workflows: actionlint" "$ACTIONLINT_BIN" "${actionlint_args[@]+"${actionlint_args[@]}"}" "${workflow_files[@]}"

# review-2026-08-17 P2-10/P2-11/P2-31: keep one canonical installer
# implementation and syntax-check every published/compatibility entry point.
installer_scripts=(
  "${ROOT_DIR}/quality-check.sh"
  "${ROOT_DIR}/release-unified.sh"
  "${ROOT_DIR}/release-version-plan.sh"
  "${ROOT_DIR}/wait-main/install-wait.sh"
  "${ROOT_DIR}/wait-agent-main/install.sh"
  "${ROOT_DIR}/wait-agent-main/scripts/verify-release-targets.sh"
  "${ROOT_DIR}/wait-release/install-wait.sh"
  "${ROOT_DIR}/wait-release/install-agent.sh"
  "${ROOT_DIR}/wait-release/quality-check.sh"
  "${ROOT_DIR}/wait-release/release-unified.sh"
  "${ROOT_DIR}/wait-release/release-version-plan.sh"
  "${ROOT_DIR}/wait-release/publish-release-output.sh"
  "${ROOT_DIR}/wait-release/tests/install-agent-smoke.sh"
  "${ROOT_DIR}/wait-release/tests/install-wait-smoke.sh"
)
version_plan_tests=()
for version_plan_test in \
  "${ROOT_DIR}/wait-release/release-version-plan-test.sh" \
  "${ROOT_DIR}/wait-release/tests/release-version-plan-test.sh"; do
  if [[ -f "$version_plan_test" ]]; then
    installer_scripts+=("$version_plan_test")
    version_plan_tests+=("$version_plan_test")
  fi
done
# review-2026-09-20 R11: bash accepts only one script; remaining paths are arguments.
for installer_script in "${installer_scripts[@]}"; do
  run_step "installers: bash syntax ${installer_script}" bash -n "$installer_script"
done
run_step \
  "installers: canonical wait installer copy" \
  diff -u \
  "${ROOT_DIR}/wait-main/install-wait.sh" \
  "${ROOT_DIR}/wait-release/install-wait.sh"
run_step \
  "release: canonical agent target manifest copy" \
  diff -u \
  "${ROOT_DIR}/wait-agent-main/update/release-targets.tsv" \
  "${ROOT_DIR}/wait-release/wait-agent-targets.tsv"
run_step "quality gate: root thin wrapper" \
  check_root_wrapper "${ROOT_DIR}/quality-check.sh" "wait-release/quality-check.sh" exec
run_step "release: root unified thin wrapper" \
  check_root_wrapper "${ROOT_DIR}/release-unified.sh" "wait-release/release-unified.sh" exec
run_step "release: root version plan thin wrapper" \
  check_root_wrapper "${ROOT_DIR}/release-version-plan.sh" "wait-release/release-version-plan.sh" source
run_step "installers: legacy agent compatibility help" \
  "${ROOT_DIR}/wait-agent-main/install.sh" --help
run_step "release: Agent target manifest consistency" \
  "${ROOT_DIR}/wait-agent-main/scripts/verify-release-targets.sh" \
  --release-dir "${ROOT_DIR}/wait-release"
for version_plan_test in "${version_plan_tests[@]+"${version_plan_tests[@]}"}"; do
  run_step "release: version plan unit tests" bash "$version_plan_test"
done
run_step "installers: agent install/upgrade/rollback smoke" \
  "${ROOT_DIR}/wait-release/tests/install-agent-smoke.sh"
run_step "installers: wait installer agent-uninstall menu convergence smoke" \
  "${ROOT_DIR}/wait-release/tests/install-wait-smoke.sh"

# Preserve the selected PATH/toolchain in subprocesses (review-2026-09-20 R11).
# Backend (wait-main) — single race-enabled pass avoids redundant non-race run.
run_step "wait-main: go test -race" run_in_dir "${ROOT_DIR}/wait-main" go test -race ./...
run_step "wait-main: go vet" run_in_dir "${ROOT_DIR}/wait-main" go vet ./...
run_step "wait-main: govulncheck" run_in_dir "${ROOT_DIR}/wait-main" "$GOVULNCHECK_BIN" ./...

# Agent (wait-agent-main) — single race-enabled pass avoids redundant non-race run.
run_step "wait-agent-main: go test -race" run_in_dir "${ROOT_DIR}/wait-agent-main" go test -race ./...
run_step "wait-agent-main: go vet" run_in_dir "${ROOT_DIR}/wait-agent-main" go vet ./...
run_step "wait-agent-main: govulncheck" run_in_dir "${ROOT_DIR}/wait-agent-main" "$GOVULNCHECK_BIN" ./...

# Frontend (wait-web-next)
# review-2026-08-17 P3-15: audit both the shipped graph and the complete build/test graph.
run_step "wait-web-next: npm ci" run_in_dir "${ROOT_DIR}/wait-web-next" npm ci --silent
run_step "wait-web-next: npm audit (production)" run_in_dir "${ROOT_DIR}/wait-web-next" npm audit --omit=dev --audit-level=high
run_step "wait-web-next: npm audit (all)" run_in_dir "${ROOT_DIR}/wait-web-next" npm audit --audit-level=moderate
run_step "wait-web-next: npm run test:unit" run_in_dir "${ROOT_DIR}/wait-web-next" npm run test:unit
run_step "wait-web-next: npm run build" run_in_dir "${ROOT_DIR}/wait-web-next" npm run build
run_step "wait-main: embedded frontend dist sync" \
  diff -u "${ROOT_DIR}/wait-web-next/dist/index.html" "${ROOT_DIR}/wait-main/public/defaultTheme/dist/index.html"
run_step "wait-web-next: npm run lint" run_in_dir "${ROOT_DIR}/wait-web-next" npm run lint
run_step "wait-web-next: npm run test:e2e" run_in_dir "${ROOT_DIR}/wait-web-next" npm run test:e2e

# Marketing site (wait-website)
#
# 之前完全不在质量门禁里（review-2026-07-26）：它没有 test/lint 脚本，但 build
# 里的 `tsc -b` 至少能挡住类型错误。目录不存在时跳过，保持脚本在精简 checkout 下可用。
if [[ -d "${ROOT_DIR}/wait-website" ]]; then
  run_step "wait-website: npm ci" run_in_dir "${ROOT_DIR}/wait-website" npm ci --silent
  run_step "wait-website: npm audit (production)" run_in_dir "${ROOT_DIR}/wait-website" npm audit --omit=dev --audit-level=high
  run_step "wait-website: npm audit (all)" run_in_dir "${ROOT_DIR}/wait-website" npm audit --audit-level=moderate
  run_step "wait-website: npm run build" run_in_dir "${ROOT_DIR}/wait-website" npm run build
else
  echo ""
  echo "===== wait-website: skipped (directory not present) ====="
fi

echo ""
echo "All quality checks completed."
