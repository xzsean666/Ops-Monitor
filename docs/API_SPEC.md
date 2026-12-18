# 通用后端健康与深度自检 API 规范 (Self-Check API Specification v1.0)

> **适用范围**：本规范定义 Ops-Monitor（`ops health` / `ops-daemon`）与任意容器化或宿主机后端服务之间的标准通信契约，并与 `ops/guardian` 体系完全统一。  
> 任何语言/框架（Node.js、Go、Python、Java、Rust 等）只要按本规范实现 `GET /health` 与 `GET /internal/self-check`，即可零修改接入 Ops-Monitor 的三层巡检、发布验真与自动自愈体系。

---

## 一、端点总览

| 端点 | 用途 | 鉴权要求 | 调用方 |
| :--- | :--- | :--- | :--- |
| `GET /health` | 轻量存活探活（Liveness） | 免鉴权（不返回任何敏感或内部细节） | Docker `HEALTHCHECK`、`ops health`、`ops health verify`、`ops-daemon` |
| `GET /internal/self-check` | 深度依赖自检（Readiness & External Keys） | **必须鉴权**（Token + 内网/回环 IP 限制） | `ops health`、`ops health verify`、`ops-daemon` |

---

## 二、轻量存活接口：`GET /health`

- **要求**：必须在 `< 100ms` 内返回，**禁止**连接外部第三方 API 或执行重 SQL。
- **成功响应**：`HTTP 200 OK`
  ```json
  {
    "status": "ok",
    "timestamp": "2026-12-09T10:00:00.000Z"
  }
  ```
  > 兼容 `{"healthy": true}`，凡返回 `HTTP 2xx` 即判定进程端口存活。

---

## 三、深度自检接口：`GET /internal/self-check`

### 3.1 请求参数与请求头

- **Query 参数**：
  - `mode`：`fast`（默认，高频巡检使用，允许命中探针缓存） | `full`（启动/发布验真使用，强制刷新关键依赖与外部探针，仍受最小防抖间隔保护）
  - `strict`：`false`（默认，`degraded` 返回 `HTTP 200`） | `true`（`degraded` 也返回 `HTTP 503`）
  - `force`：`false`（默认） | `true`（跳过探针级缓存，强制实时执行）
- **鉴权请求头（二选一）**：
  - `X-Internal-Health-Token: <INTERNAL_HEALTH_TOKEN>`（推荐，Ops-Monitor 默认发送此头）
  - `Authorization: Bearer <INTERNAL_HEALTH_TOKEN>`

### 3.2 安全铁律（必须遵守）

1. **Fail-Closed 鉴权**：服务端必须使用恒定时间比对（`timingSafeEqual`）；若 `INTERNAL_HEALTH_TOKEN` 未配置或仍为占位符，必须拒绝请求并返回 `HTTP 503`。
2. **网络收敛**：默认仅允许回环与内网来源（`127.0.0.1,::1,10.0.0.0/8,172.16.0.0/12,192.168.0.0/16`），可通过 `INTERNAL_HEALTH_ALLOWED_IPS` 显式覆盖。
3. **零密钥泄漏**：响应体中**严禁出现**任何 API Key、Secret、密码、Cookie、私钥或带凭证 URL；所有异常文本必须经过脱敏正则清洗并截断。
4. **独立超时与防限流缓存**：每个外部探针必须设置独立超时（建议 `4~6s`）并用并发隔离执行；付费或有限流（Rate Limit）的第三方 API 建议缓存 `300s~600s`。

### 3.3 HTTP 状态码语义

| HTTP 状态码 | 含义 | Ops-Monitor 处理逻辑 |
| :---: | :--- | :--- |
| `200` | `overallStatus` 为 `ok` 或 `degraded`（非 `strict`） | 若为 `ok` 直接放行；若为 `degraded` 在 `verify` 时放行并发预警，在巡检时触发 `WARNING` |
| `503` | `overallStatus` 为 `error`（或 `strict=true` 时的 `degraded`），或 Token 未配置 | 判定验真/自检失败，按 `criticality` 触发重试或故障告警 |
| `401` | Token 缺失或无效 | 立即上报配置/鉴权错误 |
| `403` | 客户端 IP 不在白名单 | 立即上报访问控制错误 |

### 3.4 响应 JSON Schema (`schemaVersion: "1.0"`)

```json
{
  "schemaVersion": "1.0",
  "overallStatus": "ok",
  "mode": "full",
  "timestamp": "2026-12-09T10:00:00.000Z",
  "service": {
    "name": "my-backend-service",
    "stage": "production",
    "version": "1.0.0",
    "uptimeSec": 3600
  },
  "summary": {
    "total": 4,
    "ok": 3,
    "degraded": 0,
    "error": 0,
    "skipped": 1
  },
  "checks": {
    "database": {
      "name": "database",
      "category": "database",
      "criticality": "critical",
      "status": "ok",
      "latencyMs": 4,
      "cached": false,
      "checkedAt": "2026-12-09T10:00:00.000Z",
      "message": "Database connection healthy"
    },
    "external_api": {
      "name": "external_api",
      "category": "external_api",
      "criticality": "non_critical",
      "status": "skipped",
      "latencyMs": 0,
      "cached": false,
      "checkedAt": "2026-12-09T10:00:00.000Z",
      "message": "Probe disabled or not configured"
    }
  }
}
```

### 3.5 字段判定规范

- **`criticality`**：
  - `critical`：关键强依赖（数据库、核心配置、主节点/调度器）。任一项为 `error` 时，`overallStatus` 必须为 `"error"`。
  - `non_critical`：可降级依赖（第三方数据源、辅助存储、非阻断外链）。其为 `degraded` 或 `error` 时，`overallStatus` 应为 `"degraded"`（除非全系统无其他问题才为 `"ok"`）。
- **`status`**：
  - `"ok"`：完全正常。
  - `"degraded"`：非致命降级（如第三方限流 `429`、临时超时）。
  - `"error"`：明确故障（如 DB 断连、外部 API Key 返回 `401/403` 失效、关键配置缺失）。
  - `"skipped"`：功能已通过环境变量显式禁用或未启用，不计入故障。

---

## 四、在 Ops-Monitor 中的三层巡检接入方式

### 4.1 方式一：注册标准化实例（推荐）

```bash
# 基于项目目录与 .env 自动提取 PORT、BACKEND_CONTAINER_NAME/CONTAINER_NAME、STAGE、CHAIN、INTERNAL_HEALTH_TOKEN 等信息
ops health register --id prod --dir /app/my-project --env .env

# 或直接指定容器名与端口（免项目目录）
ops health register --id api --container my-api --port 4000 --env /app/.env

# 完整选项示例（自定义重启策略、自检地址与告警前缀）
ops health register --id stag \
  --dir /app/my-project --env .env.staging \
  --container my-api-stag --service backend --port 4001 \
  --auto-restart true --restart-mode compose \
  --prefix "[STAGING | my-api]"
```

**常用运维与验真命令**：
- `ops health verify <id> [--skip-preflight] [--no-alert] [--mode fast|full]`：
  依次执行前置依赖检查（Docker Daemon、最小磁盘空间 `PREFLIGHT_MIN_FREE_DISK_MB`、从 `.env` 解析 `DATABASE_URL` 检查本机 PostgreSQL/MySQL/Redis/MongoDB 端口就绪）+ `/health` 轮询 + `/internal/self-check?mode=full` 多轮验真（`401`/`403` 立即失败不重试，`degraded` 依据 `STARTUP_ALLOW_DEGRADED` 放行并发 `WARNING`）。
- `ops health` / `ops service`：查看三层综合状态大盘（Docker 状态、`/health` 延迟、深度自检探针详情、熔断与静默状态）。
- `ops health silence <id> <秒|off>`：发布/重启期间设置维护静默，屏蔽误告警与自动重启。
- `ops health <list|logs|unregister>`：查看已注册实例（`0600` 权限，零明文 Token 落盘）、查看容器日志或注销实例。
- `ops docker`：容器资源看板同步联动展示各容器 `HEALTH` 状态、重启次数（`!` 表示曾触发 `OOMKilled`）与注册服务 `API/SC` 结果。

**高阶防护机制（在 `ops.conf` 中配置）**：
- **容器内存防 OOM 预警**：`ALERT_CONTAINER_MEM_THRESHOLD=80`（通过 `docker stats` 监控单容器内存占比，提前捕捉 V8 堆内存或容器 OOM 风险）。
- **根因抑制与防震荡熔断**：`ENABLE_INHIBITION="true"`（Docker/容器异常抑制衍生接口告警，`database` error 抑制 `scheduler` 告警）；`FLAP_WINDOW_SEC=900` / `FLAP_MAX_RESTARTS=3` / `FLAP_COOLDOWN_SEC=1800`（防止容器崩溃重启死循环）。
- **未注册孤儿容器发现**：配置 `DOCKER_SERVICE_LABEL="app=my-backend"` 且 `ORPHAN_CONTAINER_ALERT="true"` 时，自动发现并预警同标签但未注册至 `services.d` 的孤儿容器。

### 4.2 方式二：兼容传统 `SERVICE_HEALTH_CHECKS` 配置

在 `ops.conf` 中继续支持原有的管道格式配置作为轻量 `/health` 探活与自愈规则：
```ini
SERVICE_HEALTH_CHECKS="My-API|http://127.0.0.1:4000/health|docker restart my-api"
```
若需接入 `/internal/self-check` 深度自检，推荐使用方式一 `ops health register`。
