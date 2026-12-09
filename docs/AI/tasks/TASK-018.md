# TASK-018: 自动化测试、打包兼容与文档收尾

## 1. 任务背景与目标
验证全量自动化测试、Debian `.deb` 打包产物完整性及系统架构/决策文档同步更新。

## 2. 交付与功能清单
1. **测试套件**：集成 `test_self_check.sh`、`test_service_registry.sh` 并扩展 `test_docker.sh`、`test_service_health.sh` 至 `tests/run_tests.sh`（共 15 个套件）。
2. **安装与打包脚本**：更新 `debian/postinst` 与 `install.sh`，自动初始化 `0700` 权限 `/etc/ops-monitor/services.d` 目录，确认 `build-deb.sh` 包含新增库文件。
3. **架构文档**：更新 `docs/AI/ARCHITECTURE.md`、`docs/AI/DECISIONS.md`（新增 ADR-008）、`docs/AI/TASK_INDEX.md`、`docs/AI/SESSION_STATE.md`。

## 3. 验收标准
- [x] `bash tests/run_tests.sh` 15 个测试套件 100% PASS。
- [x] `dist/ops-monitor_1.0.0_all.deb` 构建成功且包内包含 `lib/self_check.sh` 与 `lib/service_registry.sh`。
