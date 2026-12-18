# Ops-Monitor AI 技能与运维操作指南 (Agent Skill)

本文档是为 AI 工程代理（Engineering Agent / Assistant）编写的专用技能手册，指导 AI 如何正确、安全、高效地使用 **Ops-Monitor** 轻量级系统监控与多服务器运维套件。涵盖安装检测、本地监控、远程多节点纳管、远程部署、Docker 容器实时监控以及 Docker 业务服务自愈与告警配置。

---

## 1. 技能定位与核心原则

### 1.1 项目特性
- **零外部运行时依赖**：原生纯 POSIX/Bash 实现，无需 Python/Node.js/Go 等环境，极低 CPU/内存开销。
- **非侵入式探测**：核心指标（CPU、内存、磁盘、网络）直接解析 Linux `/proc` 文件系统与标准系统工具。
- **全生命周期自愈**：结合 HTTP 探活与 Docker 容器生命周期状态（崩溃、退出、OOMKilled）联动自愈。
- **统一集群路由**：支持 SSH 多节点管理与上下文自动切换（Context Switching）。

### 1.2 AI Agent 交互重要规范
> [!IMPORTANT]
> 1. **避免交互式阻塞命令**：在后台无 TTY 或非交互会话中，**严禁**调用全屏 TUI 阻塞命令（如 `ops`、`ops dashboard`、`ops docker -w`、`ops switch` 等）。AI 应优先使用**单次快照命令**（如 `ops status`、`ops docker`、`ops health`、`ops alert status`）。
> 2. **权限隔离**：修改配置文件 `/etc/ops-monitor/ops.conf` 或控制 Systemd 服务需要 `root` / `sudo` 权限；默认配置文件权限必须为 `0600`。
> 3. **上下文感知**：调用 `ops status` 等命令前，注意当前上下文是否被切换到远程节点（通过 `ops current` 确认）。

---

## 2. 环境与安装状态检测指南

在执行任何监控操作前，AI 应按以下顺序检测本机或远程的目标环境状态：

### 2.1 检测命令清单
```bash
# 1. 检查 CLI 是否在 PATH 中
command -v ops || which ops

# 2. 检查程序部署目录
ls -la /opt/ops-monitor/ops.sh 2>/dev/null

# 3. 检查系统配置文件与数据目录
ls -la /etc/ops-monitor/ops.conf 2>/dev/null
ls -la /var/log/ops-monitor/ 2>/dev/null

# 4. 检查后台采集守护进程 (Systemd)
systemctl is-active ops-daemon 2>/dev/null || systemctl status ops-daemon --no-pager 2>/dev/null
```

### 2.2 状态判定矩阵
| 检测结果 | 当前状态 | AI 推荐应对动作 |
| :--- | :--- | :--- |
| `ops` 存在且 `ops-daemon` active | **已安装且正常运行** | 直接使用 `ops status` / `ops docker` 执行巡检 |
| `ops` 存在但 `ops-daemon` inactive | **已安装但服务停止** | 运行 `sudo systemctl start ops-daemon` 启动守护进程 |
| `ops` 未安装，但在源码目录 (`ops.sh` 存在) | **源码就绪未安装** | 执行安装（见第 3 节）或使用 `./ops.sh <cmd>` |
| 仅残留 `/etc/ops-monitor/ops.conf` | **历史残留配置** | 安装时可直接继承已有配置 |

---

## 3. 安装、部署与卸载方法

### 3.1 本机生产级安装 (推荐)
适用于正式环境，部署至 `/opt/ops-monitor` 并注册全局命令及 Systemd 守护进程：
```bash
# 在源码仓库目录下执行:
sudo bash install.sh

# 验证安装:
ops --version
sudo systemctl status ops-daemon
```

### 3.2 本机开发热更新软链接 (link.sh)
适用于调试修改代码，无需重复安装，直接软链接当前仓库源码：
```bash
# Root 模式: 软链接至 /usr/local/bin/ops
sudo bash link.sh

# 非 Root 模式: 软链接至 ~/.local/bin/ops
bash link.sh

# 移除软链接:
bash link.sh --unlink
```

### 3.3 卸载清理
```bash
# 保留配置文件与历史数据卸载:
sudo bash uninstall.sh

# 彻底清除 (连带 /etc/ops-monitor 和 /var/log/ops-monitor):
sudo bash uninstall.sh --purge
```

---

## 4. 单机核心操作手册 (AI 常用命令)

当本地已安装 `ops`（或使用 `./ops.sh`）时，AI 可以使用以下命令进行系统巡检与管理：

### 4.1 系统指标与健康体检
```bash
# [推荐] 输出紧凑的单次健康体检卡片 (CPU/内存/磁盘/网络/负载/进程 Top)
ops status

# 查看过去 24 小时 ASCII 高精度趋势大图
ops history cpu
ops history mem
ops history disk
ops history net
```

### 4.2 Docker 容器资源监控
```bash
# [推荐] 输出当前所有容器的资源快照 (CONTAINER ID/NAME, STATUS, CPU %, MEM %, NET I/O, BLOCK I/O, PIDS)
ops docker
# (快捷别名: ops ps)

# 人类交互实时动态刷新模式 (按 q 退出，AI 在非交互会话中不要使用):
# ops docker -w
```

### 4.3 三层服务健康探活、发布验真与自愈 (`ops health`)
```bash
# [推荐] 实时探测并展示三层健康大盘 (Docker 容器 + /health + /internal/self-check)
ops health
# (快捷别名: ops service)

# 注册容器化后端服务实例 (自动解析 .env 中的 PORT / CONTAINER_NAME / INTERNAL_HEALTH_TOKEN)
ops health register --id prod --dir /app/my-project --env .env

# 上线/重启后执行前置检查 + /health + /internal/self-check?mode=full 验真
ops health verify prod

# 维护期间设置/解除静默 (屏蔽告警与自动重启，避免误重启)
ops health silence prod 300
ops health silence prod off

# 查看已注册实例与容器最新日志
ops health list
ops health logs prod 50
```
> 完整接入契约详见 [API_SPEC.md](API_SPEC.md)。

### 4.4 告警中心与阈值管理
```bash
# [推荐] 查看所有告警指标当前值、阈值、防抖计数与 Webhook 启用状态
ops alert status
# (快捷别名: ops alert)

# 动态修改告警阈值:
ops alert set cpu 90              # CPU 阈值调整为 90%
ops alert set mem 85              # 内存阈值调整为 85%
ops alert set disk 90             # 磁盘阈值调整为 90%
ops alert set rx 100              # 网络入站带宽阈值 100 MB/s
ops alert set cooldown 15         # 告警冷却时间调整为 15 分钟

# 配置 Webhook 推送渠道:
ops alert webhook dingtalk "https://oapi.dingtalk.com/robot/send?access_token=xxxx"
ops alert webhook feishu "https://open.feishu.cn/open-apis/bot/v2/hook/xxxx"
ops alert webhook wecom "https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=xxxx"
ops alert webhook slack "https://hooks.slack.com/services/xxxx"

# 测试告警通道连通性:
ops alert test
```

### 4.5 守护进程控制
```bash
# 启动 / 停止 / 重启告警与采集后台守护进程:
ops daemon start
ops daemon stop
ops daemon restart
ops daemon status

# 或使用标准 systemctl:
sudo systemctl restart ops-daemon
```

---

## 5. 多节点与远程服务器操作指南

Ops-Monitor 具备免 Agent（本地 SSH 驱动）或自驱 Agent 的多节点纳管能力。

### 5.1 节点注册与管理
```bash
# 1. 注册远程服务器节点:
# 语法: ops node add <节点名称> <SSH连接参数>
ops node add web-prod "root@192.168.1.100 -p 22"
ops node add db-node "ssh -i /path/to/id_rsa ubuntu@10.0.0.5"

# 智能解析 (省略名称，自动提取主机名/IP):
ops node add "root@192.168.1.100"

# 2. 从本地 ~/.ssh/config 批量自动扫描导入:
ops node import-ssh

# 3. 查看所有已注册节点列表:
ops node list

# 4. 删除节点:
ops node remove web-prod
```

### 5.2 远程一键部署 (Remote Deploy)
通过本地 CLI 一键向远程服务器安装 Ops-Monitor：
```bash
# 自动通过 SSH 推送安装包或运行一键安装自举脚本:
ops node deploy web-prod

# 远程热升级 Ops-Monitor 至最新版本:
ops update web-prod

# 批量热升级所有已注册的远程节点:
ops update --all
```

### 5.3 针对远程节点的精准操作
无需登录远程服务器，本地直接获取远程指标：
```bash
# 1. 查看远程服务器健康体检:
ops node status web-prod

# 2. 查看远程服务器上的 Docker 容器状态与资源快照:
ops node docker web-prod

# 3. 查看远程服务器告警中心状态:
ops node alert web-prod

# 4. 查看远程服务器三层服务健康大盘 (支持子命令如 verify/list/logs):
ops node health web-prod

# 5. 查看远程服务器历史指标图表:
ops node history web-prod cpu

# 6. 打开远程服务器的实时交互看板 (需要 TTY):
ops web-prod
# 或 ops node dashboard web-prod

# 7. 一键 SSH 登录到远程节点:
ops ssh web-prod
```

### 5.4 上下文切换机制 (Context Switch)
设置当前活动服务器后，所有日常命令将自动无缝路由至目标服务器：
```bash
# 查看当前工作上下文:
ops current

# 将默认工作上下文切换至远程服务器:
ops use web-prod

# 切换后，以下命令将直接作用于 web-prod:
ops status          # 输出 web-prod 的体检卡片
ops docker          # 输出 web-prod 的 Docker 容器资源
ops alert           # 输出 web-prod 的告警状态

# 切回本地服务器:
ops use local
```

---

## 6. Docker 后端服务三层预警、自愈与保活实战

Ops-Monitor 提供两套 Docker 后端服务监控与自愈接入方案：**推荐的三层深度自检模式（`ops health register`）**与**传统轻量探活兼容模式（`SERVICE_HEALTH_CHECKS`）**。

### 6.1 工作原理流程（三层巡检 + 根因抑制 + 防震荡熔断）
```mermaid
flowchart TD
    A["定时巡检 (ops_service_health_evaluate_all)"] --> B["Layer 0/1: Docker Daemon & docker inspect"]
    B -->|容器停止/Exited/OOMKilled/Unhealthy| C{"是否处于维护静默 (silence)?"}
    C -->|否| D["触发容器告警 + 退避自动重启 (受 FLAP_MAX_RESTARTS 熔断保护)"]
    D --> E["根因抑制: 屏蔽该实例 /health 与 self-check 衍生告警"]
    B -->|容器 Running| F["Layer 2: GET /health 轻量探活"]
    F -->|失败| G["进入 PENDING 防抖 -> FIRING 告警 (并抑制 Layer 3)"]
    F -->|HTTP 2xx| H["Layer 3: GET /internal/self-check?mode=fast (纯 AWK 解析)"]
    H -->|database error| I["CRITICAL 告警 (并抑制 scheduler 衍生告警)"]
    H -->|degraded / 非关键异常| J["WARNING 预警 (按阶梯退避冷却防刷屏)"]
    H -->|全部正常| K["连续 RESOLVE_STABLE_COUNT 次正常后发送恢复通知"]
    A --> L["容器内存防 OOM 巡检 (docker stats vs ALERT_CONTAINER_MEM_THRESHOLD)"]
```

### 6.2 方式一：三层深度自检与预警接入（推荐）
1. **注册容器化服务实例**（配置文件自动落盘为 `0600` 权限的 `/etc/ops-monitor/services.d/<id>.conf`，不存储明文 `INTERNAL_HEALTH_TOKEN`）：
   ```bash
   # 从项目目录与 .env 自动提取 PORT / CONTAINER_NAME / INTERNAL_HEALTH_TOKEN
   ops health register --id prod --dir /app/my-backend --env .env

   # 查看已注册实例
   ops health list
   ```
2. **上线/重启后执行发布验真**：
   ```bash
   # 执行前置检查 (Docker/磁盘/本机数据库端口) + /health 轮询 + /internal/self-check?mode=full
   ops health verify prod
   ```
3. **发布或维护期间临时静默（防止误重启）**：
   ```bash
   ops health silence prod 300    # 静默 300 秒
   ops health silence prod off    # 提前解除静默
   ```
4. **开启容器内存防 OOM 预警与 Webhook 通道**（`/etc/ops-monitor/ops.conf`）：
   ```ini
   WEBHOOK_FEISHU_URL="https://open.feishu.cn/open-apis/bot/v2/hook/xxxxxxxx"
   ALERT_CONTAINER_MEM_THRESHOLD=80
   ENABLE_INHIBITION="true"
   FLAP_WINDOW_SEC=900
   FLAP_MAX_RESTARTS=3
   FLAP_COOLDOWN_SEC=1800
   ```

### 6.3 方式二：传统轻量探活规则（向后兼容 `SERVICE_HEALTH_CHECKS`）
对于暂未接入 `/internal/self-check` 的容器或宿主机服务，可直接在 `/etc/ops-monitor/ops.conf` 中配置管道规则：
```ini
# 格式规范: 服务名|探活URL|重启自愈命令(可选)|连续失败次数(可选)|冷却分钟(可选)|超时秒(可选)
# 多个服务使用分号 ; 或换行分隔
SERVICE_HEALTH_CHECKS="AstarFi-Backend|http://127.0.0.1:10101/health|docker restart astar-fi-backend-v2-stag|2|10|5; WebApp-Nginx|http://127.0.0.1:80/ping|docker restart my-nginx|1|5|3"

SERVICE_HEALTH_CONSECUTIVE=2             # 默认连续探测失败次数 (防抖)
SERVICE_HEALTH_COOLDOWN_MINUTES=10       # 默认自愈与告警冷却时长 (分钟)
SERVICE_HEALTH_TIMEOUT_SECONDS=5         # 默认 HTTP 请求超时 (秒)
```

### 6.4 针对远程服务器配置与验证
```bash
# 1. 确保远程节点已部署 Ops-Monitor
ops node deploy web-prod

# 2. 切换上下文或通过 ops node health 远程操作
ops use web-prod
ops health register --id prod --dir /app/my-backend --env .env
ops health verify prod
ops health
ops alert status
ops use local
```

---

## 7. AI Agent 快速故障排查决策树

遇到故障或用户求助时，AI 建议按照以下流程执行：

```
收到排查任务
│
├── 1. 确认目标是本地还是远程?
│    ├── 远程: 运行 ops node list 确认是否存在 -> ops use <node> 或带参数执行
│    └── 本地: 确认 ops current 为 local
│
├── 2. 检查主机全局资源
│    └── 运行 ops status 查看 CPU、内存、磁盘根目录、网络流量与负载
│
├── 3. 检查容器状态
│    └── 运行 ops docker 查看所有容器是否正常 Up，是否存在高 CPU 或高内存容器
│
├── 4. 检查三层服务健康与日志
│    └── 运行 ops health 检查三层探活状态，运行 ops health logs [id] 查看容器日志，或 ops health verify <id> 验真
│
├── 5. 检查告警与自愈状态日志
│    └── 查看 /var/log/ops-monitor/state/alert.state、service_health.state 与 journalctl -u ops-daemon -n 100
│
└── 6. 报告结论与建议自愈措施
```
