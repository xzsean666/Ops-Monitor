#!/usr/bin/env bash
# ==============================================================================
# tests/test_service_health.sh: lib/service_health.sh 业务服务健康探活与自愈测试
# ==============================================================================
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(cd "${TEST_DIR}/.." && pwd)"

TMP_DIR="/tmp/ops_test_srv_health_$$"
mkdir -p "${TMP_DIR}/state"

cleanup() {
    rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

echo "=== [TEST] 开始测试 lib/service_health.sh ==="

# 1. 语法检查
bash -n "${BASE_DIR}/lib/service_health.sh"
echo "  [PASS] lib/service_health.sh bash -n 语法检查通过"

# 2. 隔离环境变量与测试目录
export OPS_BASE_DIR="${BASE_DIR}"
export OPS_SERVICE_STATE_FILE="${TMP_DIR}/state/service_health.state"

# shellcheck source=../lib/service_health.sh
source "${BASE_DIR}/lib/service_health.sh"

# Mock Webhook 广播计数器与自愈命令执行记录
SERVICE_WEBHOOK_CALLS=0
LAST_SERVICE_RECOVERED=0
LAST_SERVICE_NAME=""
LAST_SERVICE_CODE=""

ops_webhook_broadcast_service() {
    SERVICE_WEBHOOK_CALLS=$(( SERVICE_WEBHOOK_CALLS + 1 ))
    LAST_SERVICE_NAME="$1"
    LAST_SERVICE_CODE="$3"
    LAST_SERVICE_RECOVERED="${5:-0}"
    echo "  [MOCK_WEBHOOK] 服务通知触发: 服务=$1, URL=$2, Code=$3, 恢复=$LAST_SERVICE_RECOVERED"
}

RESTART_CMD_TRIGGER_COUNT=0
mock_restart_command() {
    RESTART_CMD_TRIGGER_COUNT=$(( RESTART_CMD_TRIGGER_COUNT + 1 ))
    echo "  [MOCK_RESTART] 执行自愈动作 (次数: ${RESTART_CMD_TRIGGER_COUNT})"
}

# 3. 正常服务探活测试 (使用 mock curl 模拟 200 OK)
# 重载 curl 模拟健康服务
curl() {
    echo "200"
}

ops_service_health_check_one "Test-Service-A" "http://127.0.0.1:8080/health" "mock_restart_command" 2 10 2

_ops_service_load_state
key=$(_ops_service_sanitize_key "Test-Service-A")
state="${OPS_SERVICE_STATE[${key}_STATE]:-}"
[[ "${state}" == "NORMAL" ]] || { echo "  [FAIL] 初始探测 200 应为 NORMAL 状态, 实际: ${state}"; exit 1; }
[[ "${SERVICE_WEBHOOK_CALLS}" -eq 0 ]] || { echo "  [FAIL] 正常服务不应触发 Webhook"; exit 1; }
[[ "${RESTART_CMD_TRIGGER_COUNT}" -eq 0 ]] || { echo "  [FAIL] 正常服务不应触发自愈重启"; exit 1; }
echo "  [PASS] 正常服务探活测试通过 (状态: NORMAL, 无告警无重启)"

# 4. 单次失败防抖测试 (返回 000 错误，连续阈值为 2)
curl() {
    echo "000"
}

ops_service_health_check_one "Test-Service-A" "http://127.0.0.1:8080/health" "mock_restart_command" 2 10 2
_ops_service_load_state
state="${OPS_SERVICE_STATE[${key}_STATE]:-}"
fail_count="${OPS_SERVICE_STATE[${key}_FAIL_COUNT]:-0}"
[[ "${state}" == "SUSPECTED" ]] || { echo "  [FAIL] 首次失败应为 SUSPECTED 状态, 实际: ${state}"; exit 1; }
[[ "${fail_count}" -eq 1 ]] || { echo "  [FAIL] 首次失败计数应为 1, 实际: ${fail_count}"; exit 1; }
[[ "${SERVICE_WEBHOOK_CALLS}" -eq 0 ]] || { echo "  [FAIL] 防抖期内不应触发 Webhook"; exit 1; }
[[ "${RESTART_CMD_TRIGGER_COUNT}" -eq 0 ]] || { echo "  [FAIL] 防抖期内不应触发自愈重启"; exit 1; }
echo "  [PASS] 单次探活失败防抖测试通过 (状态: SUSPECTED, 计数: 1/2, 未触发告警与自愈)"

# 5. 连续失败达到阈值测试 (再次失败 -> 触发告警并执行自愈动作)
ops_service_health_check_one "Test-Service-A" "http://127.0.0.1:8080/health" "mock_restart_command" 2 10 2
_ops_service_load_state
state="${OPS_SERVICE_STATE[${key}_STATE]:-}"
[[ "${state}" == "COOLDOWN" ]] || { echo "  [FAIL] 连续超限应进入 COOLDOWN 状态, 实际: ${state}"; exit 1; }
[[ "${SERVICE_WEBHOOK_CALLS}" -eq 1 ]] || { echo "  [FAIL] 连续超限应触发 1 次 Webhook, 实际: ${SERVICE_WEBHOOK_CALLS}"; exit 1; }
[[ "${LAST_SERVICE_RECOVERED}" -eq 0 ]] || { echo "  [FAIL] 告警类型应为 0 (故障告警)"; exit 1; }
[[ "${RESTART_CMD_TRIGGER_COUNT}" -eq 1 ]] || { echo "  [FAIL] 应执行 1 次自愈重启命令, 实际: ${RESTART_CMD_TRIGGER_COUNT}"; exit 1; }
echo "  [PASS] 连续探测失败触发告警与自愈执行成功 (状态: COOLDOWN, 告警发送, 重启执行)"

# 6. 冷却期静默抑制测试 (处于 COOLDOWN 中再次探测失败，不应重复触发重启)
ops_service_health_check_one "Test-Service-A" "http://127.0.0.1:8080/health" "mock_restart_command" 2 10 2
[[ "${SERVICE_WEBHOOK_CALLS}" -eq 1 ]] || { echo "  [FAIL] 冷却期内不应重复发送 Webhook"; exit 1; }
[[ "${RESTART_CMD_TRIGGER_COUNT}" -eq 1 ]] || { echo "  [FAIL] 冷却期内不应重复执行自愈动作"; exit 1; }
echo "  [PASS] 冷却期静默抑制验证通过 (防止高频重启死循环)"

# 7. 服务恢复测试 (探测恢复为 200 OK -> 发送恢复通知并重置为 NORMAL)
curl() {
    echo "200"
}
ops_service_health_check_one "Test-Service-A" "http://127.0.0.1:8080/health" "mock_restart_command" 2 10 2
_ops_service_load_state
state="${OPS_SERVICE_STATE[${key}_STATE]:-}"
[[ "${state}" == "NORMAL" ]] || { echo "  [FAIL] 恢复后应为 NORMAL 状态, 实际: ${state}"; exit 1; }
[[ "${SERVICE_WEBHOOK_CALLS}" -eq 2 ]] || { echo "  [FAIL] 恢复时应触发恢复通知"; exit 1; }
[[ "${LAST_SERVICE_RECOVERED}" -eq 1 ]] || { echo "  [FAIL] 恢复通知标志应为 1, 实际: ${LAST_SERVICE_RECOVERED}"; exit 1; }
echo "  [PASS] 服务恢复正常并发送恢复通知测试通过"

# 8. 多服务配置解析测试 (ops_service_health_evaluate_all)
OPS_CONF["SERVICE_HEALTH_CHECKS"]="Srv1|http://127.0.0.1:8001/health|echo r1;Srv2|http://127.0.0.1:8002/health|echo r2"
ops_service_health_evaluate_all
_ops_service_load_state
k1=$(_ops_service_sanitize_key "Srv1")
k2=$(_ops_service_sanitize_key "Srv2")
[[ -n "${OPS_SERVICE_STATE[${k1}_STATE]:-}" ]] || { echo "  [FAIL] Srv1 状态未保存"; exit 1; }
[[ -n "${OPS_SERVICE_STATE[${k2}_STATE]:-}" ]] || { echo "  [FAIL] Srv2 状态未保存"; exit 1; }
echo "  [PASS] 多服务分号/换行分隔配置全量解析测试通过"

# 9. CLI 输出测试
ops_service_health_cli >/dev/null
echo "  [PASS] ops_service_health_cli 格式化输出正常"

# ==============================================================================
# 10. 三层注册实例健康检查、根因抑制、震荡熔断与 verify 验真测试
# ==============================================================================
export OPS_CONFIG_DIR="${TMP_DIR}/config"
export OPS_SERVICES_DIR="${TMP_DIR}/services.d"
export OPS_RUN_DIR="${TMP_DIR}/run"
export OPS_CONFIG_FILE="${TMP_DIR}/config/ops.conf"
mkdir -p "${OPS_CONFIG_DIR}" "${OPS_SERVICES_DIR}" "${OPS_RUN_DIR}"
touch "${OPS_CONFIG_FILE}"

# 构造项目 .env 与注册实例
mkdir -p "${TMP_DIR}/app"
cat > "${TMP_DIR}/app/.env" <<'EOF'
PORT=4200
BACKEND_CONTAINER_NAME=demo-api
STAGE=production
INTERNAL_HEALTH_TOKEN=demo_internal_token_987654321
EOF
ops_registry_register --id demo --dir "${TMP_DIR}/app" --env .env >/dev/null

# Mock docker 脚本 (可控运行状态与重启计数)
DOCKER_STATE_FILE="${TMP_DIR}/mock_docker.state"
echo "running" > "${DOCKER_STATE_FILE}"
DOCKER_RESTART_LOG="${TMP_DIR}/mock_docker_restarts.log"
: > "${DOCKER_RESTART_LOG}"

MOCK_DOCKER="${TMP_DIR}/mock_docker_3tier"
cat > "${MOCK_DOCKER}" <<EOF
#!/usr/bin/env bash
st=\$(cat "${DOCKER_STATE_FILE}")
if [[ "\$1" == "info" ]]; then
    exit 0
elif [[ "\$1" == "inspect" ]]; then
    if [[ "\${st}" == "running" ]]; then
        echo "true|running|healthy|false|0|0|2026-12-09T00:00:00Z"
    else
        echo "false|exited|unhealthy|true|3|137|2026-12-09T00:00:00Z"
    fi
elif [[ "\$1" == "restart" ]]; then
    echo "restart" >> "${DOCKER_RESTART_LOG}"
    exit 0
elif [[ "\$1" == "stats" ]]; then
    exit 0
fi
EOF
chmod +x "${MOCK_DOCKER}"
export OPS_DOCKER_CMD="${MOCK_DOCKER}"

# Mock curl (根据 URL 区分 /health 与 /internal/self-check)
MOCK_SC_MODE="ok"
curl() {
    local out_file="" url=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -o) out_file="$2"; shift 2 ;;
            http://*|https://*) url="$1"; shift ;;
            *) shift ;;
        esac
    done
    if [[ "${url}" == *"/internal/self-check"* ]]; then
        if [[ "${MOCK_SC_MODE}" == "ok" ]]; then
            [[ -n "${out_file}" ]] && printf '{"schemaVersion":"1.0","overallStatus":"ok","summary":{"total":2,"ok":2,"degraded":0,"error":0,"skipped":0},"checks":{"database":{"status":"ok","criticality":"critical","category":"database","message":"ok"},"scheduler":{"status":"ok","criticality":"critical","category":"scheduler","message":"ok"}}}' > "${out_file}"
            printf "200\t0.012"
        elif [[ "${MOCK_SC_MODE}" == "db_down" ]]; then
            [[ -n "${out_file}" ]] && printf '{"schemaVersion":"1.0","overallStatus":"error","summary":{"total":2,"ok":0,"degraded":0,"error":2,"skipped":0},"checks":{"database":{"status":"error","criticality":"critical","category":"database","message":"conn refused"},"scheduler":{"status":"error","criticality":"critical","category":"scheduler","message":"db unavailable"}}}' > "${out_file}"
            printf "503\t0.025"
        elif [[ "${MOCK_SC_MODE}" == "degraded" ]]; then
            [[ -n "${out_file}" ]] && printf '{"schemaVersion":"1.0","overallStatus":"degraded","summary":{"total":2,"ok":1,"degraded":1,"error":0,"skipped":0},"checks":{"database":{"status":"ok","criticality":"critical","category":"database","message":"ok"},"coingecko":{"status":"degraded","criticality":"non_critical","category":"external_api","message":"429 rate limit"}}}' > "${out_file}"
            printf "200\t0.030"
        fi
    else
        [[ -n "${out_file}" ]] && printf '{"status":"ok"}' > "${out_file}"
        printf "200\t0.005"
    fi
}

# 10.1 全部正常场景
SERVICE_WEBHOOK_CALLS=0
OPS_CONF["SERVICE_HEALTH_CHECKS"]=""
OPS_CONF["SELF_CHECK_INTERVAL_SEC"]="1"
ops_service_health_evaluate_all 1
[[ "$(ops_service_health_get_overall_status)" == "NORMAL" ]] || {
    echo "  [FAIL] 全正常三层巡检状态应为 NORMAL, 实际: $(ops_service_health_get_overall_status)"; exit 1
}
echo "  [PASS] 三层全正常巡检测试通过 (NORMAL)"

# 10.2 根因抑制测试 (database error 应抑制 scheduler 告警，仅发 database 告警)
MOCK_SC_MODE="db_down"
OPS_CONF["SELF_CHECK_ERROR_PENDING"]="1"
SERVICE_WEBHOOK_CALLS=0
ops_service_health_evaluate_all 1
[[ "${SERVICE_WEBHOOK_CALLS}" -eq 1 ]] || {
    echo "  [FAIL] database error 时应抑制 scheduler，仅发送 1 次告警, 实际: ${SERVICE_WEBHOOK_CALLS}"; exit 1
}
echo "  [PASS] 根因抑制 (database error -> 抑制 scheduler) 测试通过"

# 10.3 维护静默测试 (silence 期间不触发告警与重启)
MOCK_SC_MODE="ok"
ops_service_silence demo 120 >/dev/null
echo "exited" > "${DOCKER_STATE_FILE}"
OPS_CONF["CONTAINER_UNHEALTHY_PENDING"]="1"
SERVICE_WEBHOOK_CALLS=0
ops_service_health_evaluate_all 1
[[ "${SERVICE_WEBHOOK_CALLS}" -eq 0 ]] || {
    echo "  [FAIL] 维护静默期不应触发告警, 实际: ${SERVICE_WEBHOOK_CALLS}"; exit 1
}
[[ $(wc -l < "${DOCKER_RESTART_LOG}") -eq 0 ]] || {
    echo "  [FAIL] 维护静默期不应触发自动重启"; exit 1
}
ops_service_silence demo off >/dev/null
echo "  [PASS] 维护静默 (silence) 屏蔽告警与重启测试通过"

# 10.4 容器故障防震荡熔断测试 (FLAP_MAX_RESTARTS=2)
OPS_CONF["AUTO_RESTART_MAX_ATTEMPTS"]="5"
OPS_CONF["AUTO_RESTART_BACKOFF_SEC"]="0"
OPS_CONF["FLAP_MAX_RESTARTS"]="2"
OPS_CONF["FLAP_WINDOW_SEC"]="900"
OPS_CONF["FLAP_COOLDOWN_SEC"]="600"
ops_service_health_evaluate_all 1
sleep 1
ops_service_health_evaluate_all 1
sleep 1
ops_service_health_evaluate_all 1
_ops_service_load_state
flap_until="${OPS_SERVICE_STATE[INST_demo_FLAP_UNTIL]:-0}"
[[ "${flap_until}" -gt 0 ]] || { echo "  [FAIL] 未触发震荡熔断 FLAP_UNTIL"; exit 1; }
echo "  [PASS] 防震荡熔断 (Flapping Circuit Breaker) 测试通过"

# 10.5 verify 验真测试 (ok 与 degraded 放行)
echo "running" > "${DOCKER_STATE_FILE}"
MOCK_SC_MODE="ok"
ops_service_verify demo --skip-preflight --no-alert --mode full >/dev/null
MOCK_SC_MODE="degraded"
OPS_CONF["STARTUP_ALLOW_DEGRADED"]="true"
ops_service_verify demo --skip-preflight --no-alert --mode full >/dev/null
echo "  [PASS] ops health verify (ok & degraded 放行) 测试通过"

# 10.6 三层 CLI 大盘输出验证
cli_out=$(ops_service_health_cli status)
echo "${cli_out}" | grep -q "demo" && echo "${cli_out}" | grep -q "DEGRADED" || {
    echo "  [FAIL] 三层大盘输出缺少关键字段: ${cli_out}"; exit 1
}
echo "  [PASS] 三层服务健康大盘渲染测试通过"

# 10.7 审计回归测试: 数据库默认端口、401 立即失败、注销清理幽灵告警
[[ "$(_ops_service_extract_db_host_port "postgresql://u:p@127.0.0.1/mydb")" == "127.0.0.1:5432" ]] || {
    echo "  [FAIL] postgresql 默认端口 5432 解析错误"; exit 1
}
[[ "$(_ops_service_extract_db_host_port "redis://127.0.0.1/0")" == "127.0.0.1:6379" ]] || {
    echo "  [FAIL] redis 默认端口 6379 解析错误"; exit 1
}

# HTTP 401 应立即失败不睡 20s
MOCK_SC_MODE="auth_fail"
curl() {
    local out_file="" url=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -o) out_file="$2"; shift 2 ;;
            http://*|https://*) url="$1"; shift ;;
            *) shift ;;
        esac
    done
    if [[ "${url}" == *"/internal/self-check"* ]]; then
        [[ -n "${out_file}" ]] && printf '{"error":"unauthorized"}' > "${out_file}"
        printf "401\t0.004"
    else
        [[ -n "${out_file}" ]] && printf '{"status":"ok"}' > "${out_file}"
        printf "200\t0.004"
    fi
}
t0=$(date +%s)
OPS_CONF["STARTUP_SELF_CHECK_RETRIES"]="3"
OPS_CONF["STARTUP_RETRY_INTERVAL_SEC"]="10"
if ops_service_verify demo --skip-preflight --no-alert --mode full >/dev/null 2>&1; then
    echo "  [FAIL] HTTP 401 verify 应失败"; exit 1
fi
t1=$(date +%s)
[[ $(( t1 - t0 )) -lt 3 ]] || { echo "  [FAIL] HTTP 401 不应等待重试睡眠"; exit 1; }

# 注销存在 FIRING 告警的实例后，overall status 应清除幽灵告警
OPS_SERVICE_STATE["SERVICE_HEALTH_CHECKS"]=""
OPS_CONF["SERVICE_HEALTH_CHECKS"]=""
ops_registry_unregister demo >/dev/null
# 同时清理旧版测试留下的 COOLDOWN/SUSPECTED 之外，确保 R_INST_demo_* 已被清除
_ops_service_load_state
for sk in "${!OPS_SERVICE_STATE[@]}"; do
    if [[ "${sk}" == *INST_demo* ]]; then
        echo "  [FAIL] unregister 后仍残留状态键: ${sk}"; exit 1
    fi
done

# 10.8 审计回归测试: 多轮 PENDING 防抖、FIRING 冷却不刷屏、恢复通知与前缀隔离
curl() {
    local out_file="" url=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -o) out_file="$2"; shift 2 ;;
            http://*|https://*) url="$1"; shift ;;
            *) shift ;;
        esac
    done
    if [[ "${url}" == *"/internal/self-check"* ]]; then
        if [[ "${MOCK_SC_MODE}" == "ok" ]]; then
            [[ -n "${out_file}" ]] && printf '{"schemaVersion":"1.0","overallStatus":"ok","summary":{"total":1,"ok":1,"degraded":0,"error":0,"skipped":0},"checks":{"database":{"status":"ok","criticality":"critical","category":"database","message":"ok"}}}' > "${out_file}"
            printf "200\t0.010"
        else
            [[ -n "${out_file}" ]] && printf '{"schemaVersion":"1.0","overallStatus":"error","summary":{"total":1,"ok":0,"degraded":0,"error":1,"skipped":0},"checks":{"database":{"status":"error","criticality":"critical","category":"database","message":"down"}}}' > "${out_file}"
            printf "503\t0.010"
        fi
    else
        [[ -n "${out_file}" ]] && printf '{"status":"ok"}' > "${out_file}"
        printf "200\t0.005"
    fi
}

echo "running" > "${DOCKER_STATE_FILE}"
ops_registry_register --id api --container api-c1 --port 4301 >/dev/null
ops_registry_register --id api_v2 --container api-c2 --port 4302 >/dev/null
cat > "${TMP_DIR}/app2.env" <<'EOF'
PORT=4301
CONTAINER_NAME=api-c1
INTERNAL_HEALTH_TOKEN=tok_api_1_real_value
EOF
ops_registry_register --id api --container api-c1 --port 4301 --env "${TMP_DIR}/app2.env" >/dev/null

OPS_CONF["SELF_CHECK_ERROR_PENDING"]="2"
OPS_CONF["RESOLVE_STABLE_COUNT"]="2"
OPS_CONF["ALERT_REPEAT_BACKOFF_SEC"]="600,1800"
OPS_CONF["SEND_RESOLVED_ALERTS"]="true"

# 第 1 次 error -> PENDING (不应触发告警)
MOCK_SC_MODE="db_down"
SERVICE_WEBHOOK_CALLS=0
ops_service_health_evaluate_all 1
[[ "${SERVICE_WEBHOOK_CALLS}" -eq 0 ]] || {
    echo "  [FAIL] PENDING=2 时第 1 次 error 不应立即告警, 实际: ${SERVICE_WEBHOOK_CALLS}"; exit 1
}
_ops_service_load_state
[[ "${OPS_SERVICE_STATE[R_INST_api_sc_database_STATE]:-}" == "PENDING" ]] || {
    echo "  [FAIL] 状态应保持为 PENDING, 实际: ${OPS_SERVICE_STATE[R_INST_api_sc_database_STATE]:-}"; exit 1
}

# 第 2 次 error -> FIRING (触发 1 次告警)
ops_service_health_evaluate_all 1
[[ "${SERVICE_WEBHOOK_CALLS}" -eq 1 ]] || {
    echo "  [FAIL] PENDING=2 时第 2 次 error 应触发 1 次告警, 实际: ${SERVICE_WEBHOOK_CALLS}"; exit 1
}
_ops_service_load_state
[[ "${OPS_SERVICE_STATE[R_INST_api_sc_database_STATE]:-}" == "FIRING" ]] || {
    echo "  [FAIL] 状态应推进至 FIRING, 实际: ${OPS_SERVICE_STATE[R_INST_api_sc_database_STATE]:-}"; exit 1
}

# 第 3 次 error -> 冷却期内抑制不重复告警
ops_service_health_evaluate_all 1
[[ "${SERVICE_WEBHOOK_CALLS}" -eq 1 ]] || {
    echo "  [FAIL] FIRING 冷却期内不应重复触发告警, 实际: ${SERVICE_WEBHOOK_CALLS}"; exit 1
}

# 注销前缀更长的 api_v2 不得误删 api 的状态，且 api_v2 状态必须清除
ops_registry_unregister api_v2 >/dev/null
ops_service_health_evaluate_all 1
_ops_service_load_state
[[ "${OPS_SERVICE_STATE[R_INST_api_sc_database_STATE]:-}" == "FIRING" ]] || {
    echo "  [FAIL] 注销 api_v2 不应破坏 api 的 FIRING 状态"; exit 1
}

# 连续 2 次恢复正常 -> 触发 RESOLVED 通知并回到 OK
MOCK_SC_MODE="ok"
ops_service_health_evaluate_all 1
[[ "${SERVICE_WEBHOOK_CALLS}" -eq 1 ]] || {
    echo "  [FAIL] RESOLVE_STABLE_COUNT=2 第 1 次恢复不应立即发恢复通知"; exit 1
}
ops_service_health_evaluate_all 1
[[ "${SERVICE_WEBHOOK_CALLS}" -eq 2 && "${LAST_SERVICE_RECOVERED}" -eq 1 ]] || {
    echo "  [FAIL] 连续 2 次正常后应发送恢复通知 (calls=${SERVICE_WEBHOOK_CALLS}, rec=${LAST_SERVICE_RECOVERED})"; exit 1
}
ops_registry_unregister api >/dev/null
echo "  [PASS] 审计回归测试 (PENDING防抖/FIRING冷却/RESOLVED恢复/前缀隔离/注销清理) 全部通过"

# 10.9 容器内存预警、WARN 级别对齐与销毁清理测试
OPS_CONF["ALERT_CONTAINER_MEM_THRESHOLD"]="80"
MOCK_MEM_MODE="high"
MOCK_DOCKER_CMEM="${TMP_DIR}/mock_docker_cmem"
cat > "${MOCK_DOCKER_CMEM}" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == "info" ]]; then
    exit 0
elif [[ "$1" == "stats" ]]; then
    if [[ "${MOCK_MEM_MODE:-}" == "high" ]]; then
        printf "api-mem\t88.5%%\t885MiB / 1GiB\n"
    elif [[ "${MOCK_MEM_MODE:-}" == "low" ]]; then
        printf "api-mem\t42.0%%\t420MiB / 1GiB\n"
    fi
    exit 0
fi
EOF
chmod +x "${MOCK_DOCKER_CMEM}"
OPS_DOCKER_CMD="${MOCK_DOCKER_CMEM}"
export MOCK_MEM_MODE

SERVICE_WEBHOOK_CALLS=0
ops_service_health_evaluate_all 1
[[ "${SERVICE_WEBHOOK_CALLS}" -eq 1 ]] || { echo "  [FAIL] 容器高内存应触发 1 次预警"; exit 1; }
[[ "$(ops_service_health_get_overall_status)" == "WARN" ]] || {
    echo "  [FAIL] 容器内存预警 overall status 应为 WARN, 实际: $(ops_service_health_get_overall_status)"; exit 1
}

MOCK_MEM_MODE="low"
ops_service_health_evaluate_all 1
[[ "${SERVICE_WEBHOOK_CALLS}" -eq 2 && "${LAST_SERVICE_RECOVERED}" -eq 1 ]] || {
    echo "  [FAIL] 容器内存回落应发送恢复通知"; exit 1
}
[[ "$(ops_service_health_get_overall_status)" == "NORMAL" ]] || {
    echo "  [FAIL] 容器内存恢复后 overall status 应为 NORMAL"; exit 1
}

MOCK_MEM_MODE="high"
ops_service_health_evaluate_all 1
MOCK_MEM_MODE="empty"
ops_service_health_evaluate_all 1
_ops_service_load_state
for sk in "${!OPS_SERVICE_STATE[@]}"; do
    if [[ "${sk}" == CMEM_apimem* ]]; then
        echo "  [FAIL] 容器消失后应清理 CMEM 残留键: ${sk}"; exit 1
    fi
done
echo "  [PASS] 容器内存预警 (WARN 对齐/恢复通知/销毁清理) 测试通过"

# 10.10 Compose 无 .env 兼容与孤儿容器发现测试
mkdir -p "${TMP_DIR}/proj_noenv"
touch "${TMP_DIR}/proj_noenv/docker-compose.yml"
ops_registry_register --id noenv --dir "${TMP_DIR}/proj_noenv" --container noenv-c --port 4399 >/dev/null

COMPOSE_ARGS_LOG="${TMP_DIR}/compose_args.log"
: > "${COMPOSE_ARGS_LOG}"
MOCK_DOCKER_COMP="${TMP_DIR}/mock_docker_comp"
cat > "${MOCK_DOCKER_COMP}" <<EOF
#!/usr/bin/env bash
if [[ "\$1" == "info" ]]; then
    exit 0
elif [[ "\$1" == "compose" && "\$2" == "version" ]]; then
    exit 0
elif [[ "\$1" == "compose" ]]; then
    echo "\$*" >> "${COMPOSE_ARGS_LOG}"
    exit 0
elif [[ "\$1" == "inspect" ]]; then
    echo "false|exited|none|false|0|1|2026-12-09T00:00:00Z"
elif [[ "\$1" == "ps" ]]; then
    printf "orphan-svc\tUp 5 minutes\n"
fi
EOF
chmod +x "${MOCK_DOCKER_COMP}"
OPS_DOCKER_CMD="${MOCK_DOCKER_COMP}"
OPS_CONF["CONTAINER_UNHEALTHY_PENDING"]="1"
OPS_CONF["AUTO_RESTART_BACKOFF_SEC"]="0"
OPS_CONF["DOCKER_SERVICE_LABEL"]="app=demo"
OPS_CONF["ORPHAN_CONTAINER_ALERT"]="true"

ops_service_health_evaluate_all 1
grep -q "up -d --no-deps backend" "${COMPOSE_ARGS_LOG}" || {
    echo "  [FAIL] Compose 无 .env 重启未正确触发"; exit 1
}
if grep -q -- "--env-file" "${COMPOSE_ARGS_LOG}"; then
    echo "  [FAIL] 无 .env 时不应传入 --env-file 参数: $(cat "${COMPOSE_ARGS_LOG}")"; exit 1
fi

ops_service_health_evaluate_all 1
_ops_service_load_state
[[ "${OPS_SERVICE_STATE[R_HOST_orphan_containers_STATE]:-}" == "FIRING" ]] || {
    echo "  [FAIL] 孤儿容器告警应触发 FIRING, 实际: ${OPS_SERVICE_STATE[R_HOST_orphan_containers_STATE]:-}"; exit 1
}
ops_registry_unregister noenv >/dev/null
echo "  [PASS] Compose 无 .env 兼容与孤儿容器发现测试通过"

echo "=== [TEST] lib/service_health.sh 所有测试通过! ==="
