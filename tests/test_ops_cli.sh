#!/usr/bin/env bash
# ==============================================================================
# tests/test_ops_cli.sh: TASK-008 ops.sh CLI 入口与子命令分发测试
# ==============================================================================
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(cd "${TEST_DIR}/.." && pwd)"

TMP_DIR="/tmp/ops_test_cli_$$"
mkdir -p "${TMP_DIR}/config" "${TMP_DIR}/data"

cleanup() {
    rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

echo "=== [TEST] 开始测试 ops.sh 主入口 ==="

# 1. 语法检查
bash -n "${BASE_DIR}/ops.sh"
echo "  [PASS] ops.sh bash -n 语法检查通过"

# 2. 帮助与版本信息
help_out=$(bash "${BASE_DIR}/ops.sh" --help)
echo "${help_out}" | grep -q "Ops-Monitor v" || { echo "  [FAIL] --help 输出缺少版本标题"; exit 1; }
echo "${help_out}" | grep -q "ops dashboard" || { echo "  [FAIL] --help 输出缺少 dashboard 子命令"; exit 1; }
echo "  [PASS] ops --help 帮助文档输出正常"

ver_out=$(bash "${BASE_DIR}/ops.sh" -v)
echo "${ver_out}" | grep -q "Ops-Monitor v1.0.0" || { echo "  [FAIL] -v 输出版本不匹配: ${ver_out}"; exit 1; }
echo "  [PASS] ops -v 版本号输出正常"

# 3. ops status 单次体检测试
export OPS_CONFIG_DIR="${TMP_DIR}/config"
export OPS_CONFIG_FILE="${TMP_DIR}/config/ops.conf"
export OPS_DATA_DIR="${TMP_DIR}/data"
touch "${OPS_CONFIG_FILE}"

status_out=$(bash "${BASE_DIR}/ops.sh" status)
echo "${status_out}" | grep -q "Ops-Monitor 服务器健康体检报告" || { echo "  [FAIL] ops status 输出异常: ${status_out}"; exit 1; }
echo "  [PASS] ops status 执行正常"

# 3.1 ops alert 告警中心测试
alert_out=$(bash "${BASE_DIR}/ops.sh" alert)
echo "${alert_out}" | grep -q "Ops-Monitor 告警中心与阈值状态" || { echo "  [FAIL] ops alert 输出异常: ${alert_out}"; exit 1; }
echo "${alert_out}" | grep -q "CPU 使用率" || { echo "  [FAIL] ops alert 应包含 CPU 使用率"; exit 1; }
echo "  [PASS] ops alert 执行正常"

# 3.2 ops alert 极简阈值设置测试
bash "${BASE_DIR}/ops.sh" alert set cpu 92 >/dev/null
val_cpu=$(bash "${BASE_DIR}/ops.sh" config get ALERT_CPU_THRESHOLD)
[[ "${val_cpu}" == "92" ]] || { echo "  [FAIL] ops alert set cpu 92 校验失败"; exit 1; }

bash "${BASE_DIR}/ops.sh" alert mem 83 >/dev/null
val_mem=$(bash "${BASE_DIR}/ops.sh" config get ALERT_MEM_THRESHOLD)
[[ "${val_mem}" == "83" ]] || { echo "  [FAIL] ops alert mem 83 快捷设置失败"; exit 1; }

bash "${BASE_DIR}/ops.sh" alert cmem 77 >/dev/null
val_cmem=$(bash "${BASE_DIR}/ops.sh" config get ALERT_CONTAINER_MEM_THRESHOLD)
[[ "${val_cmem}" == "77" ]] || { echo "  [FAIL] ops alert cmem 77 快捷设置失败"; exit 1; }
echo "  [PASS] ops alert 快捷设置命令测试通过"

# 3.2.1 ops status / ops alert 与服务健康状态联动测试
mkdir -p "${TMP_DIR}/config/services.d" "${TMP_DIR}/data/state"
cat > "${TMP_DIR}/config/services.d/demo.conf" <<'EOF'
INSTANCE_ID="demo"
CONTAINER_NAME="demo-c"
HOST_PORT="4500"
ENABLED="true"
EOF
cat > "${TMP_DIR}/data/state/service_health.state" <<'EOF'
R_INST_demo_container_STATE=FIRING
R_INST_demo_container_SEV=CRITICAL
EOF
status_svc_out=$(OPS_CONFIG_DIR="${TMP_DIR}/config" bash "${BASE_DIR}/ops.sh" status)
echo "${status_svc_out}" | grep -q "CRITICAL" && echo "${status_svc_out}" | grep -q "服务健康:" || {
    echo "  [FAIL] ops status 未正确联动三层服务 CRITICAL 状态: ${status_svc_out}"; exit 1
}
alert_svc_out=$(OPS_CONFIG_DIR="${TMP_DIR}/config" bash "${BASE_DIR}/ops.sh" alert)
echo "${alert_svc_out}" | grep -q "容器内存阈值" && echo "${alert_svc_out}" | grep -q "demo" || {
    echo "  [FAIL] ops alert 未正确展示容器内存阈值或已注册实例: ${alert_svc_out}"; exit 1
}
echo "  [PASS] ops status / ops alert 三层服务状态联动测试通过"

# 3.3 ops docker / ops ps 实时容器监控测试
docker_out=$(bash "${BASE_DIR}/ops.sh" docker)
echo "${docker_out}" | grep -q "Ops-Monitor Docker 容器实时资源监控" || { echo "  [FAIL] ops docker 输出异常: ${docker_out}"; exit 1; }
ps_out=$(bash "${BASE_DIR}/ops.sh" ps)
echo "${ps_out}" | grep -q "Ops-Monitor Docker 容器实时资源监控" || { echo "  [FAIL] ops ps 输出异常: ${ps_out}"; exit 1; }
echo "  [PASS] ops docker 与 ops ps 路由执行正常"


# 4. ops history 历史大图测试
history_out=$(bash "${BASE_DIR}/ops.sh" history cpu)
echo "${history_out}" | grep -q "CPU 负载使用率历史" || { echo "  [FAIL] ops history cpu 输出异常: ${history_out}"; exit 1; }
echo "  [PASS] ops history cpu 执行正常"

# 5. ops config 配置管理测试
bash "${BASE_DIR}/ops.sh" config set ALERT_CPU_THRESHOLD 78
val_out=$(bash "${BASE_DIR}/ops.sh" config get ALERT_CPU_THRESHOLD)
[[ "${val_out}" == "78" ]] || { echo "  [FAIL] ops config get 不等于设置的 78: ${val_out}"; exit 1; }
echo "  [PASS] ops config set/get 路由测试通过"

list_out=$(bash "${BASE_DIR}/ops.sh" config list)
echo "${list_out}" | grep -q "ALERT_CPU_THRESHOLD" || { echo "  [FAIL] ops config list 输出缺失"; exit 1; }
echo "  [PASS] ops config list 输出测试通过"

b64_out=$(bash "${BASE_DIR}/ops.sh" config export --base64)
[[ -n "${b64_out}" ]] || { echo "  [FAIL] ops config export --base64 结果为空"; exit 1; }
echo "  [PASS] ops config export --base64 测试通过"

# 6. ops archive 归档测试
archive_out=$(bash "${BASE_DIR}/ops.sh" archive --run 2>&1)
echo "${archive_out}" | grep -q "手动归档执行完成" || { echo "  [FAIL] ops archive --run 输出异常: ${archive_out}"; exit 1; }
echo "  [PASS] ops archive --run 执行正常"

echo "=== [TEST] ops.sh 所有测试通过! ==="
