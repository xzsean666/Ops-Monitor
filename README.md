# Ops-Monitor

**轻量级、零外部运行时依赖（Zero-Dependency）的 Linux 服务器性能监控、Docker 容器观测与后端服务三层健康自愈运维套件。**

基于原生 POSIX/Bash 与 Linux 基础工具链（`bash 4.0+`、`awk`、`curl`、`tar`、`gzip`、`openssl`）构建，免除 Python、Node.js、Go 等运行时环境，支持 Debian/Ubuntu `.deb` 原生打包、Systemd/Cron 守护运行以及多节点 SSH 集群一键纳管。

---

## 核心特性

- **零依赖低开销**：直接解析 `/proc/stat`、`/proc/meminfo`、`/proc/net/dev` 与 `df`，单次主机指标采集耗时 $< 50\text{ms}$，常驻内存 $< 15\text{MB}$。
- **终端可视化看板**：内置全屏无闪烁 TUI 实时仪表盘（`ops`）、紧凑体检卡片（`ops status`）、UTF-8 Sparklines 火花线与 24 小时高精度 ASCII 趋势大图（`ops history`）。
- **Docker 容器实时监控 (`ops docker`)**：实时聚合全量容器 CPU、内存、网络 I/O、磁盘 Block I/O、PIDs、`HEALTH` 状态、重启次数（含 OOM 标记 `!`）与已注册服务 `API/SC` 联动状态，支持 `-w` / `--live` 动态刷新。
- **Docker 后端服务三层健康预警与自愈 (`ops health`)**：
  - **Layer 1（Docker 容器层）**：检测容器运行状态、Healthcheck、`OOMKilled`、退出码与重启次数。
  - **Layer 2（轻量存活层）**：探测 `GET /health`，支持快速轮询与 JSON 语义校验。
  - **Layer 3（深度自检层）**：纯 AWK 状态机零依赖解析 `GET /internal/self-check`（对齐 [Self-Check API Specification v1.0](docs/API_SPEC.md)），识别关键/非关键依赖健康度。
  - **高可靠运维保护**：支持根因抑制（Docker/容器/数据库异常抑制衍生告警）、阶梯退避冷却、防震荡重启熔断（Flapping Circuit Breaker）、发布前 `ops health verify` 验真、维护期 `ops health silence` 静默、未注册同标签孤儿容器发现，以及容器内存百分比阈值防 OOM 预警（`ALERT_CONTAINER_MEM_THRESHOLD`）。
  - **向后兼容**：继续兼容 `ops.conf` 中的传统 `SERVICE_HEALTH_CHECKS` 规则。
- **统一告警中心与多通道 Webhook (`ops alert`)**：支持连续超限防抖（`NORMAL` -> `SUSPECTED` -> `ALERTED` -> `COOLDOWN`）、恢复通知、阈值快捷调整，以及 **飞书、钉钉（HMAC-SHA256 加签）、企业微信、Slack** 四通道推送。
- **SSH 多节点集群管理 (`ops switch` / `ops use`)**：免远程 Agent 即可发现并导入 `~/.ssh/config`，支持交互式切换中心、工作上下文切换、远程执行 `status`/`docker`/`health`/`alert` 以及 `ops update --all` 批量热升级。
- **安全与数据生命周期**：配置文件 `0600` 权限加固、`services.d`（`0700`）零明文 Token 落盘、`flock` 双锁并发保护（`fd 200` / `fd 201`）、无 `eval` 的 Base64 配置导入导出、TSV 每日滚动与 `tar.gz` 自动归档。

---

## 快速安装

### 方式一：本地开发热更新软链接（开发/测试推荐）

```bash
# 非 root 用户安装（软链至 ~/.local/bin/ops）
./link.sh

# 系统级安装（软链至 /usr/local/bin/ops）
sudo ./link.sh

# 移除软链接
./link.sh --unlink
```

### 方式二：源码一键部署（生产环境推荐）

部署至 `/opt/ops-monitor`，自动初始化 `/etc/ops-monitor/`、`0600` 配置、Systemd 守护进程及 SSH 登录探针：

```bash
sudo bash install.sh
```

### 方式三：构建并安装 Debian `.deb` 安装包

```bash
# 构建 dist/ops-monitor_<version>_all.deb
bash build-deb.sh

# 安装或无损升级（conffiles 保护 /etc/ops-monitor/ops.conf 不被覆盖）
sudo apt install ./dist/ops-monitor_1.0.0_all.deb
```

### 卸载

```bash
# 保留配置与历史数据卸载
sudo bash uninstall.sh

# 彻底清理配置、注册服务与历史日志
sudo bash uninstall.sh --purge
```

---

## 常用命令速查

| 分类 | 命令 | 说明 |
| :--- | :--- | :--- |
| **主机监控** | `ops` / `ops dashboard` | 启动全屏 TUI 实时性能看板（`q` 退出，`s` 换机） |
| | `ops status` | 输出单次紧凑健康体检报告 |
| | `ops history <cpu\|mem\|disk\|net>` | 绘制过去 24 小时高精度 ASCII 历史曲线图 |
| **Docker 监控** | `ops docker` / `ops ps` | 查看容器实时资源、`HEALTH`、`RST` 与 `API/SC` 联动快照 |
| | `ops docker -w` / `--live` | 启动每 2 秒原位刷新的容器实时看板 |
| **三层服务预警** | `ops health` / `ops service` | 查看 Docker + `/health` + `/internal/self-check` 三层健康大盘 |
| | `ops health register --id <id> --dir <dir> --env .env` | 注册后端服务实例（自动提取端口、容器名与 Token 引用） |
| | `ops health verify <id> [--mode full\|fast]` | 上线/重启后执行前置检查 + `/health` + 深度自检验真 |
| | `ops health silence <id> <秒\|off>` | 开启或解除维护静默（屏蔽告警与自动重启） |
| | `ops health <list\|logs\|unregister>` | 查看已注册实例、容器最新日志或注销实例 |
| **告警中心** | `ops alert` / `ops alert status` | 查看所有指标实时值、阈值、状态机与 Webhook 启用状态 |
| | `ops alert set <cpu\|mem\|disk\|rx\|tx\|cooldown\|cmem> <值>` | 极简修改告警阈值（支持快捷形式 `ops alert cpu 90` / `ops alert cmem 80`） |
| | `ops alert webhook <dingtalk\|feishu\|wecom\|slack> <URL> [SECRET]` | 一键配置告警推送渠道 |
| | `ops alert test` | 向已配置的 Webhook 通道发送测试告警卡片 |
| **多节点集群** | `ops switch` / `ops s` | 打开交互式服务器切换中心 |
| | `ops use <节点\|local>` / `ops current` | 切换/查看当前工作上下文（`status`/`docker`/`health`/`alert` 自动路由） |
| | `ops node import-ssh` / `ops node add` | 导入 `~/.ssh/config` 或手动注册远程节点 |
| | `ops update [--all \| <节点>]` | 一键打包并批量热升级远程节点 |
| **配置与守护** | `ops config [list\|get\|set\|export\|import]` | 交互式向导、脱敏查看、Base64 导入导出 |
| | `ops daemon <start\|stop\|restart\|status>` | 管理后台采集与预警守护进程（支持 `ops archive --run` 手动归档） |

---

## 配置与安全模型

- **配置文件加载优先级**：`CLI -c/--config` $\succ$ `~/.ops.conf` $\succ$ `/etc/ops-monitor/ops.conf` $\succ$ `config/ops.conf` $\succ$ `config/ops.conf.default`。
- **完整配置项**：见 [config/ops.conf.default](config/ops.conf.default)（涵盖采集周期、主机阈值、容器内存防 OOM 阈值 `ALERT_CONTAINER_MEM_THRESHOLD`、三层自检防抖/退避/熔断/验真参数及多通道 Webhook）。
- **权限隔离**：
  - 全局配置文件强制 `0600` 权限，敏感 Secret/URL 默认脱敏显示。
  - 服务实例注册目录 `${OPS_CONFIG_DIR}/services.d/` 为 `0700`，实例文件为 `0600`，且**绝不落盘明文 `INTERNAL_HEALTH_TOKEN`**，运行时从绑定 `.env` 动态解析并通过 `curl -K -` 传递请求头。

---

## 自动化测试

运行全部 15 个单元测试与打包集成验证套件：

```bash
bash tests/run_tests.sh
```

---

## 进阶文档

- [通用后端健康与深度自检 API 规范 (v1.0)](docs/API_SPEC.md)：`GET /health` 与 `GET /internal/self-check` 协议契约与后端接入要求
- [日常运维与实战示例手册](examples/README.md)：常见运维场景、Docker 监控与三层预警实战示例
- [AI Agent 运维技能手册](docs/skill.md)：面向 AI 代理的命令规范、巡检流程与排障决策树
- [系统架构设计说明书](docs/AI/ARCHITECTURE.md)：模块划分、数据流拓扑、状态机与并发控制设计
- [项目总体目标 (GOAL)](docs/AI/GOAL.md) / [架构决策记录 (DECISIONS)](docs/AI/DECISIONS.md)
