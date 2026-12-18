#!/usr/bin/env bash
# ==============================================================================
# Ops-Monitor 三层业务服务健康探测与自愈引擎 (lib/service_health.sh)
# 集成 Layer 1 (Docker 容器状态)、Layer 2 (/health)、Layer 3 (/internal/self-check)
# 支持根因抑制、分级退避冷却、防震荡熔断、维护静默、发布验真与旧配置向后兼容
# 严格零依赖 (纯 Bash + awk + curl)
# ==============================================================================

_SERVICE_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${_SERVICE_LIB_DIR}/common.sh"
# shellcheck source=config_mgr.sh
source "${_SERVICE_LIB_DIR}/config_mgr.sh"
# shellcheck source=webhook.sh
source "${_SERVICE_LIB_DIR}/webhook.sh"
# shellcheck source=render.sh
source "${_SERVICE_LIB_DIR}/render.sh"
# shellcheck source=self_check.sh
source "${_SERVICE_LIB_DIR}/self_check.sh"
# shellcheck source=service_registry.sh
source "${_SERVICE_LIB_DIR}/service_registry.sh"
unset _SERVICE_LIB_DIR

OPS_SERVICE_STATE_FILE="${OPS_SERVICE_STATE_FILE:-${OPS_STATE_DATA_DIR}/service_health.state}"

declare -g -A OPS_SERVICE_STATE 2>/dev/null || true

_ops_service_sanitize_key() {
    local raw="$1"
    local clean
    clean=$(printf '%s' "${raw}" | tr -cd 'A-Za-z0-9_')
    [[ -z "${clean}" ]] && clean="SRV_UNKNOWN"
    printf '%s' "${clean}"
}

_ops_service_load_state() {
    OPS_SERVICE_STATE=()
    if [[ -f "${OPS_SERVICE_STATE_FILE}" ]]; then
        while IFS= read -r line || [[ -n "${line}" ]]; do
            [[ -z "${line}" || "${line}" =~ ^# ]] && continue
            if [[ "${line}" =~ ^([A-Za-z0-9_]+)=(.*)$ ]]; then
                OPS_SERVICE_STATE["${BASH_REMATCH[1]}"]="${BASH_REMATCH[2]}"
            fi
        done < "${OPS_SERVICE_STATE_FILE}"
    fi
}

_ops_service_save_state() {
    ops_ensure_dirs || return "${OPS_EXIT_PERM_ERR}"

    local tmp_file="${OPS_SERVICE_STATE_FILE}.tmp.$$"
    {
        echo "# Ops-Monitor 服务健康状态缓存 ($(date '+%Y-%m-%d %H:%M:%S'))"
        for k in "${!OPS_SERVICE_STATE[@]}"; do
            echo "${k}=${OPS_SERVICE_STATE[${k}]}"
        done
    } > "${tmp_file}"

    mv -f "${tmp_file}" "${OPS_SERVICE_STATE_FILE}"
    ops_secure_file "${OPS_SERVICE_STATE_FILE}"
}

_ops_service_get_docker_cmd() {
    if [[ -n "${OPS_DOCKER_CMD:-}" ]]; then
        echo "${OPS_DOCKER_CMD}"
        return 0
    fi
    if [[ "${OPS_DOCKER_MOCK:-}" == "not_installed" || "${OPS_DOCKER_MOCK:-}" == "daemon_stopped" || "${OPS_DOCKER_MOCK:-}" == "permission_denied" ]]; then
        return 1
    fi
    if ! command -v docker >/dev/null 2>&1; then
        return 1
    fi
    if docker info >/dev/null 2>&1; then
        echo "docker"
        return 0
    elif command -v sudo >/dev/null 2>&1 && sudo -n docker info >/dev/null 2>&1; then
        echo "sudo -n docker"
        return 0
    fi
    return 1
}

_ops_service_detect_compose_cmd() {
    local d_cmd="${1:-docker}"
    # shellcheck disable=SC2086
    if ${d_cmd} compose version >/dev/null 2>&1; then
        echo "${d_cmd} compose"
    elif command -v docker-compose >/dev/null 2>&1; then
        echo "docker-compose"
    else
        echo ""
    fi
}

ops_service_purge_instance_state() {
    local instance_id="$1"
    [[ -z "${instance_id}" ]] && return 0
    local state_lock="${OPS_SERVICE_STATE_FILE}.lock"
    ops_state_lock_acquire "${state_lock}" 3 || true
    _ops_service_load_state
    local skey ikey
    skey=$(_ops_service_sanitize_key "${instance_id}")
    ikey="INST_${skey}"

    local -A known_sc=()
    local raw_known="${OPS_SERVICE_STATE[${ikey}_SC_KNOWN_CHKS]:-}"
    if [[ -n "${raw_known}" ]]; then
        local -a kc_arr=()
        local kc
        IFS=',' read -r -a kc_arr <<< "${raw_known}"
        for kc in "${kc_arr[@]}"; do
            [[ -z "${kc}" ]] && continue
            known_sc["R_${ikey}_sc_$(_ops_service_sanitize_key "${kc}")"]=1
        done
    fi

    local k
    for k in "${!OPS_SERVICE_STATE[@]}"; do
        if [[ "${k}" =~ ^(${ikey})_(DOCKER|HEALTH|SC_LAST_TS|SC_OVERALL|SC_SUMMARY|SC_BAD|SC_LAT|SC_MSG|SC_KNOWN_CHKS|FLAP_UNTIL|RESTART_HIST|INCIDENT_RESTARTS|LAST_RESTART_TS)$ ]]; then
            unset 'OPS_SERVICE_STATE[$k]'
        elif [[ "${k}" =~ ^R_${ikey}_(container|flapping|health|sc_endpoint)_(STATE|SEV|PEND|RES|FIRST|LAST|STEP|SUM)$ ]]; then
            unset 'OPS_SERVICE_STATE[$k]'
        elif [[ "${k}" =~ ^(R_${ikey}_sc_[A-Za-z0-9_]+)_(STATE|SEV|PEND|RES|FIRST|LAST|STEP|SUM)$ ]]; then
            local rp="${BASH_REMATCH[1]}"
            if [[ -n "${known_sc[${rp}]+exists}" || -z "${raw_known}" ]]; then
                unset 'OPS_SERVICE_STATE[$k]'
            fi
        fi
    done
    _ops_service_save_state
    ops_state_lock_release
}

_ops_service_sev_rank() {
    case "${1:-INFO}" in
        CRITICAL) echo 2 ;;
        WARNING) echo 1 ;;
        *) echo 0 ;;
    esac
}

_ops_service_backoff_for_step() {
    local schedule_str="$1"
    local step="$2"
    local -a arr=()
    IFS=',' read -r -a arr <<< "${schedule_str:-600,1800,3600,7200}"
    if [[ ${#arr[@]} -eq 0 ]]; then
        echo 600
        return 0
    fi
    local idx="${step}"
    if [[ "${idx}" -ge ${#arr[@]} ]]; then
        idx=$(( ${#arr[@]} - 1 ))
    fi
    [[ "${idx}" -lt 0 ]] && idx=0
    echo "${arr[${idx}]}"
}

_ops_service_fmt_duration() {
    local sec="${1:-0}"
    if [[ "${sec}" -lt 60 ]]; then
        echo "${sec}s"
    elif [[ "${sec}" -lt 3600 ]]; then
        echo "$(( sec / 60 ))m$(( sec % 60 ))s"
    else
        echo "$(( sec / 3600 ))h$(( (sec % 3600) / 60 ))m"
    fi
}

# ------------------------------------------------------------------------------
# 1. 维护静默检查与管理 (Silence Window)
# ------------------------------------------------------------------------------
ops_service_is_silenced() {
    local instance_id="$1"
    local sfile="${OPS_RUN_DIR}/silence_${instance_id}.until"
    if [[ ! -f "${sfile}" ]]; then
        echo "0|0"
        return 1
    fi
    local until_ts
    until_ts=$(cat "${sfile}" 2>/dev/null | tr -cd '0-9')
    if [[ -z "${until_ts}" ]]; then
        rm -f "${sfile}" 2>/dev/null || true
        echo "0|0"
        return 1
    fi
    local now_ts rem
    now_ts=$(date +%s)
    rem=$(( until_ts - now_ts ))
    if [[ "${rem}" -gt 0 ]]; then
        echo "1|${rem}"
        return 0
    fi
    rm -f "${sfile}" 2>/dev/null || true
    echo "0|0"
    return 1
}

ops_service_silence() {
    local instance_id="${1:-}"
    local action="${2:-180}"

    if [[ -z "${instance_id}" || "${instance_id}" == "-h" || "${instance_id}" == "--help" ]]; then
        echo "用法: ops health silence <实例ID> <秒数 | off>"
        return 1
    fi
    if ! ops_registry_is_valid_id "${instance_id}"; then
        ops_log_err "实例 ID 非法: ${instance_id}"
        return 1
    fi

    ops_ensure_dirs || return "${OPS_EXIT_PERM_ERR}"
    local sfile="${OPS_RUN_DIR}/silence_${instance_id}.until"

    if [[ "${action}" == "off" || "${action}" == "0" ]]; then
        rm -f "${sfile}"
        ops_log_info "已解除实例 [${instance_id}] 的维护静默。"
        return 0
    fi

    if ! [[ "${action}" =~ ^[0-9]+$ ]]; then
        ops_log_err "无效的静默秒数参数: ${action}"
        return 1
    fi

    local until_ts=$(( $(date +%s) + action ))
    echo "${until_ts}" > "${sfile}"
    ops_secure_file "${sfile}"
    ops_log_info "实例 [${instance_id}] 已进入维护静默 (${action}s)。"
    return 0
}

# ------------------------------------------------------------------------------
# 2. 统一规则状态机 (OK -> PENDING -> FIRING -> OK)
# 支持: 防抖、分级冷却退避、升级破冷却、根因抑制、稳定恢复确认
# ------------------------------------------------------------------------------
_ops_service_eval_rule() {
    local fp_key="$1"          # 已清洗状态键前缀, 如 R_prod_health
    local display_name="$2"    # 如 prod (container)
    local probe_url="$3"       # 探测目标或规则说明
    local triggered="$4"       # 1 / 0
    local recovered="$5"       # 1 / 0
    local severity="$6"        # WARNING / CRITICAL
    local summary="$7"
    local pending_req="${8:-2}"
    local inhibited="${9:-0}"
    local now_ts="${10:-$(date +%s)}"
    local action_desc="${11:-}"

    local state_k="${fp_key}_STATE"
    local sev_k="${fp_key}_SEV"
    local pend_k="${fp_key}_PEND"
    local res_k="${fp_key}_RES"
    local first_k="${fp_key}_FIRST"
    local last_k="${fp_key}_LAST"
    local step_k="${fp_key}_STEP"
    local sum_k="${fp_key}_SUM"

    local st="${OPS_SERVICE_STATE[${state_k}]:-OK}"
    local prev_sev="${OPS_SERVICE_STATE[${sev_k}]:-INFO}"
    local pend="${OPS_SERVICE_STATE[${pend_k}]:-0}"
    local res_cnt="${OPS_SERVICE_STATE[${res_k}]:-0}"
    local first_ts="${OPS_SERVICE_STATE[${first_k}]:-0}"
    local last_ts="${OPS_SERVICE_STATE[${last_k}]:-0}"
    local bstep="${OPS_SERVICE_STATE[${step_k}]:-0}"

    [[ "${pending_req}" -lt 1 ]] && pending_req=1

    local backoff_list escalate_bypass send_resolved resolve_req
    backoff_list=$(ops_config_get "ALERT_REPEAT_BACKOFF_SEC" "600,1800,3600,7200")
    escalate_bypass=$(ops_config_get "ALERT_ESCALATE_BYPASS_COOLDOWN" "true")
    send_resolved=$(ops_config_get "SEND_RESOLVED_ALERTS" "true")
    resolve_req=$(ops_config_get "RESOLVE_STABLE_COUNT" "3")
    [[ "${resolve_req}" -lt 1 ]] && resolve_req=1

    if [[ "${inhibited}" -eq 1 ]]; then
        if [[ "${st}" == "PENDING" ]]; then
            OPS_SERVICE_STATE["${state_k}"]="OK"
            OPS_SERVICE_STATE["${pend_k}"]="0"
        fi
        return 0
    fi

    if [[ "${triggered}" -eq 1 ]]; then
        OPS_SERVICE_STATE["${res_k}"]="0"
        OPS_SERVICE_STATE["${sum_k}"]="${summary}"

        if [[ "${st}" == "OK" ]]; then
            pend=1
            OPS_SERVICE_STATE["${sev_k}"]="${severity}"
            if [[ "${pend}" -ge "${pending_req}" ]]; then
                OPS_SERVICE_STATE["${state_k}"]="FIRING"
                OPS_SERVICE_STATE["${pend_k}"]="${pend}"
                OPS_SERVICE_STATE["${first_k}"]="${now_ts}"
                OPS_SERVICE_STATE["${last_k}"]="${now_ts}"
                OPS_SERVICE_STATE["${step_k}"]="0"
                ops_log_warn "[三层告警触发/${severity}] ${display_name}: ${summary}"
                ops_webhook_broadcast_service "${display_name}" "${probe_url}" "${severity}" "${summary}" 0 "${action_desc}" "${severity}"
            else
                OPS_SERVICE_STATE["${state_k}"]="PENDING"
                OPS_SERVICE_STATE["${pend_k}"]="${pend}"
                ops_log_info "[三层防抖] ${display_name}: ${summary} (${pend}/${pending_req})"
            fi
        elif [[ "${st}" == "PENDING" ]]; then
            pend=$(( pend + 1 ))
            if [[ $(_ops_service_sev_rank "${severity}") -gt $(_ops_service_sev_rank "${prev_sev}") ]]; then
                OPS_SERVICE_STATE["${sev_k}"]="${severity}"
            fi
            local eff_sev="${OPS_SERVICE_STATE[${sev_k}]:-${severity}}"
            if [[ "${pend}" -ge "${pending_req}" ]]; then
                OPS_SERVICE_STATE["${state_k}"]="FIRING"
                OPS_SERVICE_STATE["${pend_k}"]="${pend}"
                OPS_SERVICE_STATE["${first_k}"]="${now_ts}"
                OPS_SERVICE_STATE["${last_k}"]="${now_ts}"
                OPS_SERVICE_STATE["${step_k}"]="0"
                ops_log_warn "[三层告警触发/${eff_sev}] ${display_name}: ${summary}"
                ops_webhook_broadcast_service "${display_name}" "${probe_url}" "${eff_sev}" "${summary}" 0 "${action_desc}" "${eff_sev}"
            else
                OPS_SERVICE_STATE["${pend_k}"]="${pend}"
                ops_log_info "[三层防抖] ${display_name}: ${summary} (${pend}/${pending_req})"
            fi
        elif [[ "${st}" == "FIRING" ]]; then
            local escalated=0
            if [[ $(_ops_service_sev_rank "${severity}") -gt $(_ops_service_sev_rank "${prev_sev}") ]]; then
                escalated=1
                OPS_SERVICE_STATE["${sev_k}"]="${severity}"
            fi
            local eff_sev="${OPS_SERVICE_STATE[${sev_k}]:-${severity}}"
            local cd_sec
            cd_sec=$(_ops_service_backoff_for_step "${backoff_list}" "${bstep}")
            local elapsed=$(( now_ts - last_ts ))
            if [[ ( "${escalated}" -eq 1 && "${escalate_bypass}" == "true" ) || "${elapsed}" -ge "${cd_sec}" ]]; then
                OPS_SERVICE_STATE["${last_k}"]="${now_ts}"
                OPS_SERVICE_STATE["${step_k}"]=$(( bstep + 1 ))
                ops_log_warn "[三层持续告警/${eff_sev}] ${display_name}: ${summary}"
                ops_webhook_broadcast_service "${display_name}" "${probe_url}" "${eff_sev}" "${summary}" 0 "${action_desc}" "${eff_sev}"
            fi
        fi
    elif [[ "${recovered}" -eq 1 ]]; then
        OPS_SERVICE_STATE["${pend_k}"]="0"
        if [[ "${st}" == "PENDING" ]]; then
            OPS_SERVICE_STATE["${state_k}"]="OK"
            OPS_SERVICE_STATE["${sum_k}"]=""
        elif [[ "${st}" == "FIRING" ]]; then
            res_cnt=$(( res_cnt + 1 ))
            if [[ "${res_cnt}" -ge "${resolve_req}" ]]; then
                local dur=$(( now_ts - first_ts ))
                [[ "${dur}" -lt 0 ]] && dur=0
                local dur_txt
                dur_txt=$(_ops_service_fmt_duration "${dur}")
                if [[ "${send_resolved}" == "true" ]]; then
                    ops_log_info "[三层告警恢复] ${display_name}: ${summary} (持续 ${dur_txt})"
                    ops_webhook_broadcast_service "${display_name}" "${probe_url}" "RESOLVED" "${summary} (持续 ${dur_txt})" 1 "${action_desc}" "INFO"
                fi
                OPS_SERVICE_STATE["${state_k}"]="OK"
                OPS_SERVICE_STATE["${sev_k}"]="INFO"
                OPS_SERVICE_STATE["${res_k}"]="0"
                OPS_SERVICE_STATE["${first_k}"]="0"
                OPS_SERVICE_STATE["${last_k}"]="0"
                OPS_SERVICE_STATE["${step_k}"]="0"
                OPS_SERVICE_STATE["${sum_k}"]=""
            else
                OPS_SERVICE_STATE["${res_k}"]="${res_cnt}"
            fi
        fi
    else
        if [[ "${st}" == "PENDING" ]]; then
            OPS_SERVICE_STATE["${state_k}"]="OK"
            OPS_SERVICE_STATE["${pend_k}"]="0"
        elif [[ "${st}" == "FIRING" ]]; then
            OPS_SERVICE_STATE["${res_k}"]="0"
        fi
    fi
}

# ------------------------------------------------------------------------------
# 3. 安全自动重启与震荡熔断 (Flapping Circuit Breaker)
# ------------------------------------------------------------------------------
_ops_service_attempt_auto_restart() {
    local conf_file="$1"
    local reason="$2"
    local d_cmd="$3"
    local now_ts="${4:-$(date +%s)}"

    local iid cname auto_restart restart_mode work_dir env_file svc_name
    iid=$(ops_registry_get_var "${conf_file}" "INSTANCE_ID" "")
    cname=$(ops_registry_get_var "${conf_file}" "CONTAINER_NAME" "")
    auto_restart=$(ops_registry_get_var "${conf_file}" "AUTO_RESTART" "true")
    restart_mode=$(ops_registry_get_var "${conf_file}" "RESTART_MODE" "docker")
    work_dir=$(ops_registry_get_var "${conf_file}" "WORK_DIR" "")
    env_file=$(ops_registry_get_var "${conf_file}" "ENV_FILE" ".env")
    svc_name=$(ops_registry_get_var "${conf_file}" "SERVICE_NAME" "backend")

    [[ "${auto_restart}" != "true" || "${restart_mode}" == "none" ]] && return 0

    local ikey
    ikey="INST_$(_ops_service_sanitize_key "${iid}")"

    local flap_until="${OPS_SERVICE_STATE[${ikey}_FLAP_UNTIL]:-0}"
    if [[ "${now_ts}" -lt "${flap_until}" ]]; then
        return 0
    fi

    local flap_window flap_max flap_cd max_attempts backoff_str
    flap_window=$(ops_config_get "FLAP_WINDOW_SEC" "900")
    flap_max=$(ops_config_get "FLAP_MAX_RESTARTS" "3")
    flap_cd=$(ops_config_get "FLAP_COOLDOWN_SEC" "1800")
    max_attempts=$(ops_config_get "AUTO_RESTART_MAX_ATTEMPTS" "3")
    backoff_str=$(ops_config_get "AUTO_RESTART_BACKOFF_SEC" "10,20,40")

    # 过滤统计窗口内的重启历史
    local raw_hist="${OPS_SERVICE_STATE[${ikey}_RESTART_HIST]:-}"
    local -a new_hist=()
    if [[ -n "${raw_hist}" ]]; then
        local -a hist_arr=()
        local ts_item
        IFS=',' read -r -a hist_arr <<< "${raw_hist}"
        for ts_item in "${hist_arr[@]}"; do
            [[ -z "${ts_item}" ]] && continue
            if [[ $(( now_ts - ts_item )) -le "${flap_window}" ]]; then
                new_hist+=("${ts_item}")
            fi
        done
    fi

    if [[ ${#new_hist[@]} -ge "${flap_max}" ]]; then
        OPS_SERVICE_STATE["${ikey}_FLAP_UNTIL"]=$(( now_ts + flap_cd ))
        OPS_SERVICE_STATE["${ikey}_RESTART_HIST"]=$(IFS=','; echo "${new_hist[*]}")
        _ops_service_eval_rule \
            "R_${ikey}_flapping" \
            "${iid} (${cname})" \
            "docker://${cname}" \
            1 0 "CRITICAL" \
            "容器在 $(( flap_window / 60 )) 分钟内频繁重启 ${#new_hist[@]} 次，已触发熔断停止自动重启 (${reason})" \
            1 0 "${now_ts}" "circuit-breaker"
        return 0
    fi

    local inc_attempts="${OPS_SERVICE_STATE[${ikey}_INCIDENT_RESTARTS]:-0}"
    if [[ "${inc_attempts}" -ge "${max_attempts}" ]]; then
        return 0
    fi

    local last_attempt="${OPS_SERVICE_STATE[${ikey}_LAST_RESTART_TS]:-0}"
    local wait_sec
    wait_sec=$(_ops_service_backoff_for_step "${backoff_str}" "${inc_attempts}")
    if [[ $(( now_ts - last_attempt )) -lt "${wait_sec}" ]]; then
        return 0
    fi

    OPS_SERVICE_STATE["${ikey}_LAST_RESTART_TS"]="${now_ts}"
    OPS_SERVICE_STATE["${ikey}_INCIDENT_RESTARTS"]=$(( inc_attempts + 1 ))
    new_hist+=("${now_ts}")
    OPS_SERVICE_STATE["${ikey}_RESTART_HIST"]=$(IFS=','; echo "${new_hist[*]}")

    if [[ "${restart_mode}" == "compose" && -n "${work_dir}" && -d "${work_dir}" ]]; then
        local dc_cmd
        dc_cmd=$(_ops_service_detect_compose_cmd "${d_cmd}")
        if [[ -n "${dc_cmd}" ]]; then
            local abs_env
            abs_env=$(ops_registry_resolve_abs_env "${work_dir}" "${env_file}")
            ops_log_info "[自动自愈] 正在通过 Compose 拉起实例 ${iid} (${svc_name})..."
            # shellcheck disable=SC2086
            (
                cd "${work_dir}" && \
                if [[ -n "${env_file}" && -n "${abs_env}" && -f "${abs_env}" ]]; then
                    ENV_FILE="${env_file}" ${dc_cmd} --env-file "${env_file}" up -d --no-deps "${svc_name}" >/dev/null 2>&1
                else
                    ${dc_cmd} up -d --no-deps "${svc_name}" >/dev/null 2>&1
                fi
            ) || ops_log_warn "[自动自愈] Compose 拉起返回非 0"
            return 0
        fi
    fi

    if [[ -n "${cname}" && -n "${d_cmd}" ]]; then
        ops_log_info "[自动自愈] 正在执行容器重启: ${d_cmd} restart ${cname}"
        # shellcheck disable=SC2086
        ${d_cmd} restart "${cname}" >/dev/null 2>&1 || ops_log_warn "[自动自愈] docker restart 返回非 0"
    fi
}

# ------------------------------------------------------------------------------
# 4. 旧版单服务健康探测与自愈评估 (向后兼容 SERVICE_HEALTH_CHECKS)
# ------------------------------------------------------------------------------
_ops_service_run_legacy_restart() {
    local restart_cmd="${1:-}"
    [[ -z "${restart_cmd}" ]] && return 0

    ops_log_info "[服务自愈] 正在执行自愈命令: ${restart_cmd}"
    local -a cmd_parts=()
    read -r -a cmd_parts <<< "${restart_cmd}"
    if [[ ${#cmd_parts[@]} -gt 0 ]]; then
        "${cmd_parts[@]}" >/dev/null 2>&1 || ops_log_warn "[服务自愈] 自愈命令返回非 0 状态码"
    fi
}

ops_service_health_check_one() {
    local name="$1"
    local probe_url="$2"
    local restart_cmd="${3:-}"
    local consecutive_req="${4:-2}"
    local cooldown_min="${5:-10}"
    local timeout_sec="${6:-5}"

    [[ -z "${name}" || -z "${probe_url}" ]] && return 0

    local state_lock="${OPS_SERVICE_STATE_FILE}.lock"
    ops_state_lock_acquire "${state_lock}" 3 || true

    _ops_service_load_state

    local s_key
    s_key=$(_ops_service_sanitize_key "${name}")

    local state_key="${s_key}_STATE"
    local count_key="${s_key}_FAIL_COUNT"
    local last_alert_key="${s_key}_LAST_ALERT_TIME"
    local last_code_key="${s_key}_LAST_HTTP_CODE"
    local last_check_key="${s_key}_LAST_CHECK_TIME"

    local current_state="${OPS_SERVICE_STATE[${state_key}]:-NORMAL}"
    local fail_count="${OPS_SERVICE_STATE[${count_key}]:-0}"
    local last_alert_time="${OPS_SERVICE_STATE[${last_alert_key}]:-0}"
    local now_ts
    now_ts="$(date +%s)"

    local probe_res ok_flag lat_ms http_code _
    probe_res=$(ops_sc_probe_health "${probe_url}" "${timeout_sec}") || true
    IFS='|' read -r ok_flag lat_ms http_code _ <<< "${probe_res}"

    OPS_SERVICE_STATE["${last_code_key}"]="${http_code}"
    OPS_SERVICE_STATE["${last_check_key}"]="${now_ts}"

    if [[ "${ok_flag}" == "1" ]]; then
        if [[ "${current_state}" == "COOLDOWN" || "${current_state}" == "ALERTED" ]]; then
            ops_log_info "[服务自愈/恢复] ${name} (${probe_url}) 响应码 ${http_code}，服务已恢复正常"
            ops_webhook_broadcast_service "${name}" "${probe_url}" "${http_code}" "服务探活已恢复正常 (HTTP ${http_code}, ${lat_ms}ms)" 1 "${restart_cmd}" "INFO"
        fi

        OPS_SERVICE_STATE["${state_key}"]="NORMAL"
        OPS_SERVICE_STATE["${count_key}"]="0"
    else
        local err_detail="HTTP 状态码异常 (${http_code})"
        if [[ "${http_code}" == "000" ]]; then
            err_detail="连接超时或端口未监听 (Connection Refused / Timeout)"
        fi

        local container_name=""
        if [[ "${restart_cmd}" =~ docker[[:space:]]+(restart|start)[[:space:]]+([A-Za-z0-9_.-]+) ]]; then
            container_name="${BASH_REMATCH[2]}"
        fi

        local d_cmd=""
        d_cmd=$(_ops_service_get_docker_cmd 2>/dev/null || true)
        if [[ -n "${container_name}" && -n "${d_cmd}" ]]; then
            local insp c_exists c_running c_status c_health c_oom c_restarts c_exit c_started
            insp=$(ops_sc_docker_inspect "${container_name}" "${d_cmd}" 2>/dev/null || true)
            IFS='|' read -r c_exists c_running c_status c_health c_oom c_restarts c_exit c_started <<< "${insp}"
            if [[ "${c_exists}" == "1" ]] && [[ "${c_status}" == "exited" || "${c_status}" == "dead" || "${c_status}" == "restarting" ]]; then
                if [[ "${c_oom}" == "true" ]]; then
                    err_detail="容器内存耗尽崩溃终止 (OOMKilled, 退出码: ${c_exit})"
                elif [[ "${c_status}" == "restarting" ]]; then
                    err_detail="容器处于崩溃重启循环中 (Docker: restarting, 退出码: ${c_exit})"
                else
                    err_detail="容器主进程已异常退出终止 (Docker: exited, 退出码: ${c_exit})"
                fi
                consecutive_req=1
            fi
        fi

        if [[ "${current_state}" == "COOLDOWN" ]]; then
            local cooldown_sec=$(( cooldown_min * 60 ))
            local elapsed=$(( now_ts - last_alert_time ))

            if [[ "${elapsed}" -ge "${cooldown_sec}" ]]; then
                ops_log_warn "[服务告警触发] ${name} 持续异常 (${err_detail})，冷却期结束再次告警与自愈"
                ops_webhook_broadcast_service "${name}" "${probe_url}" "${http_code}" "服务持续异常 (${err_detail})，冷却期结束再次触发自愈" 0 "${restart_cmd}" "CRITICAL"
                _ops_service_run_legacy_restart "${restart_cmd}"

                OPS_SERVICE_STATE["${state_key}"]="COOLDOWN"
                OPS_SERVICE_STATE["${last_alert_key}"]="${now_ts}"
                OPS_SERVICE_STATE["${count_key}"]="${consecutive_req}"
            else
                ops_log_debug "${name} 处于自愈冷却期中 (${elapsed}s/${cooldown_sec}s)，抑制重复报警"
                OPS_SERVICE_STATE["${state_key}"]="COOLDOWN"
            fi
        elif [[ "${current_state}" == "NORMAL" ]]; then
            if [[ "${consecutive_req}" -le 1 ]]; then
                ops_log_warn "[服务告警触发] ${name} 探活失败 (${err_detail})，立即告警并自愈"
                ops_webhook_broadcast_service "${name}" "${probe_url}" "${http_code}" "服务探活异常 (${err_detail})，触发告警与自愈" 0 "${restart_cmd}" "CRITICAL"
                _ops_service_run_legacy_restart "${restart_cmd}"

                OPS_SERVICE_STATE["${state_key}"]="COOLDOWN"
                OPS_SERVICE_STATE["${count_key}"]="1"
                OPS_SERVICE_STATE["${last_alert_key}"]="${now_ts}"
            else
                ops_log_info "[服务防抖判定] ${name} 首次探活失败 (${err_detail})，进入怀疑状态 (1/${consecutive_req})"
                OPS_SERVICE_STATE["${state_key}"]="SUSPECTED"
                OPS_SERVICE_STATE["${count_key}"]="1"
            fi
        elif [[ "${current_state}" == "SUSPECTED" ]]; then
            fail_count=$(( fail_count + 1 ))
            if [[ "${fail_count}" -ge "${consecutive_req}" ]]; then
                ops_log_warn "[服务告警触发] ${name} 连续探活失败达 ${fail_count} 次 (${err_detail})，触发告警与自愈"
                ops_webhook_broadcast_service "${name}" "${probe_url}" "${http_code}" "连续 ${fail_count} 次探活失败 (${err_detail})，正在执行自愈" 0 "${restart_cmd}" "CRITICAL"
                _ops_service_run_legacy_restart "${restart_cmd}"

                OPS_SERVICE_STATE["${state_key}"]="COOLDOWN"
                OPS_SERVICE_STATE["${count_key}"]="${fail_count}"
                OPS_SERVICE_STATE["${last_alert_key}"]="${now_ts}"
            else
                ops_log_info "[服务防抖判定] ${name} 持续探活失败 (${err_detail})，怀疑中 (${fail_count}/${consecutive_req})"
                OPS_SERVICE_STATE["${state_key}"]="SUSPECTED"
                OPS_SERVICE_STATE["${count_key}"]="${fail_count}"
            fi
        fi
    fi

    _ops_service_save_state
    ops_state_lock_release
}

# ------------------------------------------------------------------------------
# 5. 三层注册实例全量评估 (Layer 1 容器 + Layer 2 /health + Layer 3 /internal/self-check)
# ------------------------------------------------------------------------------
_ops_service_eval_registered_instances() {
    local force_sc="${1:-0}"
    local -a confs=()
    local c
    while IFS= read -r c; do
        [[ -n "${c}" ]] && confs+=("${c}")
    done < <(ops_registry_list_confs)

    local docker_label orphan_alert
    docker_label=$(ops_config_get "DOCKER_SERVICE_LABEL" "")
    orphan_alert=$(ops_config_get "ORPHAN_CONTAINER_ALERT" "true")

    if [[ ${#confs[@]} -eq 0 && -z "${docker_label}" ]]; then
        return 0
    fi

    local now_ts enable_inh http_timeout sc_interval cont_pending sc_err_pending sc_deg_pending
    now_ts=$(date +%s)
    enable_inh=$(ops_config_get "ENABLE_INHIBITION" "true")
    http_timeout=$(ops_config_get "PROBE_HTTP_TIMEOUT_SEC" "5")
    sc_interval=$(ops_config_get "SELF_CHECK_INTERVAL_SEC" "60")
    cont_pending=$(ops_config_get "CONTAINER_UNHEALTHY_PENDING" "2")
    sc_err_pending=$(ops_config_get "SELF_CHECK_ERROR_PENDING" "2")
    sc_deg_pending=$(ops_config_get "SELF_CHECK_DEGRADED_PENDING" "3")

    local d_cmd="" docker_ok=0
    if d_cmd=$(_ops_service_get_docker_cmd 2>/dev/null); then
        docker_ok=1
    fi

    # Layer 0: Docker Daemon
    _ops_service_eval_rule \
        "R_HOST_docker_daemon" \
        "HOST (Docker Daemon)" \
        "unix:///var/run/docker.sock" \
        "$(( 1 - docker_ok ))" "${docker_ok}" "CRITICAL" \
        "Docker Daemon 不可用或无权访问" \
        1 0 "${now_ts}" "systemctl start docker"

    local inhibit_docker=0
    if [[ "${enable_inh}" == "true" && "${docker_ok}" -eq 0 ]]; then
        inhibit_docker=1
    fi

    local -A reg_cnames=()
    local -A reg_ikeys=()
    local -A active_rule_prefixes=()
    for c in "${confs[@]}"; do
        local enabled
        enabled=$(ops_registry_get_var "${c}" "ENABLED" "true")
        [[ "${enabled}" != "true" ]] && continue

        local iid cname hurl sc_url rmode
        iid=$(ops_registry_get_var "${c}" "INSTANCE_ID" "")
        cname=$(ops_registry_get_var "${c}" "CONTAINER_NAME" "")
        hurl=$(ops_registry_get_var "${c}" "HEALTH_URL" "")
        sc_url=$(ops_registry_get_var "${c}" "SELF_CHECK_URL" "")
        rmode=$(ops_registry_get_var "${c}" "RESTART_MODE" "docker")
        [[ -z "${iid}" ]] && continue
        [[ -n "${cname}" ]] && reg_cnames["${cname}"]=1

        local ikey
        ikey="INST_$(_ops_service_sanitize_key "${iid}")"
        reg_ikeys["${ikey}"]=1
        active_rule_prefixes["R_${ikey}_container"]=1
        active_rule_prefixes["R_${ikey}_flapping"]=1
        active_rule_prefixes["R_${ikey}_health"]=1
        active_rule_prefixes["R_${ikey}_sc_endpoint"]=1
        local sil_res sil_flag sil_rem
        sil_res=$(ops_service_is_silenced "${iid}" || true)
        IFS='|' read -r sil_flag sil_rem <<< "${sil_res}"

        # Layer 1: Container Inspect
        local c_exists="0" c_running="false" c_status="docker_down" c_health="none" c_oom="false" c_restarts="0" c_exit="0" _
        if [[ "${docker_ok}" -eq 1 && -n "${cname}" ]]; then
            local insp
            insp=$(ops_sc_docker_inspect "${cname}" "${d_cmd}" || true)
            IFS='|' read -r c_exists c_running c_status c_health c_oom c_restarts c_exit _ <<< "${insp}"
        fi

        OPS_SERVICE_STATE["${ikey}_DOCKER"]="${c_running}|${c_status}|${c_health}|${c_oom}|${c_restarts}|${c_exit}"

        local container_bad=0
        local cont_sev="WARNING"
        if [[ "${c_running}" != "true" ]]; then
            container_bad=1
            cont_sev="CRITICAL"
        elif [[ "${c_health}" == "unhealthy" ]]; then
            container_bad=1
            cont_sev="WARNING"
        fi

        local cont_summary="容器 ${cname} 异常 (status=${c_status}, health=${c_health}, oom=${c_oom}, exit=${c_exit})"
        local inh_cont=$(( inhibit_docker || sil_flag ))
        _ops_service_eval_rule \
            "R_${ikey}_container" \
            "${iid} (${cname})" \
            "docker://${cname}" \
            "${container_bad}" "$(( 1 - container_bad ))" "${cont_sev}" \
            "${cont_summary}" "${cont_pending}" "${inh_cont}" "${now_ts}" "${rmode}"

        if [[ "${container_bad}" -eq 1 && "${docker_ok}" -eq 1 && "${sil_flag}" -eq 0 ]]; then
            _ops_service_attempt_auto_restart "${c}" "${cont_summary}" "${d_cmd}" "${now_ts}"
        fi

        local flap_until="${OPS_SERVICE_STATE[${ikey}_FLAP_UNTIL]:-0}"
        if [[ "${container_bad}" -eq 0 && "${now_ts}" -ge "${flap_until}" ]]; then
            OPS_SERVICE_STATE["${ikey}_INCIDENT_RESTARTS"]="0"
            _ops_service_eval_rule \
                "R_${ikey}_flapping" \
                "${iid} (${cname})" \
                "docker://${cname}" \
                0 1 "CRITICAL" "容器震荡已稳定恢复" 1 "${sil_flag}" "${now_ts}" "circuit-breaker"
        fi

        local inhibit_inst=0
        if [[ "${inh_cont}" -eq 1 ]] || [[ "${enable_inh}" == "true" && "${container_bad}" -eq 1 ]]; then
            inhibit_inst=1
        fi

        # Layer 2: GET /health
        local h_ok="0" h_lat="0" h_code="000" h_msg="container not running"
        if [[ "${c_running}" == "true" ]]; then
            local hres
            hres=$(ops_sc_probe_health "${hurl}" "${http_timeout}" || true)
            IFS='|' read -r h_ok h_lat h_code h_msg <<< "${hres}"
        fi
        OPS_SERVICE_STATE["${ikey}_HEALTH"]="${h_ok}|${h_lat}|${h_code}|${h_msg}"

        _ops_service_eval_rule \
            "R_${ikey}_health" \
            "${iid} (/health)" \
            "${hurl}" \
            "$(( 1 - h_ok ))" "${h_ok}" "CRITICAL" \
            "/health 探针失败 (${h_msg}, HTTP ${h_code})" \
            "${cont_pending}" "${inhibit_inst}" "${now_ts}" "${rmode}"

        # Layer 3: GET /internal/self-check?mode=fast
        local sc_ran_checks=0
        local last_sc_ts="${OPS_SERVICE_STATE[${ikey}_SC_LAST_TS]:-0}"
        if [[ "${c_running}" == "true" && "${h_ok}" == "1" ]] && [[ "${force_sc}" == "1" || $(( now_ts - last_sc_ts )) -ge "${sc_interval}" ]]; then
            local sc_token
            sc_token=$(ops_registry_resolve_token "${c}")
            if [[ -n "${sc_url}" ]] && ops_sc_is_real_value "${sc_token}"; then
                local sc_rc=0
                ops_sc_probe_self_check "${sc_url}" "${sc_token}" "fast" "${http_timeout}" "false" || sc_rc=$?
                OPS_SERVICE_STATE["${ikey}_SC_LAST_TS"]="${now_ts}"

                local sc_overall="${OPS_SC_RESULT[overall_status]:-error}"
                local sc_sum_str="ok=${OPS_SC_RESULT[ok]:-0},deg=${OPS_SC_RESULT[degraded]:-0},err=${OPS_SC_RESULT[error]:-0},skip=${OPS_SC_RESULT[skipped]:-0}"
                local sc_bad_list=""
                local db_bad=0

                if [[ ${#OPS_SC_CHECK_NAMES[@]} -gt 0 ]]; then
                    for chk in "${OPS_SC_CHECK_NAMES[@]}"; do
                        local cst="${OPS_SC_CHECK_STATUS[${chk}]:-error}"
                        local ccat="${OPS_SC_CHECK_CAT[${chk}]:-}"
                        if [[ "${ccat}" == "database" && "${cst}" == "error" ]]; then
                            db_bad=1
                        fi
                        if [[ "${cst}" == "error" || "${cst}" == "degraded" ]]; then
                            [[ -n "${sc_bad_list}" ]] && sc_bad_list="${sc_bad_list},"
                            sc_bad_list="${sc_bad_list}${chk}:${cst}"
                        fi
                    done
                fi

                OPS_SERVICE_STATE["${ikey}_SC_OVERALL"]="${sc_overall}"
                OPS_SERVICE_STATE["${ikey}_SC_SUMMARY"]="${sc_sum_str}"
                OPS_SERVICE_STATE["${ikey}_SC_BAD"]="${sc_bad_list}"
                OPS_SERVICE_STATE["${ikey}_SC_LAT"]="${OPS_SC_RESULT[latency_ms]:-0}"
                OPS_SERVICE_STATE["${ikey}_SC_MSG"]="${OPS_SC_RESULT[message]:-}"

                if [[ ${#OPS_SC_CHECK_NAMES[@]} -gt 0 ]]; then
                    sc_ran_checks=1
                    local chk_list_str=""
                    for chk in "${OPS_SC_CHECK_NAMES[@]}"; do
                        [[ -n "${chk_list_str}" ]] && chk_list_str="${chk_list_str},"
                        chk_list_str="${chk_list_str}${chk}"
                        local cst="${OPS_SC_CHECK_STATUS[${chk}]:-error}"
                        local ccrit="${OPS_SC_CHECK_CRIT[${chk}]:-non_critical}"
                        local ccat="${OPS_SC_CHECK_CAT[${chk}]:-}"
                        local cmsg="${OPS_SC_CHECK_MSG[${chk}]:-}"
                        local inh_probe="${inhibit_inst}"
                        if [[ "${enable_inh}" == "true" && "${db_bad}" -eq 1 && "${ccat}" == "scheduler" ]]; then
                            inh_probe=1
                        fi
                        local chk_skey
                        chk_skey=$(_ops_service_sanitize_key "${chk}")
                        active_rule_prefixes["R_${ikey}_sc_${chk_skey}"]=1
                        if [[ "${cst}" == "error" ]]; then
                            local p_sev="WARNING" p_pend="${sc_deg_pending}"
                            if [[ "${ccrit}" == "critical" ]]; then
                                p_sev="CRITICAL"
                                p_pend="${sc_err_pending}"
                            fi
                            _ops_service_eval_rule \
                                "R_${ikey}_sc_${chk_skey}" \
                                "${iid} (self-check:${chk})" \
                                "${sc_url}" 1 0 "${p_sev}" \
                                "自检项 ${chk} 异常: ${cmsg}" "${p_pend}" "${inh_probe}" "${now_ts}" ""
                        elif [[ "${cst}" == "degraded" ]]; then
                            _ops_service_eval_rule \
                                "R_${ikey}_sc_${chk_skey}" \
                                "${iid} (self-check:${chk})" \
                                "${sc_url}" 1 0 "WARNING" \
                                "自检项 ${chk} 降级: ${cmsg}" "${sc_deg_pending}" "${inh_probe}" "${now_ts}" ""
                        else
                            _ops_service_eval_rule \
                                "R_${ikey}_sc_${chk_skey}" \
                                "${iid} (self-check:${chk})" \
                                "${sc_url}" 0 1 "WARNING" \
                                "自检项 ${chk} 已恢复 (${cst})" 1 "${inh_probe}" "${now_ts}" ""
                        fi
                    done
                    OPS_SERVICE_STATE["${ikey}_SC_KNOWN_CHKS"]="${chk_list_str}"
                    _ops_service_eval_rule \
                        "R_${ikey}_sc_endpoint" \
                        "${iid} (/internal/self-check)" \
                        "${sc_url}" 0 1 "CRITICAL" "自检端点恢复正常" 1 "${inhibit_inst}" "${now_ts}" ""
                else
                    local ep_trig=1 ep_rec=0
                    if [[ "${sc_rc}" -eq 0 && "${sc_overall}" == "ok" ]]; then
                        ep_trig=0; ep_rec=1
                    fi
                    _ops_service_eval_rule \
                        "R_${ikey}_sc_endpoint" \
                        "${iid} (/internal/self-check)" \
                        "${sc_url}" "${ep_trig}" "${ep_rec}" "CRITICAL" \
                        "自检端点异常: ${OPS_SC_RESULT[message]:-unknown}" "${sc_err_pending}" "${inhibit_inst}" "${now_ts}" ""
                fi
            elif [[ -n "${sc_url}" ]]; then
                OPS_SERVICE_STATE["${ikey}_SC_OVERALL"]="skipped"
                OPS_SERVICE_STATE["${ikey}_SC_MSG"]="INTERNAL_HEALTH_TOKEN not configured"
            fi
        fi

        # 若本周期未刷新 Layer 3 子项列表，保留历史已知检查项前缀，避免误删状态机
        if [[ "${sc_ran_checks}" -eq 0 ]]; then
            local prev_chks="${OPS_SERVICE_STATE[${ikey}_SC_KNOWN_CHKS]:-}"
            if [[ -n "${prev_chks}" ]]; then
                local -a pchk_arr=()
                local pchk
                IFS=',' read -r -a pchk_arr <<< "${prev_chks}"
                for pchk in "${pchk_arr[@]}"; do
                    [[ -z "${pchk}" ]] && continue
                    active_rule_prefixes["R_${ikey}_sc_$(_ops_service_sanitize_key "${pchk}")"]=1
                done
            fi
        fi
    done

    # 孤儿容器发现
    if [[ "${docker_ok}" -eq 1 && -n "${docker_label}" && "${orphan_alert}" == "true" ]]; then
        local orphans=""
        # shellcheck disable=SC2086
        while IFS=$'\t' read -r ocname ocstatus || [[ -n "${ocname}" ]]; do
            [[ -z "${ocname}" ]] && continue
            if [[ -z "${reg_cnames[${ocname}]+exists}" ]]; then
                [[ -n "${orphans}" ]] && orphans="${orphans}, "
                orphans="${orphans}${ocname}"
            fi
        done < <(${d_cmd} ps -a --filter "label=${docker_label}" --format "{{.Names}}\t{{.Status}}" 2>/dev/null || true)

        if [[ -n "${orphans}" ]]; then
            _ops_service_eval_rule \
                "R_HOST_orphan_containers" \
                "HOST (Unregistered Containers)" \
                "docker://label=${docker_label}" \
                1 0 "WARNING" "发现未注册同标签容器: ${orphans}" 2 0 "${now_ts}" ""
        else
            _ops_service_eval_rule \
                "R_HOST_orphan_containers" \
                "HOST (Unregistered Containers)" \
                "docker://label=${docker_label}" \
                0 1 "WARNING" "所有同标签容器均已纳入监管" 1 0 "${now_ts}" ""
        fi
    fi

    # 清理已注销实例（及已移除自检项）的残留状态键，避免幽灵告警
    local st_k
    for st_k in "${!OPS_SERVICE_STATE[@]}"; do
        if [[ "${st_k}" =~ ^(INST_[A-Za-z0-9_]+)_(DOCKER|HEALTH|SC_LAST_TS|SC_OVERALL|SC_SUMMARY|SC_BAD|SC_LAT|SC_MSG|SC_KNOWN_CHKS|FLAP_UNTIL|RESTART_HIST|INCIDENT_RESTARTS|LAST_RESTART_TS)$ ]]; then
            local k_inst="${BASH_REMATCH[1]}"
            if [[ -z "${reg_ikeys[${k_inst}]+exists}" ]]; then
                unset 'OPS_SERVICE_STATE[$st_k]'
            fi
        elif [[ "${st_k}" =~ ^(R_INST_[A-Za-z0-9_]+)_(STATE|SEV|PEND|RES|FIRST|LAST|STEP|SUM)$ ]]; then
            local r_prefix="${BASH_REMATCH[1]}"
            if [[ -z "${active_rule_prefixes[${r_prefix}]+exists}" ]]; then
                unset 'OPS_SERVICE_STATE[$st_k]'
            fi
        fi
    done
}

# ------------------------------------------------------------------------------
# 6. 评估所有已配置的服务健康探测项 (兼容旧格式 + 新三层实例)
# ------------------------------------------------------------------------------
ops_service_health_evaluate_all() {
    local force_sc="${1:-0}"
    local state_lock="${OPS_SERVICE_STATE_FILE}.lock"
    ops_state_lock_acquire "${state_lock}" 3 || true
    _ops_service_load_state

    # 1) 旧格式 SERVICE_HEALTH_CHECKS
    local raw_checks
    raw_checks=$(ops_config_get "SERVICE_HEALTH_CHECKS" "")
    if [[ -n "${raw_checks}" ]]; then
        local default_consecutive default_cooldown default_timeout
        default_consecutive=$(ops_config_get "SERVICE_HEALTH_CONSECUTIVE" "2")
        default_cooldown=$(ops_config_get "SERVICE_HEALTH_COOLDOWN_MINUTES" "10")
        default_timeout=$(ops_config_get "SERVICE_HEALTH_TIMEOUT_SECONDS" "5")

        local sanitized_checks
        sanitized_checks=$(echo "${raw_checks}" | tr ';' '\n')

        while IFS= read -r item || [[ -n "${item}" ]]; do
            item=$(echo "${item}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
            [[ -z "${item}" || "${item}" =~ ^# ]] && continue

            IFS='|' read -r s_name s_url s_cmd s_req s_cd s_to <<< "${item}"
            [[ -z "${s_name}" || -z "${s_url}" ]] && continue

            local req="${s_req:-$default_consecutive}"
            local cd="${s_cd:-$default_cooldown}"
            local to="${s_to:-$default_timeout}"

            ops_service_health_check_one "${s_name}" "${s_url}" "${s_cmd}" "${req}" "${cd}" "${to}"
        done <<< "${sanitized_checks}"
    fi

    # 2) 新版三层服务实例 (services.d/*.conf)
    _ops_service_eval_registered_instances "${force_sc}"

    # 3) 容器内存指标监测与防 OOM 预警
    ops_service_container_memory_evaluate

    _ops_service_save_state
    ops_state_lock_release
}

# ------------------------------------------------------------------------------
# 7. 容器内存指标监控与告警 (防 V8 堆内存 / 容器 OOM 盲区)
# ------------------------------------------------------------------------------
ops_service_container_memory_evaluate() {
    local threshold
    threshold=$(ops_config_get "ALERT_CONTAINER_MEM_THRESHOLD" "80")
    [[ -z "${threshold}" || "${threshold}" -le 0 ]] && return 0

    local d_cmd=""
    d_cmd=$(_ops_service_get_docker_cmd 2>/dev/null) || return 0

    local stats_raw=""
    # shellcheck disable=SC2086
    if ! stats_raw=$(${d_cmd} stats --no-stream --format "{{.Name}}\t{{.MemPerc}}\t{{.MemUsage}}" 2>/dev/null); then
        return 0
    fi

    local -A active_cmem=()
    local now_ts
    now_ts="$(date +%s)"

    if [[ -n "${stats_raw}" ]]; then
        while IFS=$'\t' read -r c_name c_mem_perc c_mem_usage || [[ -n "${c_name}" ]]; do
            [[ -z "${c_name}" || -z "${c_mem_perc}" ]] && continue

            local clean_perc
            clean_perc=$(echo "${c_mem_perc}" | tr -cd '0-9.')
            [[ -z "${clean_perc}" ]] && continue

            local is_high
            is_high=$(awk -v val="${clean_perc}" -v th="${threshold}" 'BEGIN { print (val >= th) ? 1 : 0 }')

            local s_key
            s_key="CMEM_$(_ops_service_sanitize_key "${c_name}")"
            active_cmem["${s_key}"]=1

            local state_key="${s_key}_STATE"
            local last_alert_key="${s_key}_LAST_ALERT"
            local sev_key="${s_key}_SEV"
            local mem_key="${s_key}_MEM"
            local cur_state="${OPS_SERVICE_STATE[${state_key}]:-NORMAL}"
            local last_alert_ts="${OPS_SERVICE_STATE[${last_alert_key}]:-0}"

            if [[ "${is_high}" -eq 1 ]]; then
                OPS_SERVICE_STATE["${sev_key}"]="WARNING"
                OPS_SERVICE_STATE["${mem_key}"]="${c_mem_perc}"
                if [[ "${cur_state}" != "ALERTED" || $(( now_ts - last_alert_ts )) -ge 1800 ]]; then
                    ops_log_warn "[容器内存告警] 容器 ${c_name} 内存占用达 ${c_mem_perc} (>= 阈值 ${threshold}%)，当前用量: ${c_mem_usage}"
                    ops_webhook_broadcast_service "${c_name}" "Docker Container Memory" "${c_mem_perc}" "容器内存占比达 ${c_mem_perc} (当前用量: ${c_mem_usage}, 预警阈值: ${threshold}%)，存在 OOM 崩溃风险，请及时排查！" 0 "" "WARNING"
                    OPS_SERVICE_STATE["${state_key}"]="ALERTED"
                    OPS_SERVICE_STATE["${last_alert_key}"]="${now_ts}"
                fi
            else
                if [[ "${cur_state}" == "ALERTED" ]]; then
                    ops_log_info "[容器内存恢复] 容器 ${c_name} 内存已回落至安全水位 (${c_mem_perc} < ${threshold}%)"
                    ops_webhook_broadcast_service "${c_name}" "Docker Container Memory" "${c_mem_perc}" "容器内存已恢复至安全水位 (${c_mem_perc} < ${threshold}%, 当前用量: ${c_mem_usage})" 1 "" "INFO"
                    OPS_SERVICE_STATE["${state_key}"]="NORMAL"
                fi
                unset "OPS_SERVICE_STATE[${sev_key}]" "OPS_SERVICE_STATE[${mem_key}]"
            fi
        done <<< "${stats_raw}"
    fi

    # 清理已销毁/停止容器残留的 CMEM_* 状态键，避免幽灵告警
    local ck
    for ck in "${!OPS_SERVICE_STATE[@]}"; do
        if [[ "${ck}" =~ ^(CMEM_[A-Za-z0-9_]+)_(STATE|LAST_ALERT|SEV|MEM)$ ]]; then
            local c_prefix="${BASH_REMATCH[1]}"
            if [[ -z "${active_cmem[${c_prefix}]+exists}" ]]; then
                unset "OPS_SERVICE_STATE[${ck}]"
            fi
        fi
    done
}

# ------------------------------------------------------------------------------
# 8. 查询所有服务健康的整体状态 (NORMAL / WARN / CRITICAL)
# ------------------------------------------------------------------------------
ops_service_health_get_overall_status() {
    _ops_service_load_state

    local overall="NORMAL"
    local k
    for k in "${!OPS_SERVICE_STATE[@]}"; do
        if [[ "${k}" == R_*_STATE ]]; then
            local val="${OPS_SERVICE_STATE[${k}]}"
            local base="${k%_STATE}"
            local sev="${OPS_SERVICE_STATE[${base}_SEV]:-WARNING}"
            if [[ "${val}" == "FIRING" ]]; then
                if [[ "${sev}" == "CRITICAL" ]]; then
                    echo "CRITICAL"
                    return 0
                fi
                overall="WARN"
            elif [[ "${val}" == "PENDING" ]]; then
                overall="WARN"
            fi
        elif [[ "${k}" == CMEM_*_STATE ]]; then
            local val="${OPS_SERVICE_STATE[${k}]}"
            local base="${k%_STATE}"
            local sev="${OPS_SERVICE_STATE[${base}_SEV]:-WARNING}"
            if [[ "${val}" == "ALERTED" ]]; then
                if [[ "${sev}" == "CRITICAL" ]]; then
                    echo "CRITICAL"
                    return 0
                fi
                overall="WARN"
            fi
        elif [[ "${k}" == *"_STATE" ]]; then
            local val="${OPS_SERVICE_STATE[${k}]}"
            if [[ "${val}" == "COOLDOWN" || "${val}" == "ALERTED" ]]; then
                echo "CRITICAL"
                return 0
            elif [[ "${val}" == "SUSPECTED" ]]; then
                overall="WARN"
            fi
        fi
    done

    echo "${overall}"
}

ops_get_combined_overall_status() {
    local host_st="NORMAL" svc_st="NORMAL"
    if declare -f ops_alert_get_overall_status >/dev/null 2>&1; then
        host_st=$(ops_alert_get_overall_status)
    fi
    if declare -f ops_service_health_get_overall_status >/dev/null 2>&1; then
        svc_st=$(ops_service_health_get_overall_status)
    fi

    if [[ "${host_st}" == "CRITICAL" || "${svc_st}" == "CRITICAL" ]]; then
        echo "CRITICAL"
    elif [[ "${host_st}" == "WARN" || "${svc_st}" == "WARN" ]]; then
        echo "WARN"
    else
        echo "NORMAL"
    fi
}

# ------------------------------------------------------------------------------
# 9. 发布/启动前置依赖检查与深度自检验真 (ops health verify <id>)
# ------------------------------------------------------------------------------
_ops_service_extract_db_host_port() {
    local db_url="$1"
    [[ -z "${db_url}" ]] && return 0
    local scheme="${db_url%%://*}"
    scheme=$(printf '%s' "${scheme}" | tr '[:upper:]' '[:lower:]')
    local default_port="3306"
    case "${scheme}" in
        postgres|postgresql) default_port="5432" ;;
        redis|rediss) default_port="6379" ;;
        mongodb|mongodb+srv) default_port="27017" ;;
    esac
    local stripped="${db_url#*://}"
    stripped="${stripped#*@}"
    local hostport="${stripped%%/*}"
    hostport="${hostport%%\?*}"
    local db_h="${hostport%%:*}"
    local db_p=""
    if [[ "${hostport}" == *:* ]]; then
        db_p="${hostport#*:}"
        db_p="${db_p//[^0-9]/}"
    fi
    [[ -z "${db_p}" ]] && db_p="${default_port}"
    local lower_h
    lower_h=$(printf '%s' "${db_h}" | tr '[:upper:]' '[:lower:]')
    if [[ "${lower_h}" == "127.0.0.1" || "${lower_h}" == "localhost" || "${lower_h}" == "host.docker.internal" ]]; then
        echo "127.0.0.1:${db_p}"
    fi
}

_ops_service_tcp_check() {
    local host="$1"
    local port="$2"
    if timeout 1 bash -c "exec 3<>/dev/tcp/${host}/${port}" >/dev/null 2>&1; then
        return 0
    elif command -v nc >/dev/null 2>&1 && nc -z -w 1 "${host}" "${port}" >/dev/null 2>&1; then
        return 0
    fi
    return 1
}

ops_service_verify() {
    local instance_id="" check_preflight="yes" notify_on_fail="yes" mode="full"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --skip-preflight) check_preflight="no"; shift ;;
            --no-alert) notify_on_fail="no"; shift ;;
            --mode) mode="${2:-full}"; shift 2 ;;
            -h|--help)
                echo "用法: ops health verify <实例ID> [--skip-preflight] [--no-alert] [--mode fast|full]"
                return 0
                ;;
            *)
                if [[ -z "${instance_id}" ]]; then
                    instance_id="$1"; shift
                else
                    ops_log_err "未知参数: $1"
                    return 1
                fi
                ;;
        esac
    done

    if [[ -z "${instance_id}" ]]; then
        ops_log_err "请指定实例 ID: ops health verify <实例ID>"
        return 1
    fi
    if ! ops_registry_is_valid_id "${instance_id}"; then
        ops_log_err "实例 ID 非法: ${instance_id}"
        return 1
    fi

    if [[ "${mode}" != "fast" && "${mode}" != "full" ]]; then
        ops_log_err "无效 --mode 参数 '${mode}'，仅支持 fast 或 full"
        return 1
    fi

    local conf_file="${OPS_SERVICES_DIR}/${instance_id}.conf"
    if [[ ! -f "${conf_file}" ]]; then
        ops_log_err "未找到实例配置: ${conf_file}"
        return 1
    fi

    local work_dir env_file cname host_port hurl sc_url alert_prefix abs_env
    work_dir=$(ops_registry_get_var "${conf_file}" "WORK_DIR" "")
    env_file=$(ops_registry_get_var "${conf_file}" "ENV_FILE" "")
    cname=$(ops_registry_get_var "${conf_file}" "CONTAINER_NAME" "")
    host_port=$(ops_registry_get_var "${conf_file}" "HOST_PORT" "4000")
    hurl=$(ops_registry_get_var "${conf_file}" "HEALTH_URL" "http://127.0.0.1:${host_port}/health")
    sc_url=$(ops_registry_get_var "${conf_file}" "SELF_CHECK_URL" "http://127.0.0.1:${host_port}/internal/self-check")
    alert_prefix=$(ops_registry_get_var "${conf_file}" "ALERT_PREFIX" "[${instance_id}]")
    abs_env=$(ops_registry_resolve_abs_env "${work_dir}" "${env_file}")

    local min_disk db_wait_sec health_wait_sec sc_retries sc_retry_int allow_deg http_timeout
    min_disk=$(ops_config_get "PREFLIGHT_MIN_FREE_DISK_MB" "1024")
    db_wait_sec=$(ops_config_get "PREFLIGHT_LOCAL_DB_WAIT_SEC" "45")
    health_wait_sec=$(ops_config_get "STARTUP_HEALTH_WAIT_SEC" "60")
    sc_retries=$(ops_config_get "STARTUP_SELF_CHECK_RETRIES" "3")
    sc_retry_int=$(ops_config_get "STARTUP_RETRY_INTERVAL_SEC" "10")
    allow_deg=$(ops_config_get "STARTUP_ALLOW_DEGRADED" "true")
    http_timeout=$(ops_config_get "PROBE_HTTP_TIMEOUT_SEC" "5")

    local d_cmd=""
    d_cmd=$(_ops_service_get_docker_cmd 2>/dev/null || true)

    if [[ "${check_preflight}" == "yes" ]]; then
        ops_log_info "[${instance_id}] 执行前置依赖检查..."
        if [[ -z "${d_cmd}" ]]; then
            ops_log_err "[${instance_id}] Docker Daemon 尚未就绪或无访问权限"
            return 1
        fi

        local check_path="${work_dir:-/}"
        [[ ! -d "${check_path}" ]] && check_path="/"
        local free_mb
        free_mb=$(df -Pm "${check_path}" 2>/dev/null | awk 'NR==2 {print $4}' || echo "")
        if [[ -n "${free_mb}" && "${min_disk}" -gt 0 && "${free_mb}" -lt "${min_disk}" ]]; then
            ops_log_err "[${instance_id}] 磁盘剩余空间不足 (${free_mb}MB < ${min_disk}MB)"
            return 1
        fi

        if [[ -n "${abs_env}" && -f "${abs_env}" ]]; then
            local db_url db_hp
            db_url=$(ops_sc_parse_dotenv_get "${abs_env}" "DATABASE_URL" "")
            db_hp=$(_ops_service_extract_db_host_port "${db_url}")
            if [[ -n "${db_hp}" ]]; then
                local db_h="${db_hp%:*}" db_p="${db_hp#*:}"
                ops_log_info "[${instance_id}] 等待本机数据库 ${db_h}:${db_p} 就绪..."
                local db_ready="no" i
                for ((i=1; i<=db_wait_sec; i++)); do
                    if _ops_service_tcp_check "${db_h}" "${db_p}"; then
                        db_ready="yes"
                        break
                    fi
                    sleep 1
                done
                if [[ "${db_ready}" != "yes" ]]; then
                    ops_log_err "[${instance_id}] 等待本机数据库 (${db_h}:${db_p}) 超时 (${db_wait_sec}s)"
                    return 1
                fi
                ops_log_info "[${instance_id}] 本机数据库端口 ${db_h}:${db_p} 已就绪"
            fi
        fi
    fi

    ops_log_info "[${instance_id}] 等待轻量探活就绪 (${hurl})..."
    local health_ok="no" max_polls=$(( (health_wait_sec + 1) / 2 )) p_idx
    [[ "${max_polls}" -lt 1 ]] && max_polls=1
    local last_h_msg="" last_h_code="000" last_h_lat="0"
    for ((p_idx=1; p_idx<=max_polls; p_idx++)); do
        local hres h_ok
        hres=$(ops_sc_probe_health "${hurl}" "${http_timeout}" || true)
        IFS='|' read -r h_ok last_h_lat last_h_code last_h_msg <<< "${hres}"
        if [[ "${h_ok}" == "1" ]]; then
            health_ok="yes"
            break
        fi
        [[ "${p_idx}" -lt "${max_polls}" ]] && sleep 2
    done

    if [[ "${health_ok}" != "yes" ]]; then
        ops_log_err "[${instance_id}] /health 探活超时 (${health_wait_sec}s, 最后状态: HTTP ${last_h_code} ${last_h_msg})"
        if [[ "${notify_on_fail}" == "yes" ]]; then
            ops_webhook_broadcast_service "${alert_prefix} ${instance_id}" "${hurl}" "${last_h_code}" "verify 验真失败 (/health 超时: ${last_h_msg})" 0 "${cname}" "CRITICAL"
        fi
        return 1
    fi
    ops_log_info "[${instance_id}] /health 返回 HTTP ${last_h_code} (${last_h_lat}ms)"

    local token
    token=$(ops_registry_resolve_token "${conf_file}")
    if ! ops_sc_is_real_value "${token}"; then
        ops_log_warn "[${instance_id}] 未配置有效 INTERNAL_HEALTH_TOKEN，跳过深度自检仅校验 /health。"
        return 0
    fi

    ops_log_info "[${instance_id}] 执行内部深度自检验真 (${sc_url}?mode=${mode})..."
    local verify_passed="no" attempt=1 last_http="000" detail=""
    for ((attempt=1; attempt<=sc_retries; attempt++)); do
        local sc_rc=0
        ops_sc_probe_self_check "${sc_url}" "${token}" "${mode}" "${http_timeout}" "false" || sc_rc=$?
        last_http="${OPS_SC_RESULT[http_code]:-000}"
        local overall="${OPS_SC_RESULT[overall_status]:-error}"

        local bad_parts=()
        if [[ ${#OPS_SC_CHECK_NAMES[@]} -gt 0 ]]; then
            for chk in "${OPS_SC_CHECK_NAMES[@]}"; do
                local cst="${OPS_SC_CHECK_STATUS[${chk}]:-}"
                if [[ "${cst}" == "error" || "${cst}" == "degraded" ]]; then
                    bad_parts+=("${chk}=${cst}(${OPS_SC_CHECK_MSG[${chk}]:-})")
                fi
            done
        fi
        if [[ ${#bad_parts[@]} -gt 0 ]]; then
            detail=$(IFS='; '; echo "${bad_parts[*]}")
        elif [[ -n "${OPS_SC_RESULT[message]:-}" ]]; then
            detail="${OPS_SC_RESULT[message]}"
        else
            detail="all checks ok"
        fi

        if [[ "${sc_rc}" -eq 0 && "${last_http}" == "200" && "${overall}" == "ok" ]]; then
            ops_log_info "[${instance_id}] 深度自检验真全部通过 (${detail})"
            verify_passed="yes"
            break
        elif [[ "${sc_rc}" -eq 0 && "${last_http}" == "200" && "${overall}" == "degraded" && "${allow_deg}" == "true" ]]; then
            ops_log_warn "[${instance_id}] 深度自检局部降级放行: ${detail}"
            if [[ "${notify_on_fail}" == "yes" ]]; then
                ops_webhook_broadcast_service "${alert_prefix} ${instance_id}" "${sc_url}" "200 (degraded)" "启动/发布验真局部降级放行: ${detail}" 0 "${cname}" "WARNING"
            fi
            verify_passed="yes"
            break
        elif [[ "${last_http}" == "401" || "${last_http}" == "403" ]]; then
            ops_log_err "[${instance_id}] 自检验真鉴权/访问控制失败 (HTTP ${last_http}): ${detail}"
            break
        else
            ops_log_warn "[${instance_id}] 自检验真第 ${attempt}/${sc_retries} 次未通过 (HTTP ${last_http}, overall=${overall}): ${detail}"
            if [[ "${attempt}" -lt "${sc_retries}" ]]; then
                sleep "${sc_retry_int}"
            fi
        fi
    done

    if [[ "${verify_passed}" != "yes" ]]; then
        ops_log_err "[${instance_id}] 深度自检验真失败 (HTTP ${last_http}): ${detail}"
        if [[ "${notify_on_fail}" == "yes" ]]; then
            ops_webhook_broadcast_service "${alert_prefix} ${instance_id}" "${sc_url}" "${last_http}" "深度自检验真失败: ${detail}" 0 "${cname}" "CRITICAL"
        fi
        return 1
    fi

    return 0
}

# ------------------------------------------------------------------------------
# 10. 日志查看助手 (ops health logs [id])
# ------------------------------------------------------------------------------
ops_service_logs() {
    local target="${1:-}"
    local lines="${2:-30}"
    local d_cmd=""
    d_cmd=$(_ops_service_get_docker_cmd 2>/dev/null || true)

    if [[ -n "${target}" ]]; then
        if ! ops_registry_is_valid_id "${target}"; then
            ops_log_err "实例 ID 非法: ${target}"
            return 1
        fi
        local conf="${OPS_SERVICES_DIR}/${target}.conf"
        if [[ ! -f "${conf}" ]]; then
            ops_log_err "未找到已注册实例: ${target}"
            return 1
        fi
        local cname
        cname=$(ops_registry_get_var "${conf}" "CONTAINER_NAME" "")
        if [[ -z "${d_cmd}" || -z "${cname}" ]]; then
            ops_log_err "Docker 不可用或容器名为空"
            return 1
        fi
        # shellcheck disable=SC2086
        ${d_cmd} logs --tail "${lines}" "${cname}"
        return 0
    fi

    echo -e "${COLOR_BOLD}=== Ops-Monitor 已注册容器最新日志 ===${COLOR_RESET}"
    local confs=() c
    while IFS= read -r c; do
        [[ -n "${c}" ]] && confs+=("${c}")
    done < <(ops_registry_list_confs)

    if [[ ${#confs[@]} -eq 0 ]]; then
        echo "  (暂无已注册服务实例)"
        return 0
    fi

    for c in "${confs[@]}"; do
        local iid cname
        iid=$(ops_registry_get_var "${c}" "INSTANCE_ID" "")
        cname=$(ops_registry_get_var "${c}" "CONTAINER_NAME" "")
        echo -e "${COLOR_CYAN}--- [${iid} | ${cname}] ---${COLOR_RESET}"
        if [[ -n "${d_cmd}" && -n "${cname}" ]]; then
            # shellcheck disable=SC2086
            ${d_cmd} logs --tail 15 "${cname}" 2>&1 || echo "  (无法读取容器日志)"
        else
            echo "  (Docker 不可用)"
        fi
    done
}

# ------------------------------------------------------------------------------
# 11. CLI 综合大盘与子命令分发 (ops health / ops service)
# ------------------------------------------------------------------------------
ops_service_health_print_help() {
    cat <<EOF
${COLOR_BOLD}Ops-Monitor 容器化服务三层健康检查与自愈中心 (ops health / ops service)${COLOR_RESET}

${COLOR_BOLD}用法:${COLOR_RESET}
  ops health [status]               [默认] 实时探测并展示三层健康大盘 (Docker + /health + /internal/self-check)
  ops health register [选项]        注册容器化服务实例 (支持自动解析 .env 的 PORT/CONTAINER_NAME/TOKEN)
  ops health unregister <实例ID>    注销已注册实例
  ops health list                   查看所有已注册实例清单
  ops health verify <实例ID> [选项] 执行前置检查 + /health + /internal/self-check?mode=full 发布验真
  ops health silence <ID> <秒|off>  设置/解除维护静默 (发布重启期间屏蔽告警与自动重启)
  ops health logs [实例ID] [行数]   查看已注册容器日志
  ops health -h, --help             显示此帮助信息
EOF
}

ops_service_health_render_overview() {
    _ops_service_load_state
    local raw_checks
    raw_checks=$(ops_config_get "SERVICE_HEALTH_CHECKS" "")
    local timeout_sec
    timeout_sec=$(ops_config_get "PROBE_HTTP_TIMEOUT_SEC" "")
    [[ -z "${timeout_sec}" ]] && timeout_sec=$(ops_config_get "SERVICE_HEALTH_TIMEOUT_SECONDS" "5")

    local -a reg_confs=()
    local c
    while IFS= read -r c; do
        [[ -n "${c}" ]] && reg_confs+=("${c}")
    done < <(ops_registry_list_confs)

    echo -e "${COLOR_BOLD}================================================================================${COLOR_RESET}"
    echo -e "${COLOR_BOLD}        Ops-Monitor 三层服务健康检查与自愈大盘 (API Spec v1.0)                ${COLOR_RESET}"
    echo -e "${COLOR_BOLD}================================================================================${COLOR_RESET}"

    if [[ ${#reg_confs[@]} -eq 0 && -z "${raw_checks}" ]]; then
        echo -e "  ${COLOR_YELLOW}💡 提示: 暂未注册任何容器服务实例或传统健康探测规则。${COLOR_RESET}"
        echo ""
        echo -e "  推荐接入方式（对齐 Guardian API Spec v1.0）:"
        echo -e "    ${COLOR_CYAN}ops health register --id prod --dir /app/my-project --env .env${COLOR_RESET}"
        echo -e "  或快速指定容器与端口:"
        echo -e "    ${COLOR_CYAN}ops health register --id api --container my-api --port 4000${COLOR_RESET}"
        echo -e "${COLOR_BOLD}================================================================================${COLOR_RESET}"
        return 0
    fi

    local d_cmd="" docker_ok=0
    if d_cmd=$(_ops_service_get_docker_cmd 2>/dev/null); then
        docker_ok=1
    fi

    if [[ ${#reg_confs[@]} -gt 0 ]]; then
        echo -e "  ${COLOR_BOLD}[Layer 1-3 已注册实例]${COLOR_RESET} 共 ${#reg_confs[@]} 个  |  Docker 引擎: $([[ "${docker_ok}" -eq 1 ]] && echo -e "${COLOR_GREEN}OK${COLOR_RESET}" || echo -e "${COLOR_RED}DOWN${COLOR_RESET}")"

        local idx=0 now_ts
        now_ts=$(date +%s)
        for c in "${reg_confs[@]}"; do
            local enabled
            enabled=$(ops_registry_get_var "${c}" "ENABLED" "true")
            [[ "${enabled}" != "true" ]] && continue
            idx=$(( idx + 1 ))

            local iid cname port hurl sc_url stage chain rmode
            iid=$(ops_registry_get_var "${c}" "INSTANCE_ID" "")
            cname=$(ops_registry_get_var "${c}" "CONTAINER_NAME" "")
            port=$(ops_registry_get_var "${c}" "HOST_PORT" "")
            hurl=$(ops_registry_get_var "${c}" "HEALTH_URL" "")
            sc_url=$(ops_registry_get_var "${c}" "SELF_CHECK_URL" "")
            stage=$(ops_registry_get_var "${c}" "STAGE_LABEL" "")
            chain=$(ops_registry_get_var "${c}" "CHAIN_LABEL" "")
            rmode=$(ops_registry_get_var "${c}" "RESTART_MODE" "docker")

            local ikey
            ikey="INST_$(_ops_service_sanitize_key "${iid}")"

            # Layer 1 实时探查
            local c_exists="0" c_running="false" c_status="docker_down" c_health="none" c_oom="false" c_restarts="0" c_exit="0" _
            if [[ "${docker_ok}" -eq 1 && -n "${cname}" ]]; then
                local insp
                insp=$(ops_sc_docker_inspect "${cname}" "${d_cmd}" || true)
                IFS='|' read -r c_exists c_running c_status c_health c_oom c_restarts c_exit _ <<< "${insp}"
            fi

            # Layer 2 实时探查
            local h_ok="0" h_lat="0" h_code="000" h_msg="not running"
            if [[ "${c_running}" == "true" ]]; then
                local hres
                hres=$(ops_sc_probe_health "${hurl}" "${timeout_sec}" || true)
                IFS='|' read -r h_ok h_lat h_code h_msg <<< "${hres}"
            fi

            # Layer 3 实时探查 (fast 模式)
            local sc_overall="N/A" sc_detail="" sc_bad_str="" sc_lat="0"
            local token
            token=$(ops_registry_resolve_token "${c}")
            if [[ "${c_running}" == "true" && "${h_ok}" == "1" && -n "${sc_url}" ]]; then
                if ops_sc_is_real_value "${token}"; then
                    ops_sc_probe_self_check "${sc_url}" "${token}" "fast" "${timeout_sec}" "false" || true
                    sc_overall="${OPS_SC_RESULT[overall_status]:-error}"
                    sc_lat="${OPS_SC_RESULT[latency_ms]:-0}"
                    sc_detail="(ok=${OPS_SC_RESULT[ok]:-0}, deg=${OPS_SC_RESULT[degraded]:-0}, err=${OPS_SC_RESULT[error]:-0}, skip=${OPS_SC_RESULT[skipped]:-0})"
                    local -a b_arr=()
                    if [[ ${#OPS_SC_CHECK_NAMES[@]} -gt 0 ]]; then
                        for chk in "${OPS_SC_CHECK_NAMES[@]}"; do
                            local cst="${OPS_SC_CHECK_STATUS[${chk}]:-}"
                            if [[ "${cst}" == "error" || "${cst}" == "degraded" ]]; then
                                b_arr+=("${chk}:${cst}")
                            fi
                        done
                    fi
                    if [[ ${#b_arr[@]} -gt 0 ]]; then
                        sc_bad_str=$(IFS=', '; echo "${b_arr[*]}")
                    elif [[ "${sc_overall}" == "error" && -n "${OPS_SC_RESULT[message]:-}" ]]; then
                        sc_bad_str="${OPS_SC_RESULT[message]}"
                    fi
                else
                    sc_overall="SKIPPED"
                    sc_bad_str="未配置 INTERNAL_HEALTH_TOKEN"
                fi
            fi

            local sil_res sil_flag sil_rem
            sil_res=$(ops_service_is_silenced "${iid}" || true)
            IFS='|' read -r sil_flag sil_rem <<< "${sil_res}"
            local flap_until="${OPS_SERVICE_STATE[${ikey}_FLAP_UNTIL]:-0}"
            local is_flapping=0
            [[ "${now_ts}" -lt "${flap_until}" ]] && is_flapping=1

            local badge="${COLOR_GREEN}● 正常运行${COLOR_RESET}"
            if [[ "${c_running}" != "true" || "${h_ok}" != "1" || "${sc_overall}" == "error" || "${is_flapping}" -eq 1 ]]; then
                badge="${COLOR_RED}✖ 异常${COLOR_RESET}"
            elif [[ "${c_health}" == "unhealthy" || "${sc_overall}" == "degraded" || "${sil_flag}" -eq 1 ]]; then
                badge="${COLOR_YELLOW}▲ 预警${COLOR_RESET}"
            fi

            local tag="${stage}"
            [[ -n "${chain}" ]] && tag="${tag} | ${chain}"
            local flap_txt=""
            [[ "${is_flapping}" -eq 1 ]] && flap_txt=" ${COLOR_RED}[FLAPPING 熔断中]${COLOR_RESET}"
            local sil_txt="关闭"
            [[ "${sil_flag}" -eq 1 ]] && sil_txt="${COLOR_YELLOW}开启 (余 ${sil_rem}s)${COLOR_RESET}"

            echo ""
            echo -e "  ${COLOR_BOLD}${idx}) ${iid}${COLOR_RESET} [${tag:-default}]  ${badge}${flap_txt}"
            echo -e "     容器/端口 : ${cname} (status=${c_status}, health=${c_health}, restarts=${c_restarts}, oom=${c_oom}) | 127.0.0.1:${port}"
            echo -e "     HTTP 探活 : $([[ "${h_ok}" == "1" ]] && echo -e "${COLOR_GREEN}OK${COLOR_RESET}" || echo -e "${COLOR_RED}FAIL${COLOR_RESET}") (${h_lat}ms, HTTP ${h_code}, ${h_msg})"
            echo -e "     深度自检  : $(printf '%s' "${sc_overall}" | tr '[:lower:]' '[:upper:]') (${sc_lat}ms) ${sc_detail}"
            [[ -n "${sc_bad_str}" ]] && echo -e "     异常详情  : ${COLOR_YELLOW}${sc_bad_str}${COLOR_RESET}"
            echo -e "     自愈/静默 : 重启=${rmode} | 维护静默=${sil_txt}"
        done
    fi

    # 未注册同标签孤儿容器检查展示
    local docker_label
    docker_label=$(ops_config_get "DOCKER_SERVICE_LABEL" "")
    if [[ "${docker_ok}" -eq 1 && -n "${docker_label}" ]]; then
        local -A ui_reg_cnames=()
        for c in "${reg_confs[@]}"; do
            local ucname
            ucname=$(ops_registry_get_var "${c}" "CONTAINER_NAME" "")
            [[ -n "${ucname}" ]] && ui_reg_cnames["${ucname}"]=1
        done
        local -a orphan_lines=()
        # shellcheck disable=SC2086
        while IFS=$'\t' read -r ocname ocstatus || [[ -n "${ocname}" ]]; do
            [[ -z "${ocname}" ]] && continue
            if [[ -z "${ui_reg_cnames[${ocname}]+exists}" ]]; then
                orphan_lines+=("${ocname} (${ocstatus})")
            fi
        done < <(${d_cmd} ps -a --filter "label=${docker_label}" --format "{{.Names}}\t{{.Status}}" 2>/dev/null || true)

        if [[ ${#orphan_lines[@]} -gt 0 ]]; then
            echo ""
            echo -e "  ${COLOR_YELLOW}[⚠️ 未注册同标签孤儿容器]${COLOR_RESET}"
            local ol
            for ol in "${orphan_lines[@]}"; do
                echo -e "    - ${ol}"
            done
        fi
    fi

    if [[ -n "${raw_checks}" ]]; then
        echo ""
        echo -e "  ${COLOR_BOLD}[传统配置规则 SERVICE_HEALTH_CHECKS]${COLOR_RESET}"
        printf "  %-20s %-32s %-10s %-12s\n" "服务名称" "探测地址" "HTTP状态" "运行状况"
        echo -e "  ------------------------------------------------------------------------------"

        local sanitized_checks
        sanitized_checks=$(echo "${raw_checks}" | tr ';' '\n')

        while IFS= read -r item || [[ -n "${item}" ]]; do
            item=$(echo "${item}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
            [[ -z "${item}" || "${item}" =~ ^# ]] && continue

            IFS='|' read -r s_name s_url s_cmd s_req s_cd s_to <<< "${item}"
            [[ -z "${s_name}" || -z "${s_url}" ]] && continue

            local to="${s_to:-$timeout_sec}"
            local hres h_ok h_lat http_code h_msg
            hres=$(ops_sc_probe_health "${s_url}" "${to}" || true)
            IFS='|' read -r h_ok h_lat http_code h_msg <<< "${hres}"

            local status_label
            if [[ "${h_ok}" == "1" ]]; then
                status_label="${COLOR_GREEN}● 正常 (${h_lat}ms)${COLOR_RESET}"
            else
                status_label="${COLOR_RED}✖ 异常 (DOWN)${COLOR_RESET}"
            fi

            local display_url="${s_url}"
            if [[ "${#display_url}" -gt 30 ]]; then
                display_url="${display_url:0:27}..."
            fi

            printf "  %-20s %-32s %-10s %-12b\n" "${s_name}" "${display_url}" "${http_code}" "${status_label}"
            if [[ -n "${s_cmd}" ]]; then
                echo -e "    ${COLOR_DIM}↳ 自愈动作: ${s_cmd}${COLOR_RESET}"
            fi
        done <<< "${sanitized_checks}"
    fi

    echo -e "${COLOR_BOLD}================================================================================${COLOR_RESET}"
}

ops_service_health_cli() {
    local sub="${1:-status}"
    shift 2>/dev/null || true

    case "${sub}" in
        register)
            ops_registry_register "$@"
            ;;
        unregister|rm|remove)
            ops_registry_unregister "$@"
            ;;
        list|ls)
            ops_registry_list "$@"
            ;;
        verify)
            ops_service_verify "$@"
            ;;
        silence)
            ops_service_silence "$@"
            ;;
        logs|log)
            ops_service_logs "$@"
            ;;
        -h|--help|help)
            ops_service_health_print_help
            ;;
        status|"")
            ops_service_health_render_overview
            ;;
        *)
            ops_log_err "未知子命令: ${sub} (运行 'ops health --help' 查看帮助)"
            return 1
            ;;
    esac
}
