# Ops-Monitor 总体目标与产品定义

## 1. 项目定位 (Mission)
Ops-Monitor 是一套基于原生 POSIX/Bash 构建的**轻量级、无外部运行时依赖（Zero-Dependency）、极低开销**的服务器性能监控与自动化运维套件。
针对 Linux 生产服务器环境，实现分钟级内核资源采集、终端字符图表渲染、多通道 Webhook 告警、数据自动归档以及跨节点配置同步。

**核心体验目标：极简安装、极简使用、支持 DEB/APT 快速安装与平滑升级。**

---

## 2. 核心设计原则
1. **零外部依赖 (Zero Dependency)**：
   仅依赖 Linux 基础系统工具链（`bash 4.0+`、`coreutils`、`awk`、`sed`、`grep`、`curl`、`tar`、`gzip`、`openssl`），免除 Python、Node.js 等重型解释器依赖。
2. **极低资源负载 (Minimal Overhead)**：
   单次主机内核指标采集与评估耗时 $< 50\text{ms}$，常驻内存 $< 15\text{MB}$，平均 CPU 占用率 $< 0.1\%$（Docker 业务巡检与 HTTP 探针受独立超时控制，不阻塞主机指标采集）。
3. **非侵入式探测 (Procfs-Driven)**：
   直接解析 `/proc/stat`、`/proc/meminfo`、`/proc/net/dev`、`df`，禁止频繁 fork 重型子进程。
4. **易安装与平滑升级 (Easy Install & Upgrade)**：
   - 支持生成标准 Debian/Ubuntu `.deb` 安装包，支持 `dpkg -i` / `apt install ./ops-monitor.deb` 以及 APT 软件源分发。
   - 提供官方一键自举脚本（`curl -fsSL ... | bash`）。
   - 遵循 Debian 配置文件保护规范（`conffiles`），在升级版本时保留用户自定义配置与历史数据。
5. **开箱即用与渐进式接管 (Zero-Config Out-of-Box)**：
   预设生产级告警阈值与数据保留策略；通过 SSH 登录感知探针实现快捷引导。
6. **数据安全性 (Security-First)**：
   配置文件强制权限校验（`0600`），敏感凭据（Token/Secret）内存级脱敏，支持跨机器 Base64 安全导入导出。

---

## 3. 功能交付范围

### 3.1 核心功能矩阵
- **系统指标采集**：CPU、内存、磁盘根分区、网络吞吐量（RX/TX，自动过滤 Docker/veth 虚拟网卡）。
- **TUI 字符图表渲染**：ANSI/UTF-8 Sparklines（单行火花线）、进度条与 24 小时高精度 ASCII 坐标系图表。
- **告警引擎与统一告警中心 (`ops alert`)**：`NORMAL` -> `SUSPECTED` -> `ALERTED` -> `COOLDOWN` 连续防抖与冷却机制，覆盖 CPU/内存/磁盘/网络出入站阈值及一站式 CLI 管理。
- **多通道 Webhook 适配器**：钉钉（DingTalk HMAC-SHA256 加签）、Slack（Block Kit 结构体）、飞书（Feishu 互动卡片）、企业微信（WeCom Markdown）。
- **Docker 容器实时资源监控 (`ops docker`)**：容器 CPU、内存、网络/磁盘 I/O、PIDs、`HEALTH`、重启次数/OOM 标记及已注册服务 `API/SC` 联动状态，支持快照与 `-w` 动态刷新。
- **Docker 后端服务三层健康预警与自愈 (`ops health`)**：
  - 统一自检契约 [API_SPEC.md](../API_SPEC.md)（`GET /health` + `GET /internal/self-check` v1.0），纯 AWK 零依赖 JSON 解析。
  - 服务注册中心（`services.d/*.conf`、`0600` 权限、零明文 Token 落盘）、容器内存百分比防 OOM 预警（`ALERT_CONTAINER_MEM_THRESHOLD`）。
  - 根因抑制、阶梯退避冷却、防震荡重启熔断（Flapping Circuit Breaker）、`verify` 上线验真、`silence` 维护静默与传统 `SERVICE_HEALTH_CHECKS` 向后兼容。
- **SSH 多节点集群纳管 (`ops switch` / `ops use`)**：`~/.ssh/config` 自动导入、交互式切换中心、全局上下文路由及 `ops update --all` 批量热升级。
- **配置管理中心**：加载优先级链（CLI > 本地 > 全局 > 默认）、参数校验、Base64 单行密文导入导出（无 `eval` 注入）。
- **数据生命周期管理**：TSV 格式滚动存储（1440 点/天）、`tar.gz` 自动压缩归档与清理。
- **守护进程与登录探针**：Systemd 常驻守护进程（支持 Crontab/PID 无缝降级）、SSH 交互式登录探针（`/etc/profile.d/ops-prompt.sh`）。
- **打包与升级工具链**：
  - `build-deb.sh`：自动化构建标准 `.deb` 安装包（动态读取 `OPS_VERSION`）。
  - `debian/` 维护脚本（`postinst`, `prerm`, `postrm`, `conffiles`）：自动处理 systemd 注册、权限加固与配置保护。
  - 一键安装/开发软链接/卸载脚本（`install.sh`, `link.sh`, `uninstall.sh`）。

---

## 4. 交付与验收标准
1. **纯净环境兼容性**：在 Ubuntu 20.04/22.04/24.04、Debian 11/12 等主流 Linux 系统上免安装额外运行时即可运行。
2. **打包与安装闭环**：
   - 能够通过 `dpkg -i` 或 `apt install` 顺利安装并自动启动服务。
   - 能够通过 `apt upgrade` / `dpkg -i` 升级新版本并无损继承已有配置。
   - 能够通过 `apt remove` / `apt purge` 干净卸载。
3. **性能基准**：主机内核指标单次采集执行时长 $< 50\text{ms}$，后台 Daemon 空载常驻内存 $< 15\text{MB}$；Webhook 与业务服务探测强超时隔离，不阻塞采集主循环。
4. **自动化测试覆盖**：具备完备的单元测试、Mock 协议/Docker 测试与 CLI/打包集成测试（15 个测试套件），通过率 100%。
