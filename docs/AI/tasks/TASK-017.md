# TASK-017: docker/health CLI 升级、verify 发布验真与远程代理

## 1. 任务背景与目标
升级 `ops docker` 与 `ops health` 用户界面，新增 `ops health verify` 上线验真、静默与日志子命令，并补齐多节点远程透传支持。

## 2. 交付与功能清单
1. **`lib/docker.sh`**：在 `ops docker` 看板新增容器 `HEALTH`、`RST`（含 OOM 标记）与已注册服务 `API/SC` 联动状态列。
2. **`lib/service_health.sh`**：
   - 升级 `ops_service_health_render_overview` 为三层综合大盘。
   - 实现 `ops_service_verify`（前置 Docker/磁盘/本机数据库端口检查 + `/health` 轮询 + `/internal/self-check?mode=full` 多轮验真与降级放行）。
   - 实现 `ops_service_logs` 与 `ops_service_health_cli` 子命令路由。
3. **`ops.sh` 与 `lib/node_mgr.sh`**：注册 `ops health` 帮助、子命令分发及 `ops_node_health` 远程代理。

## 3. 验收标准
- [x] `ops docker` 与 `ops health` 支持本地与远程 `ops use <node>` 上下文无缝切换。
- [x] `ops health verify` 支持 `ok` 与 `degraded` 放行策略并通过自动化验证。
