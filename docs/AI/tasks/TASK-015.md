# TASK-015: 容器化服务注册中心与配置体系升级

## 1. 任务背景与目标
提供标准化的容器服务实例注册与隔离管理，支持从项目目录 `.env` 自动提取端口、容器名、Stage/Chain 与鉴权 Token 引用，并扩展全局配置白名单。

## 2. 交付与功能清单
1. **`lib/service_registry.sh`**：
   - `ops_registry_register`：支持 `--id`、`--dir`、`--env`、`--container`、`--port` 等参数，端口/容器冲突校验，生成 `0600` 权限 `${OPS_CONFIG_DIR}/services.d/<id>.conf`（不落盘明文 Token）。
   - `ops_registry_unregister`、`ops_registry_list`、`ops_registry_find_by_container`、`ops_registry_resolve_token`。
2. **`lib/config_mgr.sh` 与 `config/ops.conf.default`**：
   - 扩展三层自检、根因抑制、退避冷却、防震荡熔断、验真及孤儿容器白名单键与参数校验。
3. **单元测试 `tests/test_service_registry.sh`**：验证自动提取、0600 权限、零明文密钥落盘及端口/容器冲突拦截。

## 3. 验收标准
- [x] 实例配置文件权限保持 `0600` 且不包含明文 `INTERNAL_HEALTH_TOKEN`。
- [x] `tests/test_service_registry.sh` 与 `tests/test_config_mgr.sh` 全部 PASS。
