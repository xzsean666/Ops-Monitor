# Ops-Monitor AI 会话状态记录 (SESSION_STATE)

## 1. 当前基本信息
- **当前 Goal**: 完成 Ops-Monitor 原生 POSIX/Bash 轻量级监控与运维套件全套核心代码、打包工具链、多节点管理、Docker 容器实时资源监控、统一三层服务健康自检与全面文档体系。
- **当前 Task**: [TASK-018](tasks/TASK-018.md) - 自动化测试、打包兼容与文档收尾（含后续加固提交 `4fb02fd`、`f4cb7c9` 及全量文档同步更新）
- **当前状态**: `DONE` (全量 18 个任务全部交付，15 个测试套件通过率 100%)

---

## 2. 已完成里程碑与核心能力
1. **TASK-001 ~ TASK-011: 核心监控引擎、TUI、Daemon、打包与测试体系**:
   - 完成公共基础库（[lib/common.sh](file:///ssd0/git/Ops-Monitor/lib/common.sh)）、配置管理（[lib/config_mgr.sh](file:///ssd0/git/Ops-Monitor/lib/config_mgr.sh)）、procfs 指标采集（[lib/collector.sh](file:///ssd0/git/Ops-Monitor/lib/collector.sh)）、TSV 存储与 Gzip 归档（[lib/storage.sh](file:///ssd0/git/Ops-Monitor/lib/storage.sh)）、四通道 Webhook（[lib/webhook.sh](file:///ssd0/git/Ops-Monitor/lib/webhook.sh)）、告警状态机（[lib/alert.sh](file:///ssd0/git/Ops-Monitor/lib/alert.sh)）、字符图表渲染（[lib/render.sh](file:///ssd0/git/Ops-Monitor/lib/render.sh)）、统一入口（[ops.sh](file:///ssd0/git/Ops-Monitor/ops.sh)）。
   - 完成 Systemd/Cron/SSH 探针（[systemd/ops-daemon.service](file:///ssd0/git/Ops-Monitor/systemd/ops-daemon.service)、[systemd/ops-prompt.sh](file:///ssd0/git/Ops-Monitor/systemd/ops-prompt.sh)）及 Debian `.deb` 打包与一键安装/卸载工具链（[build-deb.sh](file:///ssd0/git/Ops-Monitor/build-deb.sh)、[install.sh](file:///ssd0/git/Ops-Monitor/install.sh)、[uninstall.sh](file:///ssd0/git/Ops-Monitor/uninstall.sh)、`debian/*`）。
2. **多节点 SSH 管理与开发软链接 (`lib/node_mgr.sh`, `link.sh`)**:
   - 实现去中心化多服务器节点注册、`~/.ssh/config` 导入、`ops switch` 交互式切换中心、`ops use` 全局上下文路由、`ops node deploy/update` 远程部署与批量热升级。
   - 新增 [link.sh](file:///ssd0/git/Ops-Monitor/link.sh) 支持本地开发软链接热生效。
3. **TASK-012: 告警中心统一 CLI (`ops alert`) 与网络流量告警**:
   - 新增网络入站/出站流量阈值告警（`ALERT_NET_RX_THRESHOLD_MB` / `ALERT_NET_TX_THRESHOLD_MB` / `ALERT_NET_CONSECUTIVE`）。
   - 实现 `ops alert` 综合状态卡片、极简阈值修改、守护进程启停控制与 Webhook 一键配置。
4. **TASK-013: Docker 容器实时资源监控 (`ops docker`)**:
   - 实现 [lib/docker.sh](file:///ssd0/git/Ops-Monitor/lib/docker.sh)，支持容器实时资源快照、Live 原位刷新（`-w`）、未安装/无权限友好诊断以及 `ops node docker` 远程代理。
5. **TASK-014 ~ TASK-018: Docker 后端服务三层健康检查、自愈与 API 规范统一**:
   - 新增统一自检协议规范文档 [docs/API_SPEC.md](file:///ssd0/git/Ops-Monitor/docs/API_SPEC.md)（对齐 `GET /health` 与 `GET /internal/self-check` v1.0 契约）。
   - 实现纯 AWK 零依赖协议解析引擎 [lib/self_check.sh](file:///ssd0/git/Ops-Monitor/lib/self_check.sh)（JSON 状态机解析、安全 `.env` 解析、凭据脱敏、`curl -K -` 传参防泄露、三层探针封装）。
   - 实现服务实例注册中心 [lib/service_registry.sh](file:///ssd0/git/Ops-Monitor/lib/service_registry.sh)（支持 `--dir`/`--env` 自动提取、端口/容器冲突校验、`0600` 隔离与零明文密钥落盘），并扩展 [lib/config_mgr.sh](file:///ssd0/git/Ops-Monitor/lib/config_mgr.sh)（44 个白名单键）与 [config/ops.conf.default](file:///ssd0/git/Ops-Monitor/config/ops.conf.default)。
   - 升级三层健康探测与自愈引擎 [lib/service_health.sh](file:///ssd0/git/Ops-Monitor/lib/service_health.sh) 及多通道适配器 [lib/webhook.sh](file:///ssd0/git/Ops-Monitor/lib/webhook.sh)（根因抑制、分级退避冷却、防震荡熔断、`verify` 发布验真、`silence` 维护静默、容器内存阈值防 OOM 预警 `ALERT_CONTAINER_MEM_THRESHOLD` 及旧版 `SERVICE_HEALTH_CHECKS` 向后兼容）。
   - 升级 [lib/docker.sh](file:///ssd0/git/Ops-Monitor/lib/docker.sh)、[ops.sh](file:///ssd0/git/Ops-Monitor/ops.sh) 与 [lib/node_mgr.sh](file:///ssd0/git/Ops-Monitor/lib/node_mgr.sh)，支持容器 `HEALTH`/`RST`/`API/SC` 联动展示与远程 `ops node health` 透传。
6. **后续加固与全面优化、文档同步 (`4fb02fd`, `f4cb7c9` 及本次优化)**:
   - `lib/common.sh` 新增可重入状态锁（`fd 201`）并与数据锁（`fd 200`）分离，采用复合块隔离 `exec` 的 stderr 重定向。
   - `lib/collector.sh` 过滤 Docker/veth 虚拟网卡流量避免重复计算；`lib/config_mgr.sh` 强化路径型 URL 脱敏并加宽 `ops config list` 键列宽度（`%-32s`）；`lib/webhook.sh` 确保缓存目录自动创建。
   - `lib/service_health.sh` 修复 `_ops_service_attempt_auto_restart` 及循环体内 `local IFS=','` 作用域泄漏（解决第 2 次起 `docker compose` / `sudo -n docker` 命令分词异常）、修复 Compose 无 `.env` 时传入空 `--env-file` 参数的边界缺陷；统一容器内存 `CMEM_*` 预警级别为 `WARNING`/`WARN` 并自动清理已销毁容器残留键；彻底移除旧版 `SERVICE_HEALTH_CHECKS` 中的 `eval` 并抽取共享重启助手；新增 `ops_get_combined_overall_status` 联合评估主机与服务健康状态。
   - `lib/render.sh`（`ops status`）、`ops.sh`（`ops` 实时看板）与 `lib/alert.sh`（`ops alert`）全面联动三层服务健康缓存与容器内存阈值（新增 `ops alert cmem` 快捷设置）。
   - `build-deb.sh` 动态同步 `OPS_VERSION` 至 `.deb` 包内 `DEBIAN/control` 的 `Version` 字段；`tests/test_service_health.sh`、`tests/test_ops_cli.sh`、`tests/test_packaging.sh` 补充容器内存预警、Compose 无 `.env`、孤儿容器及联合状态联动用例。
   - 全面更新项目文档：新增根目录 [README.md](file:///ssd0/git/Ops-Monitor/README.md)，同步更新 [docs/AI/GOAL.md](file:///ssd0/git/Ops-Monitor/docs/AI/GOAL.md)、[docs/AI/ARCHITECTURE.md](file:///ssd0/git/Ops-Monitor/docs/AI/ARCHITECTURE.md)、[docs/AI/DECISIONS.md](file:///ssd0/git/Ops-Monitor/docs/AI/DECISIONS.md)、[docs/API_SPEC.md](file:///ssd0/git/Ops-Monitor/docs/API_SPEC.md)、[docs/skill.md](file:///ssd0/git/Ops-Monitor/docs/skill.md)、[examples/README.md](file:///ssd0/git/Ops-Monitor/examples/README.md) 与 [docs/AI/SESSION_STATE.md](file:///ssd0/git/Ops-Monitor/docs/AI/SESSION_STATE.md)。

---

## 3. 仓库完整文件清单
- **入口与安装打包**：
  - `ops.sh`、`install.sh`、`uninstall.sh`、`build-deb.sh`、`link.sh`、`.gitignore`
  - `config/ops.conf.default`
  - `debian/{control,conffiles,postinst,prerm,postrm}`
  - `systemd/{ops-daemon.service,ops-prompt.sh}`
- **核心模块 (`lib/`)**：
  - `lib/common.sh`、`lib/config_mgr.sh`、`lib/collector.sh`、`lib/storage.sh`
  - `lib/webhook.sh`、`lib/alert.sh`、`lib/render.sh`、`lib/node_mgr.sh`
  - `lib/docker.sh`、`lib/self_check.sh`、`lib/service_registry.sh`、`lib/service_health.sh`
- **测试套件 (`tests/`)**：
  - `tests/run_tests.sh`
  - `tests/test_common.sh`、`tests/test_config_mgr.sh`、`tests/test_collector.sh`、`tests/test_storage.sh`
  - `tests/test_webhook.sh`、`tests/test_alert.sh`、`tests/test_render.sh`、`tests/test_docker.sh`
  - `tests/test_ops_cli.sh`、`tests/test_packaging.sh`、`tests/test_daemon_prompt.sh`、`tests/test_node_mgr.sh`
  - `tests/test_self_check.sh`、`tests/test_service_registry.sh`、`tests/test_service_health.sh`
- **文档体系**：
  - `README.md`、`AGENTS.md`、`docs/API_SPEC.md`、`docs/skill.md`、`docs/AI_AGENT_PROMPT.md`、`examples/README.md`
  - `docs/AI/{GOAL.md,ARCHITECTURE.md,DECISIONS.md,TASK_INDEX.md,SESSION_STATE.md}` 及 `docs/AI/tasks/TASK-001.md` ~ `TASK-018.md`

---

## 4. 已运行的验证与检查
- `shellcheck -S warning -e SC2034 ops.sh lib/*.sh install.sh uninstall.sh build-deb.sh link.sh systemd/ops-prompt.sh`：0 告警通过。
- `bash tests/run_tests.sh`：全部 15 个测试套件 100% PASS。
- `bash build-deb.sh`（于 `test_packaging.sh` 中执行）：成功生成 `dist/ops-monitor_1.0.0_all.deb` 并验证全量核心库及 `Version` 字段同步。

---

## 5. 已知问题与待优化项
- 此前评估发现的 Compose 空 `--env-file`、`CMEM_*` 级别与清理、传统 `SERVICE_HEALTH_CHECKS` `eval` 残留、`ops status`/`ops alert` 三层健康联动与 `DEBIAN/control` 版本同步已全部修复并通过自动化验证。

---

## 6. 下一步建议
- 项目当前状态稳定，可随时打包分发 `.deb` 或执行 `ops update --all` 推送至远程服务器集群。
