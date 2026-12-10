#!/usr/bin/env bash
# ==============================================================================
# Ops-Monitor 统一自检协议解析与探针引擎 (lib/self_check.sh)
# 严格遵循 Zero-Dependency 原则 (纯 Bash + awk + curl，无 Python/jq 依赖)
# 对齐 Self-Check API Specification v1.0 (/health & /internal/self-check)
# ==============================================================================

if [[ -n "${_OPS_SELF_CHECK_SH_LOADED:-}" ]]; then
    return 0 2>/dev/null || exit 0
fi
_OPS_SELF_CHECK_SH_LOADED=1

_SC_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${_SC_LIB_DIR}/common.sh"
unset _SC_LIB_DIR

# ------------------------------------------------------------------------------
# 1. 值校验、脱敏与文本清洗
# ------------------------------------------------------------------------------
ops_sc_is_real_value() {
    local val="${1:-}"
    # 去除首尾空白
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    [[ -z "${val}" ]] && return 1

    local lower
    lower=$(printf '%s' "${val}" | tr '[:upper:]' '[:lower:]')
    case "${lower}" in
        \<*|your-*|replace_with_*|replace-with-*|disabled)
            return 1
            ;;
    esac
    if [[ "${lower}" == *generate_32_byte* || "${lower}" == *replace_with_* || "${lower}" == *placeholder* ]]; then
        return 1
    fi
    return 0
}

ops_sc_mask_secret() {
    local val="${1:-}"
    local len=${#val}
    if [[ -z "${val}" ]]; then
        echo "-"
    elif [[ "${len}" -le 4 ]]; then
        echo "****"
    else
        echo "****${val: -4}"
    fi
}

ops_sc_mask_url() {
    local url="${1:-}"
    if [[ -z "${url}" ]]; then
        echo "-"
        return 0
    fi
    if [[ "${url}" =~ ^(https?://[^/]+)(/.*)$ ]]; then
        local origin="${BASH_REMATCH[1]}"
        local path="${BASH_REMATCH[2]}"
        local tail="****"
        if [[ ${#path} -ge 4 ]]; then
            tail="${path: -4}"
        fi
        echo "${origin}/...****${tail}"
    else
        echo "****"
    fi
}

ops_sc_sanitize_text() {
    local raw="${1:-}"
    local max_len="${2:-200}"
    local cleaned
    # 使用 POSIX 兼容字符类匹配大小写，避免依赖 GNU sed 的 I 标志
    cleaned=$(printf '%s' "${raw}" | tr '\r\n\t' '   ' | sed -E \
        -e 's/([Bb][Ee][Aa][Rr][Ee][Rr][[:space:]]+)[A-Za-z0-9._~+/-]+=*/\1***REDACTED***/g' \
        -e 's/([A-Za-z0-9_]*([Tt][Oo][Kk][Ee][Nn]|[Ss][Ee][Cc][Rr][Ee][Tt]|[Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]|[Pp][Aa][Ss][Ss][Ww][Dd]|[Aa][Pp][Ii][Kk][Ee][Yy]|[Aa][Pp][Ii]_[Kk][Ee][Yy])[A-Za-z0-9_]*[[:space:]]*[:=][[:space:]]*)[^[:space:],;"'"'"'\}]+/\1***REDACTED***/g' \
        -e 's#(https?://)[^/@:[:space:]]+:[^/@[:space:]]+@#\1***:***@#g')
    if [[ ${#cleaned} -gt ${max_len} ]]; then
        cleaned="${cleaned:0:${max_len}}..."
    fi
    printf '%s' "${cleaned}"
}

# ------------------------------------------------------------------------------
# 2. 安全 .env 解析器 (禁止 eval/source，防命令注入)
# ------------------------------------------------------------------------------
ops_sc_parse_dotenv_get() {
    local file_path="$1"
    local target_key="$2"
    local default_val="${3:-}"

    if [[ -z "${file_path}" || ! -f "${file_path}" || -z "${target_key}" ]]; then
        printf '%s' "${default_val}"
        return 0
    fi

    local val="" found=0
    while IFS= read -r raw_line || [[ -n "${raw_line}" ]]; do
        # 去除 CRLF 与首尾空白
        raw_line="${raw_line%$'\r'}"
        local line="${raw_line#"${raw_line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"

        [[ -z "${line}" || "${line}" =~ ^# ]] && continue
        if [[ "${line}" == export\ * ]]; then
            line="${line#export }"
            line="${line#"${line%%[![:space:]]*}"}"
        fi

        if [[ "${line}" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
            local k="${BASH_REMATCH[1]}"
            local v="${BASH_REMATCH[2]}"
            [[ "${k}" != "${target_key}" ]] && continue

            v="${v#"${v%%[![:space:]]*}"}"
            v="${v%"${v##*[![:space:]]}"}"

            if [[ "${v}" =~ ^\"(.*)\"([[:space:]]+#.*)?$ ]]; then
                v="${BASH_REMATCH[1]}"
            elif [[ "${v}" =~ ^\'(.*)\'([[:space:]]+#.*)?$ ]]; then
                v="${BASH_REMATCH[1]}"
            elif [[ "${v}" == *" #"* ]]; then
                v="${v%% #*}"
                v="${v%"${v##*[![:space:]]}"}"
            fi

            val="${v}"
            found=1
        fi
    done < "${file_path}"

    if [[ "${found}" -eq 1 ]]; then
        printf '%s' "${val}"
    else
        printf '%s' "${default_val}"
    fi
}

# ------------------------------------------------------------------------------
# 3. 纯 AWK 零依赖 JSON 解析器
# 输入: JSON 字符串 (stdin 或 $1)
# 输出: 行格式 "<dot_path>\t<value>"，末尾校验成功输出 "__VALID_JSON__\t1"
# 返回: 0=合法 JSON，1=非 JSON 或语法错误
# ------------------------------------------------------------------------------
ops_sc_parse_json() {
    local json_input="${1:-}"
    if [[ -z "${json_input}" ]]; then
        return 1
    fi

    printf '%s' "${json_input}" | awk '
    function err(msg) {
        valid = 0;
        exit 1;
    }
    function skip_ws() {
        while (pos <= len) {
            c = substr(buf, pos, 1);
            if (c == " " || c == "\t" || c == "\n" || c == "\r") pos++;
            else break;
        }
    }
    function parse_string(    out, ch, esc, hex) {
        if (substr(buf, pos, 1) != "\"") err("expected quote");
        pos++;
        out = "";
        while (pos <= len) {
            ch = substr(buf, pos, 1);
            if (ch == "\"") {
                pos++;
                return out;
            }
            if (ch == "\\") {
                pos++;
                if (pos > len) err("unterminated escape");
                esc = substr(buf, pos, 1);
                if (esc == "\"" || esc == "\\" || esc == "/") out = out esc;
                else if (esc == "b" || esc == "f" || esc == "n" || esc == "r" || esc == "t") out = out " ";
                else if (esc == "u") {
                    if (pos + 4 > len) err("bad unicode");
                    pos += 4;
                    out = out "?";
                } else {
                    out = out esc;
                }
                pos++;
            } else {
                if (ch == "\n" || ch == "\r" || ch == "\t") ch = " ";
                out = out ch;
                pos++;
            }
        }
        err("unterminated string");
    }
    function parse_value(path,    ch, key, idx, subp, val) {
        skip_ws();
        if (pos > len) err("unexpected eof");
        ch = substr(buf, pos, 1);
        if (ch == "{") {
            pos++;
            skip_ws();
            if (substr(buf, pos, 1) == "}") { pos++; return; }
            while (1) {
                skip_ws();
                if (substr(buf, pos, 1) != "\"") err("expected object key");
                key = parse_string();
                gsub(/[\t\n\r]/, "_", key);
                skip_ws();
                if (substr(buf, pos, 1) != ":") err("expected colon");
                pos++;
                subp = (path == "" ? key : path "." key);
                parse_value(subp);
                skip_ws();
                ch = substr(buf, pos, 1);
                if (ch == ",") { pos++; continue; }
                if (ch == "}") { pos++; break; }
                err("expected comma or }");
            }
        } else if (ch == "[") {
            pos++;
            skip_ws();
            if (substr(buf, pos, 1) == "]") { pos++; return; }
            idx = 0;
            while (1) {
                subp = path "[" idx "]";
                parse_value(subp);
                idx++;
                skip_ws();
                ch = substr(buf, pos, 1);
                if (ch == ",") { pos++; continue; }
                if (ch == "]") { pos++; break; }
                err("expected comma or ]");
            }
        } else if (ch == "\"") {
            val = parse_string();
            if (path != "") printf "%s\t%s\n", path, val;
        } else if (substr(buf, pos, 4) == "true") {
            pos += 4;
            if (path != "") printf "%s\ttrue\n", path;
        } else if (substr(buf, pos, 5) == "false") {
            pos += 5;
            if (path != "") printf "%s\tfalse\n", path;
        } else if (substr(buf, pos, 4) == "null") {
            pos += 4;
            if (path != "") printf "%s\t\n", path;
        } else if (ch ~ /[-0-9]/) {
            val = "";
            while (pos <= len) {
                ch = substr(buf, pos, 1);
                if (ch ~ /[0-9.eE+\-]/) {
                    val = val ch;
                    pos++;
                } else break;
            }
            if (val == "" || val == "-") err("bad number");
            if (path != "") printf "%s\t%s\n", path, val;
        } else {
            err("unexpected token");
        }
    }
    BEGIN {
        buf = "";
        valid = 1;
    }
    {
        buf = buf $0 "\n";
    }
    END {
        len = length(buf);
        pos = 1;
        skip_ws();
        if (pos > len) exit 1;
        ch = substr(buf, pos, 1);
        if (ch != "{" && ch != "[") exit 1;
        parse_value("");
        skip_ws();
        if (pos <= len) exit 1;
        printf "__VALID_JSON__\t1\n";
    }'
}

# ------------------------------------------------------------------------------
# 4. Docker 容器状态探测 (Layer 1)
# 输出: exists|running|status|health|oom_killed|restart_count|exit_code|started_at
# ------------------------------------------------------------------------------
ops_sc_docker_inspect() {
    local container_name="$1"
    local d_cmd="${2:-${OPS_DOCKER_CMD:-docker}}"

    if [[ -z "${container_name}" ]]; then
        echo "0|false|missing|none|false|0|0|"
        return 1
    fi

    local out
    # shellcheck disable=SC2086
    if ! out=$(${d_cmd} inspect --format '{{.State.Running}}|{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}|{{.State.OOMKilled}}|{{.RestartCount}}|{{.State.ExitCode}}|{{.State.StartedAt}}' "${container_name}" 2>/dev/null); then
        echo "0|false|missing|none|false|0|0|"
        return 1
    fi

    if [[ -z "${out}" ]]; then
        echo "0|false|missing|none|false|0|0|"
        return 1
    fi

    echo "1|${out}"
    return 0
}

# ------------------------------------------------------------------------------
# 5. Layer 2: 轻量存活探活 (GET /health)
# 输出: ok(1/0)|latency_ms|http_code|message
# ------------------------------------------------------------------------------
ops_sc_probe_health() {
    local url="$1"
    local timeout_sec="${2:-5}"

    if [[ -z "${url}" ]]; then
        echo "0|0|000|HEALTH_URL missing"
        return 1
    fi

    local tmp_body
    tmp_body=$(mktemp "/tmp/ops_health_XXXXXX")
    local curl_out=""

    curl_out=$(curl --connect-timeout "${timeout_sec}" --max-time "${timeout_sec}" \
        -s -o "${tmp_body}" -w "%{http_code}\t%{time_total}" "${url}" 2>/dev/null || true)
    local body=""
    if [[ -f "${tmp_body}" ]]; then
        body=$(cat "${tmp_body}" 2>/dev/null || true)
        rm -f "${tmp_body}"
    fi

    # 兼容测试中仅输出状态码的 mock curl (如 "200" 或 "000")
    local http_code="000" time_total="0"
    if [[ "${curl_out}" == *$'\t'* ]]; then
        IFS=$'\t' read -r http_code time_total <<< "${curl_out}"
    else
        http_code="${curl_out:-000}"
        http_code="${http_code//[^0-9]/}"
        [[ -z "${http_code}" ]] && http_code="000"
    fi

    local lat_ms=0
    lat_ms=$(LC_ALL=C awk -v t="${time_total:-0}" 'BEGIN { gsub(/,/, ".", t); printf "%d", (t * 1000) + 0.5 }')

    if [[ "${http_code}" =~ ^2[0-9]{2}$ ]]; then
        # 若响应为 JSON 且显式声明 healthy:false 或 status:error，仍判异常
        if [[ -n "${body}" && "${body}" == *"{"* ]]; then
            local parsed
            if parsed=$(ops_sc_parse_json "${body}" 2>/dev/null); then
                local st healthy
                st=$(printf '%s\n' "${parsed}" | awk -F'\t' '$1=="status"{print $2; exit}')
                healthy=$(printf '%s\n' "${parsed}" | awk -F'\t' '$1=="healthy"{print $2; exit}')
                if [[ "${st}" == "error" || "${healthy}" == "false" ]]; then
                    echo "0|${lat_ms}|${http_code}|unhealthy payload"
                    return 1
                fi
            fi
        fi
        echo "1|${lat_ms}|${http_code}|ok"
        return 0
    elif [[ "${http_code}" == "000" ]]; then
        echo "0|${lat_ms}|000|connection refused or timeout"
        return 1
    else
        echo "0|${lat_ms}|${http_code}|HTTP ${http_code}"
        return 1
    fi
}

# ------------------------------------------------------------------------------
# 6. Layer 3: 深度依赖自检 (GET /internal/self-check)
# 结果写入全局关联数组 OPS_SC_RESULT 及 OPS_SC_CHECKS
# 用法: ops_sc_probe_self_check <url> <token> [mode] [timeout_sec] [strict]
# 返回: 0=解析成功(不代表overallStatus==ok), 1=前置或网络/JSON失败
# ------------------------------------------------------------------------------
declare -g -A OPS_SC_RESULT=()
declare -g -A OPS_SC_CHECK_STATUS=()
declare -g -A OPS_SC_CHECK_CRIT=()
declare -g -A OPS_SC_CHECK_CAT=()
declare -g -A OPS_SC_CHECK_LAT=()
declare -g -A OPS_SC_CHECK_MSG=()
OPS_SC_CHECK_NAMES=()

ops_sc_reset_result() {
    OPS_SC_RESULT=()
    OPS_SC_CHECK_STATUS=()
    OPS_SC_CHECK_CRIT=()
    OPS_SC_CHECK_CAT=()
    OPS_SC_CHECK_LAT=()
    OPS_SC_CHECK_MSG=()
    OPS_SC_CHECK_NAMES=()
}

ops_sc_probe_self_check() {
    local base_url="$1"
    local token="${2:-}"
    local mode="${3:-fast}"
    local timeout_sec="${4:-5}"
    local strict="${5:-false}"

    ops_sc_reset_result
    OPS_SC_RESULT["http_code"]="000"
    OPS_SC_RESULT["latency_ms"]="0"
    OPS_SC_RESULT["overall_status"]="error"
    OPS_SC_RESULT["message"]=""
    OPS_SC_RESULT["schema_version"]=""
    OPS_SC_RESULT["total"]="0"
    OPS_SC_RESULT["ok"]="0"
    OPS_SC_RESULT["degraded"]="0"
    OPS_SC_RESULT["error"]="0"
    OPS_SC_RESULT["skipped"]="0"

    if [[ -z "${base_url}" ]]; then
        OPS_SC_RESULT["overall_status"]="skipped"
        OPS_SC_RESULT["message"]="SELF_CHECK_URL missing"
        return 1
    fi

    if ! ops_sc_is_real_value "${token}"; then
        OPS_SC_RESULT["overall_status"]="error"
        OPS_SC_RESULT["message"]="INTERNAL_HEALTH_TOKEN missing or placeholder"
        return 1
    fi

    local sep="?"
    [[ "${base_url}" == *\?* ]] && sep="&"
    local target_url="${base_url}${sep}mode=${mode}"
    if [[ "${strict}" == "true" ]]; then
        target_url="${target_url}&strict=true"
    fi

    local tmp_body
    tmp_body=$(mktemp "/tmp/ops_sc_XXXXXX")
    local curl_out=""
    local safe_tok="${token//\\/\\\\}"
    safe_tok="${safe_tok//\"/\\\"}"
    safe_tok="${safe_tok//$'\r'/}"
    safe_tok="${safe_tok//$'\n'/}"
    curl_out=$(printf 'header = "X-Internal-Health-Token: %s"\n' "${safe_tok}" | \
        curl --connect-timeout "${timeout_sec}" --max-time "${timeout_sec}" \
            -s -K - -o "${tmp_body}" -w "%{http_code}\t%{time_total}" \
            "${target_url}" 2>/dev/null || true)

    local body=""
    if [[ -f "${tmp_body}" ]]; then
        body=$(cat "${tmp_body}" 2>/dev/null || true)
        rm -f "${tmp_body}"
    fi

    local http_code="000" time_total="0"
    if [[ "${curl_out}" == *$'\t'* ]]; then
        IFS=$'\t' read -r http_code time_total <<< "${curl_out}"
    else
        http_code="${curl_out:-000}"
        http_code="${http_code//[^0-9]/}"
        [[ -z "${http_code}" ]] && http_code="000"
    fi

    local lat_ms=0
    lat_ms=$(LC_ALL=C awk -v t="${time_total:-0}" 'BEGIN { gsub(/,/, ".", t); printf "%d", (t * 1000) + 0.5 }')
    OPS_SC_RESULT["http_code"]="${http_code}"
    OPS_SC_RESULT["latency_ms"]="${lat_ms}"

    if [[ "${http_code}" == "000" ]]; then
        OPS_SC_RESULT["overall_status"]="error"
        OPS_SC_RESULT["message"]="Self-check connection failed or timeout"
        return 1
    elif [[ "${http_code}" == "401" ]]; then
        OPS_SC_RESULT["overall_status"]="error"
        OPS_SC_RESULT["message"]="HTTP 401: INTERNAL_HEALTH_TOKEN missing or invalid"
        return 1
    elif [[ "${http_code}" == "403" ]]; then
        OPS_SC_RESULT["overall_status"]="error"
        OPS_SC_RESULT["message"]="HTTP 403: Client IP not in INTERNAL_HEALTH_ALLOWED_IPS"
        return 1
    fi

    local parsed=""
    if ! parsed=$(ops_sc_parse_json "${body}" 2>/dev/null); then
        OPS_SC_RESULT["overall_status"]="error"
        OPS_SC_RESULT["message"]="Invalid JSON from self-check (HTTP ${http_code})"
        return 1
    fi

    local -A seen_checks=()
    while IFS=$'\t' read -r jkey jval || [[ -n "${jkey}" ]]; do
        case "${jkey}" in
            __VALID_JSON__) ;;
            schemaVersion) OPS_SC_RESULT["schema_version"]="${jval}" ;;
            overallStatus) OPS_SC_RESULT["overall_status"]="${jval}" ;;
            mode) OPS_SC_RESULT["mode"]="${jval}" ;;
            service.name) OPS_SC_RESULT["service_name"]="${jval}" ;;
            service.stage) OPS_SC_RESULT["service_stage"]="${jval}" ;;
            service.version) OPS_SC_RESULT["service_version"]="${jval}" ;;
            service.uptimeSec) OPS_SC_RESULT["service_uptime"]="${jval}" ;;
            summary.total) OPS_SC_RESULT["total"]="${jval}" ;;
            summary.ok) OPS_SC_RESULT["ok"]="${jval}" ;;
            summary.degraded) OPS_SC_RESULT["degraded"]="${jval}" ;;
            summary.error) OPS_SC_RESULT["error"]="${jval}" ;;
            summary.skipped) OPS_SC_RESULT["skipped"]="${jval}" ;;
            message) OPS_SC_RESULT["message"]=$(ops_sc_sanitize_text "${jval}" 180) ;;
            checks.*)
                local rest="${jkey#checks.}"
                if [[ "${rest}" =~ ^([^.]+)\.(name|category|criticality|status|latencyMs|cached|checkedAt|message)$ ]]; then
                    local cname="${BASH_REMATCH[1]}"
                    local field="${BASH_REMATCH[2]}"
                    if [[ -z "${seen_checks[${cname}]+exists}" ]]; then
                        seen_checks["${cname}"]=1
                        OPS_SC_CHECK_NAMES+=("${cname}")
                    fi
                    case "${field}" in
                        status) OPS_SC_CHECK_STATUS["${cname}"]="${jval}" ;;
                        criticality) OPS_SC_CHECK_CRIT["${cname}"]="${jval}" ;;
                        category) OPS_SC_CHECK_CAT["${cname}"]="${jval}" ;;
                        latencyMs) OPS_SC_CHECK_LAT["${cname}"]="${jval}" ;;
                        message) OPS_SC_CHECK_MSG["${cname}"]=$(ops_sc_sanitize_text "${jval}" 160) ;;
                    esac
                fi
                ;;
        esac
    done <<< "${parsed}"

    # 校验 HTTP 状态码与 overallStatus 一致性
    local overall="${OPS_SC_RESULT[overall_status]:-error}"
    if [[ "${http_code}" -ne 200 && "${overall}" == "ok" ]]; then
        OPS_SC_RESULT["overall_status"]="error"
        OPS_SC_RESULT["message"]="HTTP ${http_code} returned with overallStatus=ok"
    fi

    # 若响应未包含 summary 但有 checks，自动统计 summary
    if [[ "${OPS_SC_RESULT[total]}" == "0" && ${#OPS_SC_CHECK_NAMES[@]} -gt 0 ]]; then
        local t=0 c_ok=0 c_deg=0 c_err=0 c_skip=0
        for cname in "${OPS_SC_CHECK_NAMES[@]}"; do
            t=$(( t + 1 ))
            case "${OPS_SC_CHECK_STATUS[${cname}]:-error}" in
                ok) c_ok=$(( c_ok + 1 )) ;;
                degraded) c_deg=$(( c_deg + 1 )) ;;
                skipped) c_skip=$(( c_skip + 1 )) ;;
                *) c_err=$(( c_err + 1 )) ;;
            esac
        done
        OPS_SC_RESULT["total"]="${t}"
        OPS_SC_RESULT["ok"]="${c_ok}"
        OPS_SC_RESULT["degraded"]="${c_deg}"
        OPS_SC_RESULT["error"]="${c_err}"
        OPS_SC_RESULT["skipped"]="${c_skip}"
    fi

    return 0
}
