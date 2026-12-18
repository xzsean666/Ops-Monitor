# Ops-Monitor 系统架构设计说明书

## 1. 系统定位与设计原则
Ops-Monitor 是一套基于原生 POSIX/Bash 构建的轻量级、无外部运行时依赖（Zero-Dependency）的服务器性能监控与自动化运维套件。系统针对 Linux 生产环境设计，通过直接采集内核虚拟文件系统（procfs / sysfs），实现分钟级资源指标采集、终端字符图表渲染、多通道 Webhook 告警、数据自动归档以及跨节点配置同步。

### 核心设计原则
- **零外部依赖 (Zero Dependency)**：仅依赖 Linux 基础系统工具链（`bash 4.0+`、`coreutils`、`awk`、`sed`、`grep`、`curl`、`tar`、`gzip`、`openssl`），免除 Python/Node.js 等解释器依赖。
- **极低资源负载 (Minimal Overhead)**：单次指标采集与状态评估耗时 $< 50\text{ms}$，内存驻留 $< 15\text{MB}$，平均 CPU 占用率 $< 0.1\%$。
- **非侵入式探测 (Procfs-Driven)**：直接解析 `/proc/stat`、`/proc/meminfo`、`/proc/net/dev`，禁止频繁 fork 重型子进程（如 top / vmstat）。
- **极简安装与 APT/DEB 原生支持 (Easy Install & Upgrade)**：原生提供 Debian/Ubuntu `.deb` 打包体系与一键安装器，适配 APT 生态，升级平滑无感。
- **开箱即用与渐进式接管 (Zero-Config Out-of-Box)**：预设生产级告警阈值与数据保留策略；通过 SSH 登录探针实现零接触引导。
- **数据安全性 (Security-First)**：配置文件强制权限校验（0600），敏感凭据内存级脱敏，支持跨机器 Base64 安全导入导出。

---

## 2. 总体架构与数据流拓扑

```text
+-----------------------------------------------------------------------------------------+
|                                    1. 用户交互 / 接入层                                  |
|  +----------------------------------+   +--------------------------------------------+  |
|  |   SSH 登录感知探针 (Profile)     |   |          统一 CLI 终端入口 (ops.sh)        |  |
|  |  (/etc/profile.d/ops-prompt.sh)  |   | (TUI看板 / Docker / 健康大盘 / 告警 / 节点) |  |
|  +----------------+-----------------+   +---------------------+----------------------+  |
+-------------------|-------------------------------------------|-------------------------+
                    |                                           | (支持 ops use 跨 SSH 透传)
                    v                                           v
+-----------------------------------------------------------------------------------------+
|                                    2. 核心引擎层                                         |
|  +--------------------+  +--------------------+  +-----------------------------------+  |
|  |    配置管理中心    |  |   主机指标采集引擎 |  |        主机告警评估状态机         |  |
|  |  (优先级/导入/导出)|  | (/proc 解析/1min)  |  |   (CPU/MEM/DISK/NET 防抖与冷却)   |  |
|  +---------+----------+  +---------+----------+  +-----------------+-----------------+  |
|            |                       |                               |                    |
|            v                       v                               v                    |
|  +--------------------+  +--------------------+  +-----------------------------------+  |
|  |  字符图表渲染器    |  |  数据生命周期引擎  |  |         Webhook 适配管道          |  |
|  | (Sparkline/ASCII)  |  |  (滚动 / Tar.Gz)   |  |  (Slack / 钉钉加签 / 飞书 / 企微) |  |
|  +--------------------+  +---------+----------+  +-----------------+-----------------+  |
|                                    |                               ^                    |
|  +---------------------------------+-------------------------------+-----------------+  |
|  |             Docker 容器观测与三层业务服务健康自愈引擎 (API Spec v1.0)             |  |
|  |  service_registry (services.d) -> self_check (AWK JSON) -> service_health (熔断)  |  |
|  |  Layer 1: Docker Inspect/Stats | Layer 2: /health | Layer 3: /internal/self-check |  |
|  +-----------------------------------------------------------------------------------+  |
+------------------------------------|----------------------------------------------------+
                                     |
                                     v
+-----------------------------------------------------------------------------------------+
|                                    3. 数据与状态存储层                                   |
|  +-----------------------------------+   +-------------------------------------------+  |
|  |  配置与服务注册表 (/etc/ops-monitor)  |  历史指标库 (/var/log/ops-monitor/current) |  |
|  |  - ops.conf (0600)                |   |  - metrics_YYYYMMDD.tsv (1440点/天)       |  |
|  |  - services.d/*.conf (0700/0600)  |   |  - ${ARCHIVE_DIR}/metrics_*.tar.gz        |  |
|  +-----------------------------------+   +-------------------------------------------+  |
|  +-----------------------------------------------------------------------------------+  |
|  |  状态缓存与并发锁 (/var/log/ops-monitor/state & /var/run/ops-monitor)             |  |
|  |  - alert.state / service_health.state / silence_<id>.until                        |  |
|  |  - fd 200 数据写入锁 (ops-monitor.lock) + fd 201 可重入状态锁 (*.state.lock)      |  |
|  +-----------------------------------------------------------------------------------+  |
+-----------------------------------------------------------------------------------------+
```

---

## 3. 目录架构与模块分工

```text
源码仓库 (/opt/ops-monitor/ 生产部署目标):
├── ops.sh                  # [CLI 调度入口] 统一命令行路由、TUI 看板、daemon-run/cron-run 循环 (软链至 /usr/local/bin/ops)
├── install.sh              # [安装部署器] 环境校验、目录初始化、Systemd 注册、SSH 探针注入
├── uninstall.sh            # [卸载清理器] 服务注销、探针剔除、数据清理 (--purge)
├── build-deb.sh            # [打包工具] 动态读取 OPS_VERSION 并构建标准 .deb 安装包 (dist/)
├── link.sh                 # [开发辅助] 本地源码热更新软链接安装/卸载工具
├── debian/                 # [Debian 打包元数据]
│   ├── control             # 架构、元数据与依赖定义 (bash, coreutils, gawk|awk, sed, grep, curl, tar, gzip, openssl)
│   ├── conffiles           # 声明升级保留配置文件 (/etc/ops-monitor/ops.conf)
│   ├── postinst            # 安装后钩子 (创建运行目录与 0700 services.d、赋权 0600、配置并启动 systemd)
│   ├── prerm               # 卸载前钩子 (停止并禁用 systemd 服务)
│   └── postrm              # 卸载后钩子 (清理软链、服务文件及 purge 彻底清理)
├── config/
│   └── ops.conf.default    # 默认出厂配置模板（44 个白名单配置项）
├── lib/
│   ├── common.sh           # 基础公共库（路径自适应、0600 安全加固、ANSI 颜色、日志、fd 200/201 文件锁）
│   ├── config_mgr.sh       # 配置 CRUD、44 项白名单与范围校验、脱敏掩码、无 eval Base64 导入导出
│   ├── collector.sh        # 主机指标采集核心（/proc 解析与 df，自动忽略 docker/br-/veth 虚拟网卡）
│   ├── storage.sh          # TSV 写入、保留天数计算与 Tar.Gz 归档流水线
│   ├── webhook.sh          # Webhook 适配器（DingTalk HMAC 加签、Slack、飞书、企微，支持主机与服务分级告警）
│   ├── alert.sh            # 主机指标告警状态机与统一告警中心 CLI (ops alert)
│   ├── render.sh           # ANSI / UTF-8 字符图形渲染（Sparklines、进度条、24h ASCII 大图、状态卡片）
│   ├── docker.sh           # Docker 容器实时资源监控与 TUI 渲染引擎（含 HEALTH/RST/API/SC 状态联动）
│   ├── self_check.sh       # 零依赖纯 AWK JSON 解析、安全 .env 解析、脱敏与 /health + /internal/self-check 探针
│   ├── service_registry.sh # 容器化服务实例注册中心（services.d/*.conf 0600 隔离，零明文 Token 落盘）
│   ├── service_health.sh   # 三层服务健康巡检、根因抑制、防震荡熔断、容器内存防 OOM 预警、verify 与 silence
│   └── node_mgr.sh         # 远程 SSH 多节点集群管理、上下文切换与批量热更新中心
├── systemd/
│   ├── ops-daemon.service  # 守护进程定义文件 (ExecStart=/opt/ops-monitor/ops.sh daemon-run)
│   └── ops-prompt.sh       # SSH 交互式登录感知与自举引导探针 (/etc/profile.d/ops-prompt.sh)
├── docs/
│   ├── API_SPEC.md         # 通用后端健康与深度自检 API 规范 (v1.0)
│   ├── skill.md            # AI Agent 技能与运维操作指南
│   ├── AI_AGENT_PROMPT.md  # AI 工程开发规范提示词
│   └── AI/                 # 架构、决策、目标、任务索引与会话状态文档
├── examples/
│   └── README.md           # 常用场景与实战命令手册
└── tests/
    └── run_tests.sh        # 统一测试运行器 (驱动 15 个单元测试与打包集成测试套件)
```

> **运行时数据与配置落盘路径**：
> - Root 模式：配置 `/etc/ops-monitor/{ops.conf,services.d/}`、指标与状态 `/var/log/ops-monitor/{current,state}`、锁与静默标记 `/var/run/ops-monitor/`。
> - 非 Root 降级模式：`${XDG_CONFIG_HOME:-~/.config}/ops-monitor/`、`${XDG_DATA_HOME:-~/.local/share}/ops-monitor/`、`${XDG_RUNTIME_DIR:-/tmp}/ops-monitor-${UID}/`。

---

## 4. 核心子系统详细设计

### 4.1 登录感知与自举安装机制
在 `/etc/profile.d/ops-prompt.sh` 注入探针，接管 SSH 交互式会话：
```text
用户发起 SSH 登录
       │
       ▼
/etc/profile.d/ops-prompt.sh 执行
       │
       ├──> 检测 [ -t 0 ] (是否为 TTY 交互终端?) ──[ 否 ]──> 静默退出 (不影响 SCP/SFTP)
       │
       └──> [ 是 ] ──> 检测 /usr/local/bin/ops 或 /opt/ops-monitor/ops.sh 是否存在?
                          ├── [ 存在 ] ──> 打印快捷提示: "输入 'ops' 查看系统仪表盘"
                          └── [ 不存在 ] ──> 触发自举引导对话:
                                              "检测到本机未安装 Ops-Monitor，是否立即安装？[Y/n]"
                                              ├── [ 选择 Y ] ──> 执行安装 ──> 进入仪表盘
                                              └── [ 选择 n ] ──> 写入 ~/.ops_ignore 抑制下次提示
```

### 4.2 极轻量指标采集引擎 (`lib/collector.sh`)
绕过重型外部命令，直接计算内核参数，确保单次采集时间 $< 50\text{ms}$。

#### 指标计算逻辑与数学模型
1. **CPU 使用率**：读取两次采样间隔（$\Delta t = 1\text{s}$）的 `/proc/stat` 第一行：
   $$\text{Total} = \text{user} + \text{nice} + \text{system} + \text{idle} + \text{iowait} + \text{irq} + \text{softirq} + \text{steal}$$
   $$\text{IdleAll} = \text{idle} + \text{iowait}$$
   $$\text{CPU\%} = \left(1 - \frac{\Delta\text{IdleAll}}{\Delta\text{Total}}\right) \times 100$$
2. **内存使用率**：读取 `/proc/meminfo`：
   $$\text{Mem\%} = \left(1 - \frac{\text{MemAvailable}}{\text{MemTotal}}\right) \times 100$$
3. **磁盘使用率**：执行 `df -P /`，提取使用百分比及挂载点。
4. **网络吞吐量**：解析 `/proc/net/dev`，过滤回环及 Docker 虚拟接口（`lo*`、`docker*`、`br-*`、`veth*`）避免容器流量重复计数，对物理网卡 `rx_bytes` 与 `tx_bytes` 计算时间差分：
   $$\text{Throughput (KB/s)} = \frac{\Delta\text{Bytes}}{1024 \times \Delta t}$$

### 4.3 命令行字符图表渲染引擎 (`lib/render.sh`)
无需 X11 或 Web UI，在纯 ANSI 终端环境下通过字符编码映射实现高精度趋势图。

1. **单行趋势曲线 (Sparkline 算法)**：
   用于主仪表盘，将一维时序数据归一化映射到 UTF-8 阶梯字符块：
   `SPARK_MAP=(" " " " "▂" "▃" "▄" "▅" "▆" "▇" "█")`（8 个分阶）。
   ```text
   时序数据数组: [ 10, 25, 45, 60, 85, 95, 70, 30 ]
   归一化计算:   Index = (Value - Min) * 8 / (Max - Min)
   渲染输出:      ▂▄▅▇█▆▃
   ```

2. **多行高精度历史大图 (Braille 点阵与 ASCII 坐标系)**：
   用于 `ops history [cpu|mem|net]`，在终端构建 $80 \times 15$ 的字符矩阵：
   - **重采样算法**：将过去 24 小时（1440 个点）降采样聚合至终端列宽 $W$（如 80 列），聚合窗口 $K = \lfloor 1440 / W \rfloor$。
   - **Y 轴自适应标尺**：自动标定 $0\% \sim 100\%$（或网络自适应量程），并以虚线绘制告警阈值线。
   ```text
   100% |                                      ╭─╮
    90% |                                  ╭───╯ │
    80% | [CPU 告警线] --------------------│-----│----------------------------
    70% |                              ╭───╯     ╰──╮
    60% |                          ╭───╯            ╰╮
    50% |            ╭─╮          ╭╯                 ╰─╮
    40% |        ╭───╯ ╰──╮    ╭──╯                    ╰──╮
    30% |     ╭──╯        ╰────╯                          ╰─╮
    20% |  ╭──╯                                             ╰──────╮
    10% |──╯                                                       ╰──────────
     0% +-------------------------------------------------------------------->
        00:00    04:00    08:00    12:00    16:00    20:00    24:00 (时间)
   ```

### 4.4 数据生命周期与归档子系统 (`lib/storage.sh`)
```text
+-------------------------------------------------------------------------------+
|                            数据生命周期状态机                                 |
|                                                                               |
|  [采集器写入] ──> /var/log/ops-monitor/current/metrics_YYYYMMDD.tsv           |
|                          │                                                    |
|                          ▼ (每日 00:00 轮转检测)                              |
|                   检查文件修改时间 (mtime > 24h)                              |
|                          │                                                    |
|            +-------------+-------------+                                      |
|            │                           │                                      |
|            ▼ [ARCHIVE_DIR 为空]        ▼ [ARCHIVE_DIR 有效]                   |
|     +---------------+          +------------------------------------+         |
|     |  rm -f 删除   |          |  tar -czf metrics_YYYYMMDD.tar.gz  |         |
|     |  (释放磁盘)   |          |  mv 至 ${ARCHIVE_DIR}/             |         |
|     +---------------+          +------------------------------------+         |
+-------------------------------------------------------------------------------+
```
- **实时存储格式**：制表符分隔（TSV），单行大小 $< 64\text{B}$，24 小时产生 1440 行（约 $90\text{KB}$/天）。
- **自动清理机制**：守护进程在每个采样周期执行轻量级清理判定：`find /var/log/ops-monitor/current/ -name "metrics_*.tsv" -mtime +1`。
- **归档压缩流水线**：若 `ARCHIVE_DIR` 配置有效，旧指标文件被原子打包为 `metrics_YYYYMMDD.tar.gz` 后移入归档目录。

### 4.5 告警引擎、统一告警中心与 Webhook 调度 (`lib/alert.sh`, `lib/webhook.sh`)
- **评估指标**：覆盖 CPU 使用率（默认连续 3 次防抖）、内存使用率（即时）、磁盘主分区使用率（即时）、网络入站/出站流量 `NET_RX`/`NET_TX`（MB/s，默认连续 3 次防抖）。
- **统一管理 CLI (`ops alert`)**：一条命令展示守护进程状态、冷却配置、五项主机指标实时值/阈值/状态机及 Webhook 通道，支持 `ops alert set` / `ops alert reset` / `ops alert test` / `ops alert webhook`。

```text
告警状态机模型:
           [指标 < 阈值] (发送恢复通知)
         +----------------+
         |                |
         v                |
   +-----------+  超限   +-----------+ 达到连续次数   +-------------+
   |   NORMAL  | ------> | SUSPECTED | -----------> |  COOLDOWN   | (触发 Webhook，静默 30m)
   +-----------+         +-----------+              +------+------+
         ^                     |                           |
         |                     | 恢复                      | 冷却期满仍超限 -> 重发告警
         +---------------------+---------------------------+
```

#### Webhook 协议与加签算法
- **Slack 适配**：向 `WEBHOOK_SLACK_URL` 投递 Attachments/Fields 结构体，支持颜色标注（正常绿 `#2eb886` / 预警黄 `#ecb22e` / 危险红 `#e01e5a`）。
- **钉钉 (DingTalk) 签名适配**：使用 OpenSSL 计算 HMAC-SHA256，并在 AWK 中完成 URL 编码（`+`, `/`, `=`）后拼接 `timestamp` 与 `sign`。
- **飞书 / 企业微信**：标准化互动卡片（Feishu）与 Markdown（WeCom）Payload 投递，同时提供 `ops_webhook_broadcast_service` 支持业务服务 `CRITICAL`/`WARNING`/`INFO(恢复)` 分级卡片通知。

### 4.6 配置管理与迁移子系统 (`lib/config_mgr.sh`)
1. **配置加载优先级链**：
   $$\text{Active Config} = \text{CLI Flags} \succ \text{Local (\~/.ops.conf)} \succ \text{Server Global (/etc/ops-monitor/ops.conf)} \succ \text{Defaults}$$
2. **跨机器导入与导出流程**：
   ```text
   [源服务器]                                             [目标服务器]
       │                                                      │
    1. ops config export --base64                             │
       │ (去除注释/空白，Base64 编码)                          │
       │                                                      │
    2. 复制密文 ──────────────── (SSH / 剪贴板) ──────────────>│
                                                              │
                                               3. ops config import --base64 "eyNB..."
                                                              │
                                                              ├── a. 解码写入临时文件
                                                              ├── b. 语法与数值范围验证
                                                              ├── c. 原子覆盖 ops.conf
                                                              ├── d. chmod 600 权限加固
                                                              └── e. systemctl reload 守护进程
   ```

### 4.7 Debian/APT 打包与升级子系统
为了满足“易安装、易升级、支持 DEB/APT”的需求，系统设计了原生的打包与版本维护流水线：
1. **Debian 包规范 (`ops-monitor_*.deb`)**：
   - 依赖清单：`bash (>= 4.0), coreutils, gawk | awk, sed, grep, curl, tar, gzip, openssl`。
   - 包内文件分布：
     - `/opt/ops-monitor/`：核心库与可执行文件
     - `/etc/ops-monitor/ops.conf`：配置文件（纳入 `conffiles` 保护列表）
     - `/usr/local/bin/ops`：软链接指向 `/opt/ops-monitor/ops.sh`
     - `/etc/systemd/system/ops-daemon.service`：系统服务配置
     - `/etc/profile.d/ops-prompt.sh`：SSH 登录探针
   - 升级行为（`postinst`）：自动检测并升级已有二进制文件，触发 `systemctl daemon-reload && systemctl restart ops-daemon`，但决不覆盖已有 `/etc/ops-monitor/ops.conf` 与 `/var/log/ops-monitor/` 历史数据。
2. **一键构建脚本 (`build-deb.sh`)**：
   - 纯 Bash 编写，利用 `dpkg-deb -b` 构建标准 `.deb` 安装包，无需安装复杂的 `dpkg-buildpackage` 依赖链。
3. **分发与升级支持**：
   - 本地/离线：`sudo dpkg -i ops-monitor_1.0.0_all.deb` 或 `sudo apt install ./ops-monitor_1.0.0_all.deb`。
   - 远程在线仓库：支持发布至 GitHub Releases 或 APT Repo，执行 `apt update && apt upgrade ops-monitor` 即可实现一键无缝热升级。

### 4.8 Docker 容器实时资源监控子系统 (`lib/docker.sh`)
为了满足用户极简、快速、实时查看所有 Docker 容器资源占用的诉求，系统设计了非侵入式、零历史持久化负担的容器实时监控引擎：
1. **环境嗅探与权限自适应探测**：
   - 自动检测系统中 `docker` 命令可用性与 Socket (`/var/run/docker.sock`) 读写权限。
   - 权限不足时自动尝试 `sudo -n docker` 降级读取；未安装或守护进程未启动时输出友好诊断指南，不抛出原生堆栈异常。
2. **实时指标聚合与图表渲染**：
   - 解析全量容器的 CPU 使用率、内存实际占用与限制、内存百分比、网络 I/O (RX/TX)、磁盘 Block I/O (R/W) 及 PIDs。
   - 实时计算所有容器的 CPU 与内存总消耗，输出带颜色分阶指示块（`░`, `▂`, `▄`, `█`）的格式化表格。
3. **双模交互设计**：
   - **快照卡片模式 (`ops docker` / `ops ps`)**：一次性输出主机概况、容器运行/停止统计与明细卡片，适合终端即查。
   - **动态实时看盘 (`ops docker -w` / `ops docker --live`)**：2 秒高频原位无闪烁刷新（`printf "\033[H"`），支持 `q` 退出与快捷键交互。
4. **多节点透传支持**：
   - 配合 `ops use <node>` 上下文，可跨 SSH 远程透明查询目标服务器的 Docker 容器资源状态。

### 4.9 远程 SSH 多节点集群管理与一键切换中心 (`lib/node_mgr.sh`)
系统支持去中心化的轻量级多服务器运维与一键切换：
- **服务器注册表**：加密保存于 `~/.config/ops-monitor/nodes.conf` (0600 权限)。
- **一键服务器切换中心 (`ops switch` / `ops s`)**：交互式数字直达切换当前机器，支持一键进入实时看板。
- **全局上下文隔离 (`ops use <node>`)**：切换后所有命令（`ops`, `ops status`, `ops docker`, `ops health`, `ops alert`, `ops history`）自动作用于目标服务器。
- **一键批量热更新 (`ops update --all`)**：本地构建最新 `.deb` 安装包并通过 SSH 数据流依次向所有已注册服务器推送完成无损升级。

### 4.10 Docker 后端服务三层健康巡检、自愈与预警子系统 (`lib/self_check.sh`, `lib/service_registry.sh`, `lib/service_health.sh`)
参考 `ops/guardian` 规范，在不引入 Python/`jq` 的前提下实现了完整的后端服务三层监控与自愈闭环：

1. **四层联动评估拓扑**：
   - **Layer 0 (Docker Daemon)**：检查 Docker 引擎连通性；异常时触发 `HOST (Docker Daemon)` 告警并按 `ENABLE_INHIBITION` 抑制下层衍生告警。
   - **Layer 1 (Container Inspect)**：通过 `docker inspect` 提取容器 `Running`、`Status`、`Health`、`OOMKilled`、`RestartCount`、`ExitCode`。
   - **Layer 2 (轻量存活 `GET /health`)**：毫秒级 HTTP 探活（校验 HTTP 2xx 与 JSON `status`/`healthy` 语义）。
   - **Layer 3 (深度自检 `GET /internal/self-check`)**：按 `SELF_CHECK_INTERVAL_SEC` 周期调用深度自检，通过 `curl -K -` 传递 `X-Internal-Health-Token`（避免命令行泄露），并用纯 AWK 状态机解析 `schemaVersion: "1.0"` JSON 响应。
2. **统一规则状态机与根因抑制**：
   - 所有规则遵循 `OK -> PENDING -> FIRING -> OK` 状态流转，支持连续失败防抖、分级退避冷却（`ALERT_REPEAT_BACKOFF_SEC`）、`WARNING` 升级 `CRITICAL` 破冷却立即告警（`ALERT_ESCALATE_BYPASS_COOLDOWN`）及连续稳定恢复确认（`RESOLVE_STABLE_COUNT`）。
   - 根因抑制：Docker 挂断或容器异常时抑制 `/health` 与 `/internal/self-check` 告警；自检 `category=database` 异常时抑制 `category=scheduler` 衍生告警。
3. **安全自愈与防震荡熔断**：
   - 新版实例彻底弃用 `eval`，支持 `compose`（`docker compose up -d --no-deps`）与 `docker restart` 两种模式，受 `AUTO_RESTART_MAX_ATTEMPTS` 与 `AUTO_RESTART_BACKOFF_SEC` 约束。
   - 若窗口 `FLAP_WINDOW_SEC` 内重启次数达到 `FLAP_MAX_RESTARTS`，触发 `FLAPPING` 熔断并在 `FLAP_COOLDOWN_SEC` 内暂停自动重启。
4. **容器内存防 OOM 预警与孤儿发现**：
   - 周期调用 `docker stats --no-stream` 对比 `ALERT_CONTAINER_MEM_THRESHOLD`（默认 `80%`），提前捕捉 V8 堆内存泄漏或容器隐式 OOM 风险。
   - 可选配置 `DOCKER_SERVICE_LABEL` 自动告警未纳入 `services.d` 监管的同标签孤儿容器。
5. **发布验真 (`ops health verify`) 与维护静默 (`ops health silence`)**：
   - `verify` 依次执行前置依赖检查（Docker Daemon、最小磁盘空间 `PREFLIGHT_MIN_FREE_DISK_MB`、从 `.env` 提取 `DATABASE_URL` 检查本地数据库端口就绪）、`/health` 轮询及 `/internal/self-check?mode=full` 验真（`401`/`403` 快速失败，非关键降级按 `STARTUP_ALLOW_DEGRADED` 放行预警）。
   - `silence <id> <秒|off>` 在 `${OPS_RUN_DIR}/silence_<id>.until` 写入静默期，暂停告警与自动重启。
   - 继续向后兼容 `ops.conf` 中传统的 `SERVICE_HEALTH_CHECKS` 规则。

---

## 5. 数据规范与配置契约

### 5.1 指标存储格式规范 (`metrics_YYYYMMDD.tsv`)
```tsv
#timestamp	cpu_usage_pct	mem_usage_pct	disk_usage_pct	net_rx_kbps	net_tx_kbps
1719705600	12.4	64.8	48.0	128.5	45.2
1719705660	15.1	65.0	48.0	340.2	112.8
```

### 5.2 全局配置文件规范 (`ops.conf`)
完整出厂模板见 [config/ops.conf.default](file:///ssd0/git/Ops-Monitor/config/ops.conf.default)（`lib/config_mgr.sh` 共受控管理 44 个白名单配置键）：
```ini
# ==============================================================================
# Ops-Monitor 生产配置文件 (权限必须为 0600)
# ==============================================================================

# --- 采集与保留策略 ---
COLLECT_INTERVAL=60                     # 采样周期 (秒)
RETENTION_DAYS=1                        # 本地分钟级指标保留天数
# ARCHIVE_DIR="/var/log/ops_archive"    # 归档目录 (为空则不归档直接删除)

# --- 主机告警阈值与防抖 ---
ALERT_CPU_THRESHOLD=85                  # CPU 告警阈值 (%)
ALERT_CPU_CONSECUTIVE=3                 # CPU 连续超限触发次数 (防抖)
ALERT_MEM_THRESHOLD=90                  # 内存告警阈值 (%)
ALERT_DISK_THRESHOLD=85                 # 磁盘主分区告警阈值 (%)
ALERT_NET_RX_THRESHOLD_MB=50            # 网络入站告警阈值 (MB/s, 0 关闭)
ALERT_NET_TX_THRESHOLD_MB=50            # 网络出站告警阈值 (MB/s, 0 关闭)
ALERT_NET_CONSECUTIVE=3                 # 网络流量连续超限次数
ALERT_COOLDOWN_MINUTES=30               # 告警抑制冷却周期 (分钟)

# --- Webhook 通信渠道 ---
WEBHOOK_SLACK_URL=""
WEBHOOK_DINGTALK_URL=""
WEBHOOK_DINGTALK_SECRET=""
WEBHOOK_FEISHU_URL=""
WEBHOOK_WECOM_URL=""

# --- 传统轻量服务探活兼容配置 ---
SERVICE_HEALTH_CHECKS=""
SERVICE_HEALTH_CONSECUTIVE=2
SERVICE_HEALTH_COOLDOWN_MINUTES=10
SERVICE_HEALTH_TIMEOUT_SECONDS=5

# --- 容器资源与三层深度自检配置 (API Spec v1.0) ---
ALERT_CONTAINER_MEM_THRESHOLD=80        # 容器内存预警阈值 (%)
SELF_CHECK_INTERVAL_SEC=60              # /internal/self-check 轮询周期 (秒)
PROBE_HTTP_TIMEOUT_SEC=5                # HTTP 探针超时 (秒)
CONTAINER_UNHEALTHY_PENDING=2           # 容器异常连续确认次数
SELF_CHECK_ERROR_PENDING=2              # 自检 error 连续确认次数
SELF_CHECK_DEGRADED_PENDING=3           # 自检 degraded 连续确认次数
RESOLVE_STABLE_COUNT=3                  # 故障恢复连续稳定确认次数
ALERT_REPEAT_BACKOFF_SEC="600,1800,3600,7200" # 阶梯防刷屏冷却 (秒)
ALERT_ESCALATE_BYPASS_COOLDOWN="true"   # 升级 CRITICAL 突破冷却立即告警
ENABLE_INHIBITION="true"                # 根因抑制开关
SEND_RESOLVED_ALERTS="true"             # 恢复通知开关
AUTO_RESTART_MAX_ATTEMPTS=3             # 单次故障最大自动重启次数
AUTO_RESTART_BACKOFF_SEC="10,20,40"     # 自动重启退避间隔 (秒)
FLAP_WINDOW_SEC=900                     # 震荡熔断统计窗口 (秒)
FLAP_MAX_RESTARTS=3                     # 窗口内重启上限触发熔断
FLAP_COOLDOWN_SEC=1800                  # 熔断冷却时长 (秒)
STARTUP_ALLOW_DEGRADED="true"           # verify 允许非关键降级放行并预警
STARTUP_HEALTH_WAIT_SEC=60              # verify 等待 /health 就绪超时 (秒)
STARTUP_SELF_CHECK_RETRIES=3            # verify 深度自检重试次数
STARTUP_RETRY_INTERVAL_SEC=10           # verify 重试间隔 (秒)
PREFLIGHT_MIN_FREE_DISK_MB=1024         # verify 前置最小磁盘空间 (MB)
PREFLIGHT_LOCAL_DB_WAIT_SEC=45          # verify 本机数据库端口等待超时 (秒)
DOCKER_SERVICE_LABEL=""                 # 自动发现未注册孤儿容器的 Label
ORPHAN_CONTAINER_ALERT="true"           # 未注册同标签容器告警开关
```

### 5.3 CLI 命令行规范全集
```text
用法: ops [选项] <子命令> [参数...]

本地监控与可视化:
  ops                     [默认] 启动全屏 TUI 实时性能看板 (支持 CPU/MEM 实时曲线)
  ops dashboard           同上
  ops history <cpu|mem|net>
                          以高精度 ASCII 坐标系绘制过去 24 小时的历史指标大图
  ops status              输出紧凑的单次健康体检报告 (适合 MOTD / 批量探测)

Docker 容器实时监控 (Docker Stats):
  ops docker, ops ps      [推荐] 实时查看所有 Docker 容器的 CPU、内存、I/O、Health 与自检状态快照
  ops docker -w, --live   启动动态实时刷新看板 (每 2 秒原位刷新，按 q 退出)

三层服务健康检查与自愈 (Service Health - API Spec v1.0):
  ops health, ops service [推荐] 查看三层健康大盘 (Docker + /health + /internal/self-check)
  ops health register --id <id> [--dir <path>] [--env <path>] [--container <name>] [--port <port>] [--auto-restart true|false] [--restart-mode auto|compose|docker|none]
                          注册容器化服务实例 (自动解析 .env 中的 PORT/CONTAINER/TOKEN)
  ops health verify <id> [--skip-preflight] [--no-alert] [--mode fast|full]
                          执行前置依赖检查 + /health + /internal/self-check 验真
  ops health silence <id> <秒|off>
                          设置/解除维护静默 (发布重启期间屏蔽告警与自动重启)
  ops health <list|logs|unregister>
                          管理已注册服务实例与查看容器日志

告警中心与极简控制 (Alert Center):
  ops alert, ops alert status
                          一条命令查看所有指标阈值、实时数值、状态机与服务启停状态
  ops alert set <指标> <数值>
                          极简修改告警阈值 (支持: cpu, mem, disk, rx, tx, cooldown, cmem)
  ops alert reset         一键恢复所有主机告警阈值为出厂默认值
  ops alert <start|stop|restart|enable|disable>
                          一键管理告警后台守护服务与开机自启
  ops alert test          一键向已配置的 Webhook 发送一条模拟告警卡片
  ops alert webhook <类型> <URL> [SECRET]
                          一键配置钉钉/飞书/企业微信/Slack 通知推送渠道

多服务器集群与一键切换 (SSH 多节点):
  ops switch, ops s       打开交互式服务器切换中心 (数字直达/一键换机)
  ops use <节点名称|local>
                          切换当前默认工作上下文 (后续所有命令默认指向该机)
  ops current             查看当前默认工作服务器
  ops update [--all | <名称>]
                          一键批量热升级所有/指定远程服务器上的 Ops-Monitor
  ops node import-ssh     一键从 ~/.ssh/config 自动发现并批量导入所有主机
  ops node add [名称] <目标/SSH命令>
                          注册远程服务器 (支持完整 SSH 连接命令)
  ops node list           列出所有已注册的远程服务器节点
  ops node status <名称>  远程探测并输出指定服务器的健康体检卡片
  ops node docker <名称>  远程查看指定服务器的 Docker 容器资源占用
  ops node health <名称> [args...]
                          远程查看或管理指定服务器的三层服务健康大盘
  ops node alert <名称> [args...]
                          远程查看或管理指定服务器的告警中心
  ops node history <名称> [cpu|mem|disk|net]
                          远程查看指定服务器的历史趋势大图
  ops node dashboard <名称>
                          通过 SSH 直接在终端打开远程服务器的实时监控看板
  ops node connect <名称>, ops ssh <名称>
                          一键 SSH 登录切换到指定远程服务器
  ops node deploy <名称>  一键向远程服务器自动安装/部署 Ops-Monitor 套件
  ops node uninstall <名称>
                          一键远程卸载指定服务器上的 Ops-Monitor 套件
  ops node remove <名称>  删除已注册的远程节点

配置管理 (服务端/本地复用):
  ops config              进入 TUI 交互式问答配置向导
  ops config list [--raw] 打印当前生效的所有配置项 (默认对 Webhook Secret 脱敏)
  ops config get <KEY>    获取指定配置项的当前值
  ops config set <KEY> <VAL>
                          修改指定配置项 (自动校验参数有效性)
  ops config export [-f <file> | --base64 | --template]
                          导出配置：支持文件、Base64 单行密文或脱敏模板
  ops config import [-f <file> | --base64 <str> | -]
                          导入配置：支持文件、Base64 字符串或标准输入流
  ops config test-alert   向当前启用的 Webhook 通道发送一条模拟告警卡片

生命周期与服务控制:
  ops archive --run       立即执行一次过期数据扫描与压缩归档
  ops daemon <start|stop|restart|status>
                          管理后台采集与告警守护进程

全局选项:
  -c, --config <path>     显式指定配置文件路径 (优先于默认配置)
  -h, --help              打印帮助信息
  -v, --version           打印套件版本信息
```

---

## 6. 异常处理、安全性与并发控制

### 6.1 并发冲突与锁机制 (Concurrency Control)
系统采用双文件描述符排他锁分离机制，防止数据写入锁与状态机更新锁互相阻塞：
- **数据写入/归档锁 (`fd 200` -> `ops_lock_acquire`)**：使用 `${OPS_LOCK_FILE}`（默认 `/var/run/ops-monitor.lock`），保护 TSV 写入与过期归档。
- **状态文件锁 (`fd 201` -> `ops_state_lock_acquire`)**：支持可重入深度计数（`_OPS_STATE_LOCK_DEPTH`），分别保护 `alert.state.lock` 与 `service_health.state.lock` 的原子读写，并用复合块 `{ exec 200>...; } 2>/dev/null` 隔离重定向，避免污染全局 `stderr`。

### 6.2 安全加固与凭据保护
- **权限沙箱**：安装脚本与运行时自动对 `ops.conf`、`services.d/*.conf`、`alert.state`、`service_health.state`、`nodes.conf` 执行 `chmod 0600`，`services.d/` 目录保持 `0700`。
- **零明文密钥与防命令行泄露**：`services.d/*.conf` 不存储明文 `INTERNAL_HEALTH_TOKEN`，运行时安全解析 `.env`（禁止 `eval`/`source`）并通过 `curl -K -` 标准输入传递 `X-Internal-Health-Token`，防止 Token 暴露在 `ps` 进程参数中。
- **命令注入防御**：配置导入解析模块严格禁止 `eval` 执行，仅通过 44 项白名单键值校验与参数清洗；新版与兼容路径服务自愈引擎均已彻底消除 `eval`。
- **非 root 降级运行**：若非 root 用户执行 `ops`，系统自动将配置、数据与运行目录平滑降级至 `~/.config/ops-monitor/`、`~/.local/share/ops-monitor/` 与 `${XDG_RUNTIME_DIR:-/tmp}/ops-monitor-${UID}/`。

### 6.3 网络容灾与超时隔离
所有 Webhook 请求均设置强超时约束：`curl --connect-timeout 3 --max-time 5 -s -f`，避免因网络抖动或目标网关阻塞挂起后台采集主线程。

---

## 7. 部署模型与守护进程

### 7.1 Systemd 模式
```ini
# /etc/systemd/system/ops-daemon.service
[Unit]
Description=Ops-Monitor Metrics Collection and Alerting Daemon
Documentation=https://github.com/xzsean666/Ops-Monitor
After=network.target

[Service]
Type=simple
ExecStart=/opt/ops-monitor/ops.sh daemon-run
Restart=always
RestartSec=10s
StandardOutput=null
StandardError=journal
LimitNOFILE=65535
TimeoutStopSec=15

[Install]
WantedBy=multi-user.target
```

### 7.2 Crontab / 降级 PID 模式 (适用于 Docker / 无 Systemd 容器环境)
在不支持 Systemd 的精简系统上，`ops daemon start` 自动降级为 `nohup bash /opt/ops-monitor/ops.sh daemon-run` 后台进程跟踪（PID 文件位于 `${OPS_RUN_DIR}/ops-daemon.pid`），也可配置标准 Crontab 单步调度：
```cron
* * * * * /opt/ops-monitor/ops.sh cron-run
```
