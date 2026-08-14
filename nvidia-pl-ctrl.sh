#!/usr/bin/env bash
#
# nvidia-smi-auto-pl — Automatic power limit controller for NVIDIA GPUs
#
# Monitors GPU temperatures and adjusts nvidia-smi -pl (power limit) to keep
# GPUs within a configurable temperature range.
#
# Usage: nvidia-pl-ctrl.sh [config_path]
# Default config: ./config.yaml

set -uo pipefail

SCRIPT_NAME="nvidia-pl-ctrl"
LOCK_FILE="/var/run/${SCRIPT_NAME}.lock"

log()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*"; }
warn() { echo "[$(date '+%Y-%m-%d %H:%M:%S')] WARN: $*" >&2; }
err()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] ERROR: $*" >&2; }
die()  { err "$*"; exit 1; }

command -v nvidia-smi >/dev/null 2>&1 || die "nvidia-smi not found in PATH"

if [[ "${EUID}" -ne 0 ]]; then
    warn "Not running as root. 'nvidia-smi -pl' typically requires root" \
         "privileges (or CAP_SYS_ADMIN) to change power limits; calls may fail."
fi

exec 200>"${LOCK_FILE}" 2>/dev/null || true
if command -v flock >/dev/null 2>&1; then
    flock -n 200 || die "Another instance is already running (lock: ${LOCK_FILE})"
fi

CONFIG_FILE="${1:-$(dirname "$0")/config.yaml}"

if [[ ! -f "${CONFIG_FILE}" ]]; then
    die "config file not found: ${CONFIG_FILE}"
fi

parse_yaml() {
    local key="$1"
    local line
    line=$(grep -E "^[[:space:]]*${key}[[:space:]]*:" "${CONFIG_FILE}" | head -1)
    [[ -z "${line}" ]] && { echo ""; return; }
    line="${line#*:}"
    line="${line%%#*}"
    line="$(echo "${line}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    line="${line//\"/}"
    line="${line//\'/}"
    echo "${line}"
}

parse_yaml_array() {
    local raw
    raw="$(parse_yaml "$1")"
    raw="${raw#\[}"
    raw="${raw%\]}"
    raw="${raw//,/ }"
    raw="$(echo "${raw}" | xargs echo -n 2>/dev/null || true)"
    echo "${raw}"
}

DEFAULT_PL=$(parse_yaml "default_pl")
MIN_PL=$(parse_yaml "min_pl")
STEP_WATTS=$(parse_yaml "step_watts")
STEP_CRITICAL_MULTIPLIER=$(parse_yaml "step_critical_multiplier")
GLOBAL_MODE=$(parse_yaml "global_mode")
TEMP_LIMIT=$(parse_yaml "temp_limit")
TEMP_LIMIT_CRITICAL=$(parse_yaml "temp_limit_critical")
TEMP_HYSTERESIS=$(parse_yaml "temp_hysteresis")
CHECK_INTERVAL=$(parse_yaml "check_interval")

GPU_IDS_RAW="$(parse_yaml_array "gpu_ids")"
if [[ -n "${GPU_IDS_RAW}" ]]; then
    read -r -a GPU_IDS <<< "${GPU_IDS_RAW}"
else
    GPU_IDS=()
fi


required_numeric_vars=(DEFAULT_PL MIN_PL STEP_WATTS STEP_CRITICAL_MULTIPLIER \
                        TEMP_LIMIT TEMP_LIMIT_CRITICAL TEMP_HYSTERESIS CHECK_INTERVAL)
for var_name in "${required_numeric_vars[@]}"; do
    value="${!var_name}"
    if [[ -z "${value}" ]]; then
        die "config key for '${var_name}' is missing/empty in ${CONFIG_FILE}"
    fi
    if ! [[ "${value}" =~ ^[0-9]+$ ]]; then
        die "config key for '${var_name}' must be a non-negative integer, got '${value}'"
    fi
done

if [[ "${GLOBAL_MODE}" != "true" && "${GLOBAL_MODE}" != "false" ]]; then
    die "global_mode must be 'true' or 'false', got '${GLOBAL_MODE}'"
fi

if (( MIN_PL > DEFAULT_PL )); then
    die "min_pl (${MIN_PL}) cannot be greater than default_pl (${DEFAULT_PL})"
fi

if (( TEMP_LIMIT >= TEMP_LIMIT_CRITICAL )); then
    die "temp_limit (${TEMP_LIMIT}) must be lower than temp_limit_critical (${TEMP_LIMIT_CRITICAL})"
fi

if (( TEMP_HYSTERESIS < 0 || TEMP_HYSTERESIS >= TEMP_LIMIT )); then
    die "temp_hysteresis (${TEMP_HYSTERESIS}) must be >= 0 and less than temp_limit (${TEMP_LIMIT})"
fi

if (( CHECK_INTERVAL <= 0 )); then
    die "check_interval must be a positive integer"
fi


declare -A ORIGINAL_LIMITS=()
declare -A CURRENT_LIMITS=()
GPU_IDS_LIST=()

get_gpu_ids() {
    if [[ ${#GPU_IDS[@]} -eq 0 ]]; then
        nvidia-smi --query-gpu=index --format=csv,noheader 2>/dev/null \
            | sed -e 's/\r$//' -e 's/[[:space:]]*$//'
    else
        printf '%s\n' "${GPU_IDS[@]}"
    fi
}

get_gpu_temps() {
    local out
    out=$(nvidia-smi --query-gpu=index,temperature.gpu --format=csv,noheader,nounits 2>/dev/null)
    if [[ $? -ne 0 || -z "${out}" ]]; then
        warn "failed to read GPU temperatures from nvidia-smi"
        return 1
    fi
    echo "${out}" | tr -d ' ' | tr ',' ' '
}

get_power_limit() {
    local gpu_id="$1"
    local raw
    raw=$(nvidia-smi -i "${gpu_id}" --query-gpu=power.limit --format=csv,noheader,nounits 2>/dev/null)
    if [[ -z "${raw}" ]]; then
        return 1
    fi
    printf '%.0f' "${raw}"
}

set_power_limit() {
    local gpu_id="$1"
    local watts="$2"
    local out
    if ! out=$(nvidia-smi -i "${gpu_id}" -pl "${watts}" 2>&1); then
        warn "failed to set power limit on GPU ${gpu_id} to ${watts} W: ${out}"
        return 1
    fi
    return 0
}

cleanup() {
    log "Restoring original power limits..."
    for gpu_id in "${!ORIGINAL_LIMITS[@]}"; do
        log " GPU ${gpu_id}: restoring to ${ORIGINAL_LIMITS[${gpu_id}]} W"
        set_power_limit "${gpu_id}" "${ORIGINAL_LIMITS[${gpu_id}]}" || true
    done
    log "Done."
}

trap 'cleanup; exit 0' EXIT INT TERM

log "Starting ${SCRIPT_NAME}"
log "Config: ${CONFIG_FILE}"
log " default_pl=${DEFAULT_PL} W, min_pl=${MIN_PL} W, step=${STEP_WATTS} W"
log " temp_limit=${TEMP_LIMIT}C, temp_critical=${TEMP_LIMIT_CRITICAL}C"
log " hysteresis=${TEMP_HYSTERESIS}C, interval=${CHECK_INTERVAL}s"
log " global_mode=${GLOBAL_MODE}"

mapfile -t GPU_IDS_LIST < <(get_gpu_ids)
if [[ ${#GPU_IDS_LIST[@]} -eq 0 ]]; then
    die "no GPUs found/selected to monitor"
fi
log "Monitoring GPUs: ${GPU_IDS_LIST[*]}"

for gpu_id in "${GPU_IDS_LIST[@]}"; do
    original=$(get_power_limit "${gpu_id}") || die "could not read power limit for GPU ${gpu_id}"
    ORIGINAL_LIMITS[${gpu_id}]="${original}"
    CURRENT_LIMITS[${gpu_id}]="${original}"
    log " GPU ${gpu_id}: original limit = ${original} W"
done

if [[ "${GLOBAL_MODE}" == "true" ]]; then
    for gpu_id in "${GPU_IDS_LIST[@]}"; do
        set_power_limit "${gpu_id}" "${DEFAULT_PL}" && CURRENT_LIMITS[${gpu_id}]="${DEFAULT_PL}"
    done
    log "Set all monitored GPUs to ${DEFAULT_PL} W (global mode)"
fi

log "Ready. Running as a service; send SIGTERM/SIGINT to stop and restore limits."


while true; do
    declare -A gpu_temps=()

    temps_output="$(get_gpu_temps)"
    if [[ -n "${temps_output}" ]]; then
        while read -r t_id t_val; do
            [[ -n "${t_id}" && -n "${t_val}" ]] && gpu_temps["${t_id}"]="${t_val}"
        done <<< "${temps_output}"
    fi

    any_above_limit=false
    any_above_critical=false
    all_below_hysteresis=true
    missing_temp=false

    for gpu_id in "${GPU_IDS_LIST[@]}"; do
        if [[ -z "${gpu_temps[${gpu_id}]:-}" ]]; then
            warn "no temperature reading for GPU ${gpu_id}; assuming worst case"
            missing_temp=true
            any_above_limit=true
            all_below_hysteresis=false
            continue
        fi
        temp=${gpu_temps[${gpu_id}]}
        if (( temp >= TEMP_LIMIT_CRITICAL )); then
            any_above_critical=true
            any_above_limit=true
        elif (( temp >= TEMP_LIMIT )); then
            any_above_limit=true
        fi
        if (( temp > TEMP_LIMIT - TEMP_HYSTERESIS )); then
            all_below_hysteresis=false
        fi
    done

    step=${STEP_WATTS}
    if ${any_above_critical}; then
        step=$(( step * STEP_CRITICAL_MULTIPLIER ))
    fi

    if ${any_above_limit}; then
        if [[ "${GLOBAL_MODE}" == "true" ]]; then
            new_pl=$(( DEFAULT_PL - step ))
            (( new_pl < MIN_PL )) && new_pl=${MIN_PL}
            for gpu_id in "${GPU_IDS_LIST[@]}"; do
                set_power_limit "${gpu_id}" "${new_pl}" && CURRENT_LIMITS[${gpu_id}]="${new_pl}"
            done
            log "GPU(s) at/above ${TEMP_LIMIT}C (or unreadable) -> all monitored GPUs: ${new_pl} W (step=${step} W)"
        else
            for gpu_id in "${GPU_IDS_LIST[@]}"; do
                temp=${gpu_temps[${gpu_id}]:-}
                gpu_hot=false
                if [[ -z "${temp}" ]]; then
                    gpu_hot=true
                elif (( temp >= TEMP_LIMIT )); then
                    gpu_hot=true
                fi
                if ${gpu_hot}; then
                    current_pl=${CURRENT_LIMITS[${gpu_id}]}
                    new_pl=$(( current_pl - step ))
                    (( new_pl < MIN_PL )) && new_pl=${MIN_PL}
                    if set_power_limit "${gpu_id}" "${new_pl}"; then
                        CURRENT_LIMITS[${gpu_id}]="${new_pl}"
                        log "GPU ${gpu_id}: ${temp:-unknown}C -> ${new_pl} W (was ${current_pl} W, step=${step} W)"
                    fi
                fi
            done
        fi
    elif ${all_below_hysteresis} && ! ${missing_temp}; then
        if [[ "${GLOBAL_MODE}" == "true" ]]; then
            new_pl=$(( DEFAULT_PL + step ))
            (( new_pl > DEFAULT_PL )) && new_pl=${DEFAULT_PL}
            for gpu_id in "${GPU_IDS_LIST[@]}"; do
                set_power_limit "${gpu_id}" "${new_pl}" && CURRENT_LIMITS[${gpu_id}]="${new_pl}"
            done
            log "All GPUs below $(( TEMP_LIMIT - TEMP_HYSTERESIS ))C -> all monitored GPUs: ${new_pl} W (step=${step} W)"
        else
            for gpu_id in "${GPU_IDS_LIST[@]}"; do
                temp=${gpu_temps[${gpu_id}]:-}
                current_pl=${CURRENT_LIMITS[${gpu_id}]}
                if [[ -n "${temp}" ]] && (( temp <= TEMP_LIMIT - TEMP_HYSTERESIS )) && (( current_pl < DEFAULT_PL )); then
                    new_pl=$(( current_pl + step ))
                    (( new_pl > DEFAULT_PL )) && new_pl=${DEFAULT_PL}
                    if set_power_limit "${gpu_id}" "${new_pl}"; then
                        CURRENT_LIMITS[${gpu_id}]="${new_pl}"
                        log "GPU ${gpu_id}: ${temp}C -> ${new_pl} W (was ${current_pl} W, step=${step} W)"
                    fi
                fi
            done
        fi
    fi

    unset gpu_temps
    sleep "${CHECK_INTERVAL}"
done
