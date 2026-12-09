#!/usr/bin/env bash
# ==============================================================================
# tests/test_service_registry.sh: TASK-015 lib/service_registry.sh 单元测试
# 覆盖自动提取 .env、0600 权限隔离、无明文密钥落盘、端口/容器名冲突校验与注销
# ==============================================================================
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(cd "${TEST_DIR}/.." && pwd)"

TMP_DIR="/tmp/ops_test_reg_$$"
mkdir -p "${TMP_DIR}/proj1" "${TMP_DIR}/proj2" "${TMP_DIR}/services.d" "${TMP_DIR}/run"

cleanup() {
    rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

echo "=== [TEST] 开始测试 lib/service_registry.sh ==="

bash -n "${BASE_DIR}/lib/service_registry.sh"
echo "  [PASS] lib/service_registry.sh bash -n 语法检查通过"

export OPS_BASE_DIR="${BASE_DIR}"
export OPS_CONFIG_DIR="${TMP_DIR}/config"
export OPS_SERVICES_DIR="${TMP_DIR}/services.d"
export OPS_RUN_DIR="${TMP_DIR}/run"
export OPS_DATA_DIR="${TMP_DIR}/data"

# shellcheck source=../lib/service_registry.sh
source "${BASE_DIR}/lib/service_registry.sh"

# 1. 准备项目目录与 .env
touch "${TMP_DIR}/proj1/docker-compose.yml"
cat > "${TMP_DIR}/proj1/.env" <<'EOF'
PORT=4100
BACKEND_CONTAINER_NAME=portal-backend-prod
COMPOSE_PROJECT_NAME=portal-prod
STAGE=production
CHAIN=soneium
INTERNAL_HEALTH_TOKEN=super_secret_token_xyz_123456
EOF

ops_registry_register --id prod --dir "${TMP_DIR}/proj1" --env .env >/dev/null
CONF1="${OPS_SERVICES_DIR}/prod.conf"
[[ -f "${CONF1}" ]] || { echo "  [FAIL] 未生成 prod.conf"; exit 1; }

# 权限检查 (0600)
if ! ops_check_file_permission "${CONF1}"; then
    echo "  [FAIL] prod.conf 权限未达 0600"; exit 1
fi

# 确认配置中不包含明文 INTERNAL_HEALTH_TOKEN
if grep -q "super_secret_token_xyz_123456" "${CONF1}"; then
    echo "  [FAIL] prod.conf 不应存储明文 INTERNAL_HEALTH_TOKEN"; exit 1
fi

# 自动提取字段校验
[[ "$(ops_registry_get_var "${CONF1}" "HOST_PORT")" == "4100" ]] || { echo "  [FAIL] PORT 未正确提取"; exit 1; }
[[ "$(ops_registry_get_var "${CONF1}" "CONTAINER_NAME")" == "portal-backend-prod" ]] || { echo "  [FAIL] CONTAINER_NAME 未正确提取"; exit 1; }
[[ "$(ops_registry_get_var "${CONF1}" "RESTART_MODE")" == "compose" ]] || { echo "  [FAIL] RESTART_MODE 应为 compose"; exit 1; }
[[ "$(ops_registry_resolve_token "${CONF1}")" == "super_secret_token_xyz_123456" ]] || { echo "  [FAIL] Token 动态解析失败"; exit 1; }
echo "  [PASS] .env 自动提取、0600 权限与零明文密钥落盘验证通过"

# 2. 端口冲突拦截测试
cat > "${TMP_DIR}/proj2/.env" <<'EOF'
PORT=4100
CONTAINER_NAME=portal-backend-stag
EOF
if ops_registry_register --id stag --dir "${TMP_DIR}/proj2" --env .env >/dev/null 2>&1; then
    echo "  [FAIL] 端口冲突 4100 未被拦截"; exit 1
fi
echo "  [PASS] 端口冲突检测拦截成功"

# 3. 容器名冲突拦截测试
cat > "${TMP_DIR}/proj2/.env" <<'EOF'
PORT=4101
CONTAINER_NAME=portal-backend-prod
EOF
if ops_registry_register --id stag --dir "${TMP_DIR}/proj2" --env .env >/dev/null 2>&1; then
    echo "  [FAIL] 容器名冲突未拦截"; exit 1
fi
echo "  [PASS] 容器名冲突检测拦截成功"

# 4. 按容器名检索、列表与注销测试
found_conf=$(ops_registry_find_by_container "portal-backend-prod")
[[ "${found_conf}" == "${CONF1}" ]] || { echo "  [FAIL] 按容器名查找实例失败"; exit 1; }

list_out=$(ops_registry_list)
echo "${list_out}" | grep -q "portal-backend-prod" || { echo "  [FAIL] ops_registry_list 输出缺失"; exit 1; }

ops_registry_unregister prod >/dev/null
[[ ! -f "${CONF1}" ]] || { echo "  [FAIL] unregister 未删除配置文件"; exit 1; }
echo "  [PASS] 实例查找、列表渲染与注销测试通过"

echo "=== [TEST] lib/service_registry.sh 所有测试通过! ==="
