#!/usr/bin/env bash
# ==============================================================================
# tests/test_self_check.sh: TASK-014 lib/self_check.sh 单元测试
# 覆盖纯 AWK JSON 解析、安全 .env 解析、脱敏清洗、/health 与 /internal/self-check 探针
# ==============================================================================
set -euo pipefail

TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BASE_DIR="$(cd "${TEST_DIR}/.." && pwd)"

TMP_DIR="/tmp/ops_test_sc_$$"
mkdir -p "${TMP_DIR}"

cleanup() {
    rm -rf "${TMP_DIR}"
}
trap cleanup EXIT

echo "=== [TEST] 开始测试 lib/self_check.sh ==="

bash -n "${BASE_DIR}/lib/self_check.sh"
echo "  [PASS] lib/self_check.sh bash -n 语法检查通过"

export OPS_BASE_DIR="${BASE_DIR}"
# shellcheck source=../lib/self_check.sh
source "${BASE_DIR}/lib/self_check.sh"

# 1. 值有效性校验与脱敏测试
ops_sc_is_real_value "real-token-123456" || { echo "  [FAIL] 合法值被误判"; exit 1; }
if ops_sc_is_real_value "GENERATE_32_BYTE_SECRET" 2>/dev/null; then
    echo "  [FAIL] 占位符未被拦截"; exit 1
fi
if ops_sc_is_real_value "REPLACE_WITH_TOKEN" 2>/dev/null; then
    echo "  [FAIL] REPLACE_WITH_TOKEN 未被拦截"; exit 1
fi
sanitized=$(ops_sc_sanitize_text "Auth failed Bearer abcdef123456 on https://user:secret@example.com/api?token=xyz999")
if [[ "${sanitized}" == *"abcdef123456"* || "${sanitized}" == *"user:secret"* || "${sanitized}" == *"xyz999"* ]]; then
    echo "  [FAIL] 文本脱敏未生效: ${sanitized}"; exit 1
fi
echo "  [PASS] 值有效性校验与敏感文本脱敏测试通过"

# 2. 安全 .env 解析测试 (含命令注入防御)
cat > "${TMP_DIR}/.env" <<'EOF'
# comment
export PORT="4005"
STAGE='staging'
CONTAINER_NAME=my-backend-stag # inline comment
INTERNAL_HEALTH_TOKEN="tok_super_secret_999"
EVIL_VAR="$(touch /tmp/ops_sc_pwned)"
EOF

p_port=$(ops_sc_parse_dotenv_get "${TMP_DIR}/.env" "PORT" "4000")
p_stage=$(ops_sc_parse_dotenv_get "${TMP_DIR}/.env" "STAGE" "prod")
p_cname=$(ops_sc_parse_dotenv_get "${TMP_DIR}/.env" "CONTAINER_NAME" "")
p_evil=$(ops_sc_parse_dotenv_get "${TMP_DIR}/.env" "EVIL_VAR" "")
[[ "${p_port}" == "4005" && "${p_stage}" == "staging" && "${p_cname}" == "my-backend-stag" ]] || {
    echo "  [FAIL] .env 解析结果不匹配: port=${p_port}, stage=${p_stage}, cname=${p_cname}"; exit 1
}
[[ ! -f "/tmp/ops_sc_pwned" ]] || { echo "  [FAIL] .env 解析存在命令注入漏洞"; rm -f /tmp/ops_sc_pwned; exit 1; }
[[ "${p_evil}" == '$(touch /tmp/ops_sc_pwned)' ]] || { echo "  [FAIL] EVIL_VAR 应作为字面量返回"; exit 1; }
echo "  [PASS] 安全 .env 解析与防注入测试通过"

# 3. 纯 AWK JSON 解析测试 (含有效 JSON 与非法 JSON)
sample_json='{
  "schemaVersion": "1.0",
  "overallStatus": "degraded",
  "mode": "fast",
  "service": { "name": "portal-api", "uptimeSec": 1200 },
  "summary": { "total": 3, "ok": 1, "degraded": 1, "error": 0, "skipped": 1 },
  "checks": {
    "database": {
      "name": "database",
      "category": "database",
      "criticality": "critical",
      "status": "ok",
      "latencyMs": 4,
      "cached": false,
      "message": "Database \"primary\" healthy"
    },
    "coingecko": {
      "name": "coingecko",
      "category": "external_api",
      "criticality": "non_critical",
      "status": "degraded",
      "latencyMs": 320,
      "cached": true,
      "message": "Rate limited 429",
      "details": { "host": "api.coingecko.com", "message": "inner detail" }
    }
  }
}'
parsed_out=$(ops_sc_parse_json "${sample_json}")
echo "${parsed_out}" | grep -q $'overallStatus\tdegraded' || { echo "  [FAIL] overallStatus 解析失败"; exit 1; }
echo "${parsed_out}" | grep -q $'checks.database.criticality\tcritical' || { echo "  [FAIL] database criticality 解析失败"; exit 1; }
echo "${parsed_out}" | grep -q $'checks.coingecko.status\tdegraded' || { echo "  [FAIL] coingecko status 解析失败"; exit 1; }
echo "${parsed_out}" | grep -q $'__VALID_JSON__\t1' || { echo "  [FAIL] __VALID_JSON__ 标记缺失"; exit 1; }

if ops_sc_parse_json "{invalid json" >/dev/null 2>&1; then
    echo "  [FAIL] 非法 JSON 未被拒绝"; exit 1
fi
echo "  [PASS] 纯 AWK JSON 解析器与语法校验测试通过"

# 4. /health 与 /internal/self-check 探针 Mock 测试
MOCK_BODY_FILE="${TMP_DIR}/resp.json"
MOCK_CODE="200"

curl() {
    local out_file=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -o) out_file="$2"; shift 2 ;;
            *) shift ;;
        esac
    done
    if [[ -n "${out_file}" && -f "${MOCK_BODY_FILE}" ]]; then
        cp -f "${MOCK_BODY_FILE}" "${out_file}"
    fi
    printf "%s\t0.015" "${MOCK_CODE}"
}

printf '{"status":"ok"}' > "${MOCK_BODY_FILE}"
MOCK_CODE="200"
h_res=$(ops_sc_probe_health "http://127.0.0.1:4000/health" 3)
[[ "${h_res}" == "1|15|200|ok" ]] || { echo "  [FAIL] /health 200 解析失败: ${h_res}"; exit 1; }

printf '{"healthy":false}' > "${MOCK_BODY_FILE}"
MOCK_CODE="200"
if ops_sc_probe_health "http://127.0.0.1:4000/health" 3 >/dev/null; then
    echo "  [FAIL] healthy:false 应判失败"; exit 1
fi
echo "  [PASS] /health 轻量探活协议解析测试通过"

# /internal/self-check: 200 + degraded
printf '%s' "${sample_json}" > "${MOCK_BODY_FILE}"
MOCK_CODE="200"
ops_sc_probe_self_check "http://127.0.0.1:4000/internal/self-check" "valid_secret_token" "full" 3
[[ "${OPS_SC_RESULT[overall_status]}" == "degraded" ]] || { echo "  [FAIL] self-check overall_status 应为 degraded"; exit 1; }
[[ "${OPS_SC_CHECK_STATUS[coingecko]}" == "degraded" ]] || { echo "  [FAIL] coingecko 状态应为 degraded"; exit 1; }
[[ "${#OPS_SC_CHECK_NAMES[@]}" -eq 2 ]] || { echo "  [FAIL] 嵌套 details 不应产生幽灵检查项, 实际数量: ${#OPS_SC_CHECK_NAMES[@]}"; exit 1; }

# /internal/self-check: 401
MOCK_CODE="401"
if ops_sc_probe_self_check "http://127.0.0.1:4000/internal/self-check" "bad_token" "fast" 3; then
    echo "  [FAIL] HTTP 401 应返回失败"; exit 1
fi
echo "${OPS_SC_RESULT[message]}" | grep -q "401" || { echo "  [FAIL] HTTP 401 错误消息异常"; exit 1; }

# /internal/self-check: 403
MOCK_CODE="403"
if ops_sc_probe_self_check "http://127.0.0.1:4000/internal/self-check" "valid_token" "fast" 3; then
    echo "  [FAIL] HTTP 403 应返回失败"; exit 1
fi
echo "${OPS_SC_RESULT[message]}" | grep -q "403" || { echo "  [FAIL] HTTP 403 错误消息异常"; exit 1; }

# /internal/self-check: 503 + error
cat > "${MOCK_BODY_FILE}" <<'EOF'
{"schemaVersion":"1.0","overallStatus":"error","checks":{"database":{"status":"error","criticality":"critical","category":"database","message":"ECONNREFUSED"}}}
EOF
MOCK_CODE="503"
ops_sc_probe_self_check "http://127.0.0.1:4000/internal/self-check" "valid_token" "fast" 3
[[ "${OPS_SC_RESULT[overall_status]}" == "error" && "${OPS_SC_CHECK_STATUS[database]}" == "error" ]] || {
    echo "  [FAIL] HTTP 503 error 解析失败"; exit 1
}
echo "  [PASS] /internal/self-check 200/401/403/503 全语义解析测试通过"

echo "=== [TEST] lib/self_check.sh 所有测试通过! ==="
