# TASK-014: 统一自检 API 规范与纯 AWK 解析引擎

## 1. 任务背景与目标
参考 `ops/guardian/API_SPEC.md`，在保持 Ops-Monitor 零外部运行时依赖（无 Python/jq）的前提下，建立统一的后端存活与深度自检 API 规范文档及协议解析引擎。

## 2. 交付与功能清单
1. **`docs/API_SPEC.md`**：定义 `GET /health` 与 `GET /internal/self-check`（v1.0）标准契约与 Ops-Monitor 接入规范。
2. **`lib/self_check.sh`**：
   - 纯 AWK JSON 状态机解析器 `ops_sc_parse_json`（支持 `schemaVersion`、`overallStatus`、`summary`、`checks.*`）。
   - 安全 `.env` 解析器 `ops_sc_parse_dotenv_get`（禁止 `eval`/`source`）。
   - 敏感文本与凭据脱敏 `ops_sc_sanitize_text`、`ops_sc_mask_secret`。
   - Layer 1 `ops_sc_docker_inspect`、Layer 2 `ops_sc_probe_health`、Layer 3 `ops_sc_probe_self_check`。
3. **单元测试 `tests/test_self_check.sh`**：验证 JSON 解析、`.env` 防注入、脱敏与 `200/401/403/503` 协议语义。

## 3. 验收标准
- [x] `lib/self_check.sh` 零 Python/jq 依赖且通过 `bash -n` 校验。
- [x] `tests/test_self_check.sh` 全部用例 PASS。
