# TASK-016: 三层健康巡检、根因抑制与防震荡熔断自愈引擎

## 1. 任务背景与目标
升级 `lib/service_health.sh` 与 `lib/webhook.sh`，完整实现三层健康检查状态机、根因抑制、阶梯退避冷却、防震荡熔断与维护静默，同时保持对旧版 `SERVICE_HEALTH_CHECKS` 的向后兼容。

## 2. 交付与功能清单
1. **`lib/service_health.sh`**：
   - 三层巡检流水线：Docker Daemon & Container Inspect → `/health` → `/internal/self-check?mode=fast`。
   - 统一规则状态机 `_ops_service_eval_rule`（`OK` → `PENDING` → `FIRING` → `OK`，分级退避冷却、升级破冷却、稳定恢复确认）。
   - 根因抑制（Docker 挂断 / 容器挂断 / `database` error → 抑制 `scheduler`）。
   - 安全自愈与防震荡熔断 `_ops_service_attempt_auto_restart`（移除高风险 `eval`，支持 `compose` 与 `docker restart` 退避及 `FLAP_MAX_RESTARTS` 熔断）。
   - 维护静默 `ops_service_silence` 与孤儿容器检测。
2. **`lib/webhook.sh`**：
   - 升级 `ops_webhook_broadcast_service` 支持 `severity` 区分（`CRITICAL` / `WARNING` / `INFO`）及 JSON 转义保护。

## 3. 验收标准
- [x] 兼容旧版 `SERVICE_HEALTH_CHECKS` 测试用例 100% PASS。
- [x] 三层巡检、根因抑制、静默窗口、防震荡熔断测试全部 PASS。
