#!/usr/bin/env bash
# ==============================================================================
# Ops-Monitor 容器化业务服务注册中心 (lib/service_registry.sh)
# 参考 Guardian register.sh 设计，支持多实例隔离注册、.env 安全解析与冲突检测
# 严格零依赖 (纯 Bash + 0600 权限沙箱)
# ==============================================================================

if [[ -n "${_OPS_SERVICE_REGISTRY_SH_LOADED:-}" ]]; then
    return 0 2>/dev/null || exit 0
fi
_OPS_SERVICE_REGISTRY_SH_LOADED=1

_REG_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${_REG_LIB_DIR}/common.sh"
# shellcheck source=self_check.sh
source "${_REG_LIB_DIR}/self_check.sh"
unset _REG_LIB_DIR

OPS_SERVICES_DIR="${OPS_SERVICES_DIR:-${OPS_CONFIG_DIR}/services.d}"

ops_registry_ensure_dir() {
    if [[ ! -d "${OPS_SERVICES_DIR}" ]]; then
        mkdir -p "${OPS_SERVICES_DIR}" 2>/dev/null || {
            ops_log_err "无法创建服务注册目录: ${OPS_SERVICES_DIR}"
            return "${OPS_EXIT_PERM_ERR}"
        }
        chmod 0700 "${OPS_SERVICES_DIR}" 2>/dev/null || true
    fi
    return 0
}

ops_registry_get_var() {
    local conf_file="$1"
    local key="$2"
    local default_val="${3:-}"
    ops_sc_parse_dotenv_get "${conf_file}" "${key}" "${default_val}"
}

ops_registry_list_confs() {
    [[ -d "${OPS_SERVICES_DIR}" ]] || return 0
    find "${OPS_SERVICES_DIR}" -maxdepth 1 -type f -name '*.conf' 2>/dev/null | sort
}

ops_registry_resolve_abs_env() {
    local work_dir="$1"
    local env_file="$2"
    [[ -z "${env_file}" ]] && return 0
    if [[ "${env_file}" == /* ]]; then
        echo "${env_file}"
    elif [[ -n "${work_dir}" ]]; then
        echo "${work_dir%/}/${env_file}"
    else
        echo "${env_file}"
    fi
}

ops_registry_resolve_token() {
    local conf_file="$1"
    local work_dir env_file abs_env token=""
    work_dir=$(ops_registry_get_var "${conf_file}" "WORK_DIR" "")
    env_file=$(ops_registry_get_var "${conf_file}" "ENV_FILE" "")
    abs_env=$(ops_registry_resolve_abs_env "${work_dir}" "${env_file}")

    if [[ -n "${abs_env}" && -f "${abs_env}" ]]; then
        token=$(ops_sc_parse_dotenv_get "${abs_env}" "INTERNAL_HEALTH_TOKEN" "")
    fi
    if [[ -z "${token}" ]]; then
        token=$(ops_registry_get_var "${conf_file}" "INTERNAL_HEALTH_TOKEN" "")
    fi
    printf '%s' "${token}"
}

ops_registry_find_by_container() {
    local target_cname="$1"
    [[ -z "${target_cname}" ]] && return 1
    local conf
    while IFS= read -r conf; do
        [[ -z "${conf}" ]] && continue
        local cname enabled
        enabled=$(ops_registry_get_var "${conf}" "ENABLED" "true")
        [[ "${enabled}" != "true" ]] && continue
        cname=$(ops_registry_get_var "${conf}" "CONTAINER_NAME" "")
        if [[ "${cname}" == "${target_cname}" ]]; then
            echo "${conf}"
            return 0
        fi
    done < <(ops_registry_list_confs)
    return 1
}

ops_registry_print_register_usage() {
    cat <<EOF
用法: ops health register --id <实例ID> [选项]

说明:
  注册 Docker 部署的后端服务实例，接入三层监控（Docker容器 + /health + /internal/self-check）。
  支持基于项目目录与 .env 自动提取 PORT、CONTAINER_NAME、INTERNAL_HEALTH_TOKEN，也支持直接指定容器与端口。

选项:
  --id <id>                唯一实例 ID (如: dev, stag, prod) [必填]
  --dir <path>             项目根目录 (含 docker-compose.yml / compose.yaml)
  --env <path>             环境变量文件路径 (相对 --dir 或绝对路径, 默认: .env)
  --container <name>       Docker 容器名 (默认自动从 .env 读取或使用 <id>)
  --service <name>         Compose 服务名 (默认: backend)
  --port <port>            宿主机映射端口 (默认自动从 .env 读取 PORT 或 4000)
  --health-url <url>       轻量探活 URL (默认: http://127.0.0.1:<PORT>/health)
  --self-check-url <url>   深度自检 URL (默认: http://127.0.0.1:<PORT>/internal/self-check)
  --auto-restart <bool>    异常自动重启 (true|false, 默认: true)
  --restart-mode <mode>    重启方式 (auto|compose|docker|none, 默认: auto)
  --prefix <text>          告警前缀标签 (默认自动按 STAGE/CHAIN 生成)
  -h, --help               显示此帮助
EOF
}

ops_registry_is_valid_id() {
    local id="${1:-}"
    [[ -n "${id}" && "${id}" =~ ^[a-zA-Z0-9._-]+$ ]]
}

ops_registry_register() {
    local instance_id="" work_dir="" env_file="" env_explicit=0 container_name=""
    local service_name="backend" host_port="" health_url="" self_check_url=""
    local auto_restart="true" restart_mode="auto" alert_prefix=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --id) instance_id="${2:-}"; shift 2 ;;
            --dir) work_dir="${2:-}"; shift 2 ;;
            --env) env_file="${2:-}"; env_explicit=1; shift 2 ;;
            --container) container_name="${2:-}"; shift 2 ;;
            --service) service_name="${2:-}"; shift 2 ;;
            --port) host_port="${2:-}"; shift 2 ;;
            --health-url) health_url="${2:-}"; shift 2 ;;
            --self-check-url) self_check_url="${2:-}"; shift 2 ;;
            --auto-restart) auto_restart="${2:-}"; shift 2 ;;
            --restart-mode) restart_mode="${2:-}"; shift 2 ;;
            --prefix) alert_prefix="${2:-}"; shift 2 ;;
            -h|--help) ops_registry_print_register_usage; return 0 ;;
            *)
                ops_log_err "未知参数: $1"
                ops_registry_print_register_usage
                return 1
                ;;
        esac
    done

    if [[ -z "${instance_id}" ]]; then
        ops_log_err "缺少必填参数 --id"
        ops_registry_print_register_usage
        return 1
    fi

    if ! [[ "${instance_id}" =~ ^[a-zA-Z0-9._-]+$ ]]; then
        ops_log_err "INSTANCE_ID 仅允许字母、数字、点、下划线与连字符: ${instance_id}"
        return 1
    fi

    if [[ "${auto_restart}" != "true" && "${auto_restart}" != "false" ]]; then
        ops_log_err "--auto-restart 必须为 true 或 false"
        return 1
    fi

    if [[ -n "${work_dir}" ]]; then
        if [[ ! -d "${work_dir}" ]]; then
            ops_log_err "项目目录不存在: ${work_dir}"
            return 1
        fi
        work_dir="$(cd "${work_dir}" && pwd)"
        if [[ "${env_explicit}" -eq 0 && -f "${work_dir}/.env" ]]; then
            env_file=".env"
        fi
    fi

    local abs_env=""
    if [[ -n "${env_file}" ]]; then
        abs_env=$(ops_registry_resolve_abs_env "${work_dir}" "${env_file}")
        if [[ ! -f "${abs_env}" ]]; then
            ops_log_err "环境变量文件不存在: ${abs_env}"
            return 1
        fi
    fi

    # 从 .env 自动提取默认值
    local env_port="" env_cname="" env_compose="" env_stage="" env_chain="" token_val=""
    if [[ -n "${abs_env}" && -f "${abs_env}" ]]; then
        env_port=$(ops_sc_parse_dotenv_get "${abs_env}" "PORT" "")
        env_cname=$(ops_sc_parse_dotenv_get "${abs_env}" "BACKEND_CONTAINER_NAME" "")
        [[ -z "${env_cname}" ]] && env_cname=$(ops_sc_parse_dotenv_get "${abs_env}" "CONTAINER_NAME" "")
        env_compose=$(ops_sc_parse_dotenv_get "${abs_env}" "COMPOSE_PROJECT_NAME" "")
        env_stage=$(ops_sc_parse_dotenv_get "${abs_env}" "STAGE" "")
        env_chain=$(ops_sc_parse_dotenv_get "${abs_env}" "CHAIN" "")
        token_val=$(ops_sc_parse_dotenv_get "${abs_env}" "INTERNAL_HEALTH_TOKEN" "")
    fi

    [[ -z "${host_port}" ]] && host_port="${env_port:-4000}"
    if ! [[ "${host_port}" =~ ^[0-9]+$ ]] || [[ "${host_port}" -lt 1 || "${host_port}" -gt 65535 ]]; then
        ops_log_err "端口号非法: ${host_port}"
        return 1
    fi

    [[ -z "${container_name}" ]] && container_name="${env_cname:-${instance_id}}"
    [[ -z "${health_url}" ]] && health_url="http://127.0.0.1:${host_port}/health"
    [[ -z "${self_check_url}" ]] && self_check_url="http://127.0.0.1:${host_port}/internal/self-check"

    local stage_label="${env_stage:-default}"
    local chain_label="${env_chain:-}"
    local compose_project="${env_compose:-}"

    if [[ -z "${alert_prefix}" ]]; then
        local upper_stage
        upper_stage=$(printf '%s' "${stage_label}" | tr '[:lower:]' '[:upper:]')
        if [[ -n "${chain_label}" ]]; then
            alert_prefix="[${upper_stage} | ${chain_label}]"
        else
            alert_prefix="[${upper_stage} | ${instance_id}]"
        fi
    fi

    if [[ "${restart_mode}" == "auto" ]]; then
        if [[ -n "${work_dir}" ]] && [[ -f "${work_dir}/docker-compose.yml" || -f "${work_dir}/compose.yaml" ]]; then
            restart_mode="compose"
        elif [[ -n "${container_name}" ]]; then
            restart_mode="docker"
        else
            restart_mode="none"
        fi
    fi

    ops_registry_ensure_dir || return 1

    # 端口与容器名冲突检测
    local existing
    while IFS= read -r existing; do
        [[ -z "${existing}" ]] && continue
        local ex_id ex_port ex_cname
        ex_id=$(ops_registry_get_var "${existing}" "INSTANCE_ID" "")
        [[ "${ex_id}" == "${instance_id}" ]] && continue

        ex_port=$(ops_registry_get_var "${existing}" "HOST_PORT" "")
        ex_cname=$(ops_registry_get_var "${existing}" "CONTAINER_NAME" "")

        if [[ -n "${ex_port}" && "${ex_port}" == "${host_port}" ]]; then
            ops_log_err "端口冲突！(${existing}) 已占用端口 ${host_port}，请分配不同 PORT。"
            return 1
        fi
        if [[ -n "${ex_cname}" && "${ex_cname}" == "${container_name}" ]]; then
            ops_log_err "容器名冲突！(${existing}) 已使用容器名 ${container_name}。"
            return 1
        fi
    done < <(ops_registry_list_confs)

    local target_conf="${OPS_SERVICES_DIR}/${instance_id}.conf"
    local tmp_conf="${target_conf}.tmp.$$"

    cat > "${tmp_conf}" <<EOF
# Auto-generated by ops health register (No secrets stored here)
INSTANCE_ID="${instance_id}"
WORK_DIR="${work_dir}"
ENV_FILE="${env_file}"
COMPOSE_PROJECT="${compose_project}"
CONTAINER_NAME="${container_name}"
SERVICE_NAME="${service_name}"
HOST_PORT="${host_port}"
HEALTH_URL="${health_url}"
SELF_CHECK_URL="${self_check_url}"
STAGE_LABEL="${stage_label}"
CHAIN_LABEL="${chain_label}"
ALERT_PREFIX="${alert_prefix}"
AUTO_RESTART="${auto_restart}"
RESTART_MODE="${restart_mode}"
ENABLED="true"
EOF

    mv -f "${tmp_conf}" "${target_conf}"
    ops_secure_file "${target_conf}"

    ops_log_info "实例注册成功: ${target_conf}"
    echo "  实例 ID        : ${instance_id}"
    echo "  容器名 / 端口  : ${container_name} / ${host_port}"
    echo "  轻量探活 URL   : ${health_url}"
    echo "  深度自检 URL   : ${self_check_url}"
    echo "  重启自愈模式   : ${restart_mode} (auto_restart=${auto_restart})"
    [[ -n "${abs_env}" ]] && echo "  绑定环境文件   : ${abs_env}"

    if ! ops_sc_is_real_value "${token_val}"; then
        ops_log_warn "未检测到有效的 INTERNAL_HEALTH_TOKEN，深度自检将跳过或鉴权失败（轻量 /health 仍可正常工作）。"
    fi
    return 0
}

ops_registry_unregister() {
    local instance_id="${1:-}"
    if [[ -z "${instance_id}" ]]; then
        ops_log_err "用法: ops health unregister <实例ID>"
        return 1
    fi
    if ! ops_registry_is_valid_id "${instance_id}"; then
        ops_log_err "INSTANCE_ID 非法: ${instance_id}"
        return 1
    fi

    local target_conf="${OPS_SERVICES_DIR}/${instance_id}.conf"
    if [[ ! -f "${target_conf}" ]]; then
        ops_log_err "未找到已注册实例: ${instance_id} (${target_conf})"
        return 1
    fi

    rm -f "${target_conf}"
    rm -f "${OPS_RUN_DIR}/silence_${instance_id}.until" 2>/dev/null || true
    if declare -f ops_service_purge_instance_state >/dev/null 2>&1; then
        ops_service_purge_instance_state "${instance_id}"
    fi
    ops_log_info "已注销实例: ${instance_id}"
    return 0
}

ops_registry_list() {
    echo -e "${COLOR_BOLD}================================================================================${COLOR_RESET}"
    echo -e "${COLOR_BOLD}        Ops-Monitor 已注册容器服务实例列表 (services.d)                         ${COLOR_RESET}"
    echo -e "${COLOR_BOLD}================================================================================${COLOR_RESET}"

    local confs=()
    local c
    while IFS= read -r c; do
        [[ -n "${c}" ]] && confs+=("${c}")
    done < <(ops_registry_list_confs)

    if [[ ${#confs[@]} -eq 0 ]]; then
        echo -e "  ${COLOR_DIM}(暂无已注册服务实例。运行 'ops health register --id <id> --dir <dir> --env .env' 注册)${COLOR_RESET}"
        echo -e "${COLOR_BOLD}================================================================================${COLOR_RESET}"
        return 0
    fi

    printf "  %-14s %-24s %-8s %-10s %-10s %s\n" "实例ID" "容器名称" "端口" "自动重启" "Token" "探活地址"
    echo -e "  ------------------------------------------------------------------------------"

    for c in "${confs[@]}"; do
        local iid cname port ar hurl token token_st
        iid=$(ops_registry_get_var "${c}" "INSTANCE_ID" "")
        cname=$(ops_registry_get_var "${c}" "CONTAINER_NAME" "-")
        port=$(ops_registry_get_var "${c}" "HOST_PORT" "-")
        ar=$(ops_registry_get_var "${c}" "AUTO_RESTART" "true")
        hurl=$(ops_registry_get_var "${c}" "HEALTH_URL" "-")
        token=$(ops_registry_resolve_token "${c}")
        if ops_sc_is_real_value "${token}"; then
            token_st="已配置"
        else
            token_st="未配置"
        fi
        printf "  %-14s %-24s %-8s %-10s %-10s %s\n" "${iid}" "${cname}" "${port}" "${ar}" "${token_st}" "${hurl}"
    done
    echo -e "${COLOR_BOLD}================================================================================${COLOR_RESET}"
}
