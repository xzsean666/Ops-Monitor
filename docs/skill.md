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

# 4. 查看远程服务器历史指标图表:
ops node history web-prod cpu

# 5. 打开远程服务器的实时交互看板 (需要 TTY):
ops web-prod
# 或 ops node dashboard web-prod

# 6. 一键 SSH 登录到远程节点:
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

## 6. Docker 容器自愈保活与告警配置实战

这是 Ops-Monitor 最强大的运维特性之一：**针对关键 Docker 业务容器，结合 HTTP 端点探活 + 容器异常状态机（退出/崩溃/OOM）识别 + 自动执行自愈命令 + Webhook 报警与恢复通知**。

### 6.1 工作原理流程
```mermaid
flowchart TD
    A["定时探测任务 (collect_loop)"] --> B["HTTP 探活 (curl GET)"]
    B -->|HTTP 200/3xx 正常| C["恢复判定: 若此前处于故障，发送恢复通知"]
    B -->|连接超时 / HTTP 异常| D["智能检查容器状态 (docker inspect)"]
    D --> E{"是否配置了 docker restart/start?"}
    E -->|是| F["解析 State.Status, ExitCode, OOMKilled"]
    E -->|否| G["记录 HTTP 探测失败"]
    F -->|exited / dead / OOMKilled| H["直接判定致命故障 (绕过防抖)"]
    F -->|running 但无响应| I["进入连续失败防抖计数 (SUSPECTED)"]
    G --> I
    I -->|连续失败达到阈值| H
    H --> J["触发 Webhook 告警 (附带 ExitCode/OOM 原因)"]
    J --> K["执行自愈命令 (如 docker restart <name>)"]
    K --> L["进入静默冷却周期 (COOLDOWN 防抖)"]
```

### 6.2 配置文件规范 (`/etc/ops-monitor/ops.conf`)
编辑配置文件以启用容器保活与报警：
```ini
# ==============================================================================
# /etc/ops-monitor/ops.conf 核心配置片段
# ==============================================================================

# 1. 配置 Webhook 报警通道 (至少配置一项)
WEBHOOK_FEISHU_URL="https://open.feishu.cn/open-apis/bot/v2/hook/xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx"
WEBHOOK_DINGTALK_URL="https://oapi.dingtalk.com/robot/send?access_token=xxxx"
WEBHOOK_DINGTALK_SECRET=""
WEBHOOK_WECOM_URL="https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=xxxx"
WEBHOOK_SLACK_URL="https://hooks.slack.com/services/xxxx"

# 2. 容器内存超限阈值告警 (防 V8 堆内存 / 容器隐式 OOM 盲区)
ALERT_CONTAINER_MEM_THRESHOLD=80

# 3. 业务服务健康探测与 Docker 自愈保活规则
# 格式规范: 服务名|探活URL|重启自愈命令(可选)|连续失败次数(可选)|冷却分钟(可选)|超时秒(可选)
# 多个服务使用分号 ; 或换行分隔
SERVICE_HEALTH_CHECKS="AstarFi-Backend|http://127.0.0.1:10101/health|docker restart astar-fi-backend-v2-stag|2|10|5; WebApp-Nginx|http://127.0.0.1:80/ping|docker restart my-nginx|1|5|3"

# 全局默认参数 (当规则未单独指定时生效)
SERVICE_HEALTH_CONSECUTIVE=2             # 连续探测失败次数才触发告警 (防抖)
SERVICE_HEALTH_COOLDOWN_MINUTES=10       # 自愈后抑制重复告警的静默时长 (分钟)
SERVICE_HEALTH_TIMEOUT_SECONDS=5         # 单次 HTTP 请求超时 (秒)
```

### 6.3 针对远程服务器配置 Docker 保活的操作步骤
若要为远程服务器 `web-prod` 配置 Docker 保活报警：

1. **步骤一：确认远程节点已部署 Ops-Monitor**
   ```bash
   ops node deploy web-prod
   ```

2. **步骤二：配置远程机器的 `/etc/ops-monitor/ops.conf`**
   通过 SSH 写入或修改远程配置：
   ```bash
   ssh root@web-prod "cat << 'EOF' >> /etc/ops-monitor/ops.conf

   # Docker 保活配置
   WEBHOOK_FEISHU_URL=\"https://open.feishu.cn/open-apis/bot/v2/hook/xxxx\"
   SERVICE_HEALTH_CHECKS=\"MyContainer|http://127.0.0.1:8080/health|docker restart my-container-name|2|10|5\"
   ALERT_CONTAINER_MEM_THRESHOLD=85
   EOF
   chmod 0600 /etc/ops-monitor/ops.conf
   systemctl restart ops-daemon
   "
   ```

3. **步骤三：验证探活与自愈规则**
   ```bash
   # 查看远程服务的健康状态:
   ops node status web-prod
   # 或进入远程上下文检查:
   ops use web-prod
   ops health
   ops alert status
   ops use local
   ```

4. **步骤四：自愈测试与演练 (模拟故障)**
   ```bash
   # 模拟停止该容器:
   ssh root@web-prod "docker stop my-container-name"

   # 手动触发一次探测或等待后台采集周期 (默认 60s):
   # Ops-Monitor 将检测到容器处于 exited 状态，立即发送告警并执行 docker restart my-container-name 自愈！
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
├── 4. 检查服务健康探活
│    └── 运行 ops health 检查 HTTP 端点返回值
│
├── 5. 检查告警与自愈日志
│    └── 运行 cat /var/log/ops-monitor/ops-alert.log 或 ops-daemon.log
│
└── 6. 报告结论与建议自愈措施
```
