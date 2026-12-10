#!/bin/sh
# ==============================================================================
# /etc/profile.d/ops-prompt.sh: Ops-Monitor SSH 交互登录感知与提示探针
# 严格保证非交互 (SCP/SFTP/rsync/批处理) 100% 静默，兼容 POSIX sh / bash / zsh
# ==============================================================================

# 1. 严格检查交互式终端 (必须有 TTY 输入和输出，且非哑终端)
if [ ! -t 0 ] || [ ! -t 1 ] || [ "${TERM:-dumb}" = "dumb" ]; then
    return 0 2>/dev/null || exit 0
fi

# 2. 检查用户永久忽略标记 (~/.ops_ignore)
if [ -f "$HOME/.ops_ignore" ]; then
    return 0 2>/dev/null || exit 0
fi

# 3. 检查 Ops-Monitor 是否已安装
if command -v ops >/dev/null 2>&1 || [ -x "/opt/ops-monitor/ops.sh" ] || [ -x "/usr/local/bin/ops" ]; then
    # 已安装：打印快捷使用提示
    printf '\033[36m💡 [Ops-Monitor]\033[0m 输入 \033[1m\033[32mops\033[0m 查看系统实时看板，输入 \033[1m\033[32mops status\033[0m 查看健康体检。\n'
else
    # 未安装：仅在交互式登录时提示自举引导
    printf '\033[33m⚡ [Ops-Monitor]\033[0m 检测到本机未安装轻量级监控套件 Ops-Monitor。\n'
    printf '是否现在一键安装？[y/N/ignore]: '
    read -r choice || choice="n"
    case "${choice}" in
        y|Y|yes|YES)
            if command -v curl >/dev/null 2>&1; then
                printf '正在拉取安装脚本...\n'
                curl -fsSL https://raw.githubusercontent.com/xzsean666/Ops-Monitor/main/install.sh | bash 2>/dev/null || printf '安装未完成。\n'
            fi
            ;;
        ignore|IGNORE)
            touch "$HOME/.ops_ignore"
            printf '已设置永久忽略登录提示 (可通过删除 ~/.ops_ignore 恢复)。\n'
            ;;
        *)
            ;;
    esac
fi
