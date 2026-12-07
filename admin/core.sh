#!/usr/bin/env bash
set -euo pipefail

LOG_FILE=${LOG_FILE:-/var/log/simai-admin.log}
AUDIT_LOG_FILE=${AUDIT_LOG_FILE:-/var/log/simai-audit.log}
ADMIN_USER=${ADMIN_USER:-simai}
# shellcheck disable=SC2034 # used by sourced command handlers
SIMAI_RC_MENU_RELOAD=88
SIMAI_RC_CANCELLED=89
SIMAI_ENV_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# Package installs and upgrades never stop on a question: a panel job or cron
# has no one to answer it, and dpkg then leaves the package half configured
# (php update on a changed php-fpm.conf). A changed configuration file is
# kept, a new default goes next to it as *.dpkg-dist (1.59.2). dpkg reads
# DPKG_FORCE since 1.19.5 (it replaces the built-in defaults, so they are
# listed too); ucf (php.ini) reads UCF_FORCE_CONFFOLD.
export DEBIAN_FRONTEND=noninteractive DPKG_FORCE="${DPKG_FORCE:-security-mac,downgrade,confdef,confold}" UCF_FORCE_CONFFOLD=1
# A panel job's step file: the job's own command takes SIMAI_JOB_STEPS and
# hands it to its worker only (SIMAI_JOB_STEPS_ACTIVE), so the commands that
# command runs do not mix their steps in (command_dispatch).
SIMAI_JOB_STEPS_FILE="${SIMAI_JOB_STEPS_ACTIVE:-}"
unset SIMAI_JOB_STEPS_ACTIVE
source "${SIMAI_ENV_ROOT}/lib/platform.sh"
source "${SIMAI_ENV_ROOT}/lib/os_adapter.sh"
source "${SIMAI_ENV_ROOT}/lib/ui.sh"
if [[ -f /etc/simai-env.conf ]]; then
  # shellcheck disable=SC1091
  source /etc/simai-env.conf
fi

declare -Ag CMD_HANDLERS=()
declare -Ag CMD_DESCRIPTIONS=()
declare -Ag CMD_REQUIRED=()
declare -Ag CMD_OPTIONAL=()
declare -Ag CMD_FLAGS=()
# shellcheck disable=SC2034 # registry metadata consumed by worker.sh and describe.sh
declare -Ag CMD_EFFECTS=() CMD_AUTHORIZATION=() CMD_CONFIRMATION=() CMD_LOCK=() CMD_VERIFICATION=() CMD_CONFIRM_EXEMPT=() CMD_PLAN_HANDLER=()
source "${SIMAI_ENV_ROOT}/admin/lib/execution.sh"

ui_init

ui_terminal_geometry() {
  local rows="${LINES:-}" cols="${COLUMNS:-}"
  [[ "$rows" =~ ^[0-9]+$ ]] || rows="$(tput lines 2>/dev/null || echo 24)"
  [[ "$cols" =~ ^[0-9]+$ ]] || cols="$(tput cols 2>/dev/null || echo 80)"
  (( rows < 16 )) && rows=16
  (( cols < 50 )) && cols=50
  (( rows > 42 )) && rows=42
  (( cols > 120 )) && cols=120
  UI_DIALOG_HEIGHT=$((rows - 2))
  UI_DIALOG_WIDTH=$((cols - 4))
  UI_LIST_HEIGHT=$((UI_DIALOG_HEIGHT - 8))
  (( UI_LIST_HEIGHT < 5 )) && UI_LIST_HEIGHT=5
  return 0
}

menu_can_use_whiptail() {
  [[ "${SIMAI_MENU_BACKEND:-auto}" == "whiptail" ]] || return 1
  [[ "${SIMAI_ADMIN_MENU:-0}" == "1" ]] || return 1
  command -v whiptail >/dev/null 2>&1 || return 1
  [[ -r /dev/tty && -w /dev/tty ]] || return 1
  return 0
}

select_from_list() {
  local prompt="$1"
  local default="${2:-}"
  shift 2
  local options=("$@")
  if [[ ${#options[@]} -eq 0 ]]; then
    echo ""
    return 1
  fi
  if menu_can_use_whiptail; then
    local -a items=()
    local i tag selected_tag=""
    for i in "${!options[@]}"; do
      tag=$((i + 1))
      items+=("$tag" "${options[$i]}")
      if [[ -n "$default" && "${options[$i]}" == "$default" ]]; then
        selected_tag="$tag"
      fi
    done
    local choice rc
    ui_terminal_geometry
    if [[ -n "$selected_tag" ]]; then
      choice=$(whiptail --title "SIMAI ENV" --default-item "$selected_tag" --menu "$prompt" "$UI_DIALOG_HEIGHT" "$UI_DIALOG_WIDTH" "$UI_LIST_HEIGHT" "${items[@]}" 3>&1 1>&2 2>&3) || rc=$?
    else
      choice=$(whiptail --title "SIMAI ENV" --menu "$prompt" "$UI_DIALOG_HEIGHT" "$UI_DIALOG_WIDTH" "$UI_LIST_HEIGHT" "${items[@]}" 3>&1 1>&2 2>&3) || rc=$?
    fi
    rc=${rc:-0}
    if [[ $rc -ne 0 || -z "$choice" ]]; then
      echo ""
      return 1
    fi
    if [[ "$choice" =~ ^[0-9]+$ ]]; then
      local idx=$((choice - 1))
      if [[ $idx -ge 0 && $idx -lt ${#options[@]} ]]; then
        echo "${options[$idx]}"
        return 0
      fi
    fi
    echo ""
    return 1
  fi
  echo "$prompt" >&2
  local i=1
  for opt in "${options[@]}"; do
    echo "  [$i] $opt" >&2
    i=$((i + 1))
  done
  echo "  [0] Cancel" >&2
  if [[ -n "$default" ]]; then
    if ! read -r -p "Enter choice [${default}]: " choice; then
      echo ""
      return 1
    fi
  else
    if ! read -r -p "Enter choice: " choice; then
      echo ""
      return 1
    fi
  fi
  case "${choice,,}" in
    0|cancel|back|q|quit|exit)
      echo ""
      return 1
      ;;
  esac
  [[ -z "$choice" && -n "$default" ]] && choice="$default"
  if [[ "$choice" =~ ^[0-9]+$ ]]; then
    local idx=$((choice-1))
    if [[ $idx -ge 0 && $idx -lt ${#options[@]} ]]; then
      echo "${options[$idx]}"
      return 0
    fi
  fi
  # fallback: if choice matches an option exactly, accept
  for opt in "${options[@]}"; do
    if [[ "$choice" == "$opt" ]]; then
      echo "$choice"
      return 0
    fi
  done
  echo ""
  return 1
}

log() {
  local level="$1"; shift
  local msg="$*"
  local ts
  ts=$(date +"%Y-%m-%dT%H:%M:%S")
  mkdir -p "$(dirname "$LOG_FILE")"
  echo "${ts} [${level}] ${msg}" >>"$LOG_FILE"
  echo "${ts} [${level}] ${msg}" >&2
  # A plan check's errors and warnings go to the JSON plan as what would
  # stop the action and what is worth knowing (panel gateway, 1.60.0).
  if [[ -n "${SIMAI_PLAN_CHECKS_FILE:-}" && ( "$level" == ERROR || "$level" == WARN ) ]]; then
    printf '%s\t%s\n' "$level" "${msg//[$'\t\n\r']/ }" >>"$SIMAI_PLAN_CHECKS_FILE" 2>/dev/null || true
  fi
}

info() { log "INFO" "$@"; }
warn() { log "WARN" "$@"; }
error() { log "ERROR" "$@"; }
command_cancelled() {
  warn "${1:-Cancelled.}"
  return "${SIMAI_RC_CANCELLED:-89}"
}

print_kv_table() {
  local -a rows=("$@")
  if [[ ${#rows[@]} -eq 0 ]]; then
    return 0
  fi
  local key_width=0 val_width=0
  local row key val
  for row in "${rows[@]}"; do
    key="${row%%|*}"
    val="${row#*|}"
    [[ ${#key} -gt $key_width ]] && key_width=${#key}
    [[ ${#val} -gt $val_width ]] && val_width=${#val}
  done
  local terminal_width="${COLUMNS:-}"
  [[ "$terminal_width" =~ ^[0-9]+$ ]] || terminal_width="$(tput cols 2>/dev/null || echo 80)"
  if [[ "$terminal_width" -lt 80 || $((key_width + val_width + 7)) -gt "$terminal_width" ]]; then
    for row in "${rows[@]}"; do
      key="${row%%|*}"
      val="${row#*|}"
      printf "%s:\n  %s\n" "$key" "$val"
    done
    return 0
  fi
  local sep
  sep="+$(printf '%*s' "$((key_width+2))" "" | tr ' ' '-')+$(printf '%*s' "$((val_width+2))" "" | tr ' ' '-')+"
  printf "%s\n" "$sep"
  for row in "${rows[@]}"; do
    key="${row%%|*}"
    val="${row#*|}"
    printf "| %-*s | %-*s |\n" "$key_width" "$key" "$val_width" "$val"
  done
  printf "%s\n" "$sep"
}

run_long() {
  local desc="$1"; shift
  local has_tty=0
  [[ -t 1 && -r /dev/tty && -w /dev/tty ]] && has_tty=1
  local start
  start=$(date +%s)
  mkdir -p "$(dirname "$LOG_FILE")"
  echo "$(date +"%Y-%m-%dT%H:%M:%S") [INFO] ${desc}" >>"$LOG_FILE"
  if command -v env >/dev/null 2>&1; then
    env "$@" >>"$LOG_FILE" 2>&1 &
  else
    "$@" >>"$LOG_FILE" 2>&1 &
  fi
  local cmd_pid=$!
  local spinner='|/-\\'
  local i=0
  local interrupted=0
  local heartbeat_interval="${SIMAI_PROGRESS_INTERVAL:-5}"
  [[ "$heartbeat_interval" =~ ^[1-9][0-9]*$ ]] || heartbeat_interval=5
  trap 'interrupted=1; kill '"$cmd_pid"' 2>/dev/null || true' INT TERM
  while kill -0 "$cmd_pid" 2>/dev/null; do
    if [[ $has_tty -eq 1 ]]; then
      local elapsed=$(( $(date +%s) - start ))
      printf "\r[%s] %s... %ss" "${spinner:i%4:1}" "$desc" "$elapsed" >/dev/tty
    elif (( i % heartbeat_interval == 0 )); then
      local elapsed=$(( $(date +%s) - start ))
      printf "[WORKING] %s... %ss\n" "$desc" "$elapsed" >&2
    fi
    i=$((i+1))
    sleep 1
  done
  wait "$cmd_pid"
  local rc=$?
  trap - INT TERM
  local elapsed=$(( $(date +%s) - start ))
  if [[ $has_tty -eq 1 ]]; then
    printf "\r" >/dev/tty
  fi
  if [[ $interrupted -eq 1 ]]; then
    [[ $has_tty -eq 1 ]] && echo "Interrupted" >/dev/tty || echo "Interrupted"
    return 130
  fi
  if [[ $rc -ne 0 ]]; then
    [[ $has_tty -eq 1 ]] && echo "[ERROR] ${desc}" >/dev/tty || echo "[ERROR] ${desc}"
    tail -n 80 "$LOG_FILE" 2>/dev/null || true
    return $rc
  fi
  if [[ $has_tty -eq 1 ]]; then
    printf "[OK] %s (%.0fs)\n" "$desc" "$elapsed" >/dev/tty
  else
    echo "[OK] ${desc} (${elapsed}s)"
  fi
  return 0
}

ensure_root() {
  if [[ $EUID -ne 0 ]]; then
    echo "Please run as root" >&2
    exit 1
  fi
}

require_supported_os() {
  platform_detect_os
  if ! platform_is_supported_os; then
    platform_print_os_support_status
    echo "Unsupported OS. Supported: $(platform_supported_matrix_string)" >&2
    exit 1
  fi
  if ! os_adapter_init; then
    error "Failed to initialize OS adapter"
    exit 1
  fi
}

register_cmd() {
  local section="${1-}"
  local name="${2-}"
  local desc="${3-}"
  local handler="${4-}"
  local required="${5-}"
  local optional="${6-}"
  local flags="${7-}"
  if [[ -z "$section" || -z "$name" || -z "$handler" ]]; then
    error "register_cmd: missing required args (section/name/handler)"
    return 1
  fi
  local key="${section}:${name}"
  CMD_HANDLERS["$key"]="$handler"
  CMD_DESCRIPTIONS["$key"]="$desc"
  CMD_REQUIRED["$key"]="${required:-}"
  CMD_OPTIONAL["$key"]="${optional:-}"
  CMD_FLAGS["$key"]="${flags:-}"
  command_register_policy "$key"
}

get_command_flags() {
  local section="$1" name="$2"
  echo "${CMD_FLAGS["${section}:${name}"]:-}"
}

load_command_modules() {
  local dir="$1"
  shopt -s nullglob
  for f in "$dir"/*.sh; do
    source "$f"
  done
  shopt -u nullglob
}

list_sections() {
  local section
  for key in "${!CMD_HANDLERS[@]}"; do
    section="${key%%:*}"
    echo "$section"
  done | sort -u
}

list_commands_for_section() {
  local section="$1" key name
  for key in "${!CMD_HANDLERS[@]}"; do
    if [[ $key == "${section}:"* ]]; then
      name="${key#*:}"
      echo "$name"
    fi
  done | sort
}

get_command_desc() {
  local section="$1" name="$2"
  echo "${CMD_DESCRIPTIONS["${section}:${name}"]:-}"
}

get_required_opts() {
  local section="$1" name="$2"
  echo "${CMD_REQUIRED["${section}:${name}"]:-}"
}

get_optional_opts() {
  local section="$1" name="$2"
  echo "${CMD_OPTIONAL["${section}:${name}"]:-}"
}

validate_command_options() {
  local section="$1" name="$2"
  shift 2
  local key="${section}:${name}"
  local allowed=" ${CMD_REQUIRED[$key]:-} ${CMD_OPTIONAL[$key]:-} confirm= dry-run= dry_run= output= "
  local arg option token
  local -A seen=()
  while [[ $# -gt 0 ]]; do
    arg="$1"
    shift
    if [[ "$arg" != --* ]]; then
      error "Unexpected positional argument for ${section} ${name}: ${arg}"
      return 1
    fi
    option="${arg#--}"
    option="${option%%=*}"
    if [[ ! "$option" =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ ]]; then
      error 'Invalid option name'
      return 1
    fi
    if [[ -n "${seen[$option]:-}" ]]; then
      error "Duplicate option: --${option}"
      return 1
    fi
    seen["$option"]=1
    if [[ "$option" == confirm && "$arg" != *=* && ( $# -eq 0 || "$1" == --* ) ]]; then
      error '--confirm requires an explicit yes or no value'
      return 1
    fi
    local found=0
    for token in $allowed; do
      token="${token%%=*}"
      if [[ "$token" == "$option" ]]; then
        found=1
        break
      fi
    done
    if [[ $found -eq 0 ]]; then
      error "Unknown option for ${section} ${name}: --${option}"
      return 1
    fi
    if [[ "$arg" != *=* && $# -gt 0 && "$1" != --* ]]; then
      shift
    fi
  done
}

run_command() {
  local section="$1" name="$2"
  shift 2
  local key="${section}:${name}"
  local handler="${CMD_HANDLERS[$key]:-}"
  local -a command_args=()
  local output=human arg
  while (( $# )); do
    arg="$1"; shift
    case "$arg" in
      --output=*) output="${arg#*=}" ;;
      --output) output="${1:-}"; (( $# )) && shift ;;
      *) command_args+=("$arg") ;;
    esac
  done
  [[ "$output" == human || "$output" == json ]] || { error '--output must be human or json'; return 2; }
  local target effect rc=0 result_status=success
  local corr_id
  corr_id=$(uuidgen 2>/dev/null || date +"%Y%m%d%H%M%S%N")
  target=$(command_arg domain "${command_args[@]}")
  if [[ -z $handler ]]; then
    error "Unknown command: ${section} ${name}"
    [[ "$output" != json ]] || command_result invalid 2 "$key" "$target" "$corr_id" unknown ''
    return 2
  fi
  effect=$(command_effect "$key" "${command_args[@]}")
  if ! validate_command_options "$section" "$name" "${command_args[@]}"; then
    [[ "$output" != json ]] || command_result invalid 2 "$key" "$target" "$corr_id" "$effect" ''
    return 2
  fi
  if [[ "$effect" != read && "${SIMAI_OPERATION_ACTIVE:-0}" == 1 && -z "$(command_arg confirm "${command_args[@]}")" ]]; then
    command_args+=(--confirm yes)
  fi
  local preview=no
  # The effect is resolved per call (observer status --refresh yes writes), so
  # only an explicit confirm:none registration skips the preview.
  if [[ "$effect" != read && -z "${CMD_CONFIRM_EXEMPT[$key]:-}" && "${SIMAI_ADMIN_MENU:-0}" != 1 ]] \
    && ! command_arg_yes confirm "${command_args[@]}"; then
    preview=yes
  fi
  if command_arg_yes dry-run "${command_args[@]}" || command_arg_yes dry_run "${command_args[@]}"; then
    # Commands that declare their own dry-run (site remove, site db-*) show a
    # detailed plan from the handler; others get the generic preview.
    if [[ " ${CMD_OPTIONAL[$key]:-} " == *" dry-run="* || " ${CMD_OPTIONAL[$key]:-} " == *" dry_run="* ]]; then
      preview=no
    else
      preview=yes
    fi
  fi
  # plan:handler commands print a detailed plan themselves and change nothing
  # without --confirm yes; the handler runs in plan mode instead of the
  # generic preview.
  if [[ "$preview" == yes && -n "${CMD_PLAN_HANDLER[$key]:-}" && "$output" != json ]]; then
    preview=no
  fi
  if [[ "$preview" == yes ]]; then
    # A plan check may leave data for the JSON plan (resources, what a
    # restore found); lib/command_contract.py passes it on for audited plans.
    local plan_data plan_rc=0
    plan_data=$(mktemp)
    chmod 0600 "$plan_data"
    local plan_checks
    plan_checks=$(mktemp)
    chmod 0600 "$plan_checks"
    SIMAI_PLAN_CHECKS_FILE="$plan_checks"
    SIMAI_PLAN_DATA="$plan_data" command_plan_check "$key" "${command_args[@]}" || plan_rc=$?
    SIMAI_PLAN_CHECKS_FILE=""
    export SIMAI_PLAN_CHECKS="$plan_checks"
    if (( plan_rc != 0 )); then
      [[ "$output" != json ]] || command_result failed 1 "$key" "$target" "$corr_id" "$effect" "$plan_data"
      rm -f "$plan_data" "$plan_checks"; unset SIMAI_PLAN_CHECKS
      return 1
    fi
    if [[ "$output" == json ]]; then
      command_result planned 0 "$key" "$target" "$corr_id" "$effect" "$plan_data"
      rm -f "$plan_data" "$plan_checks"; unset SIMAI_PLAN_CHECKS
    else
      rm -f "$plan_data" "$plan_checks"; unset SIMAI_PLAN_CHECKS
      command_preview "$key" "$target" "${command_args[@]}"
    fi
    return 0
  fi
  ensure_audit_log || return 1
  local caller="${SUDO_USER:-${USER:-root}}"
  local args_redacted
  args_redacted=$(redact_args "${command_args[@]}")
  audit_log "start" "$caller" "$section" "$name" "$args_redacted" "" "$corr_id" || return 1
  info "Running command ${section} ${name} (corr_id=${corr_id})"
  if [[ -n "${SIMAI_JOB_STEPS:-}" ]]; then
    SIMAI_JOB_STEPS_FILE="$SIMAI_JOB_STEPS"
    export SIMAI_JOB_STEPS_ACTIVE="$SIMAI_JOB_STEPS"
    unset SIMAI_JOB_STEPS
  fi
  local captured=''
  if [[ "$output" == json ]]; then
    captured=$(mktemp)
    chmod 0600 "$captured"
    if SIMAI_COMMAND_OUTPUT=json bash "${SIMAI_ENV_ROOT}/admin/worker.sh" "$section" "$name" "${command_args[@]}" >"$captured" 2>/dev/null; then rc=0; else rc=$?; fi
  else
    if SIMAI_COMMAND_OUTPUT=human bash "${SIMAI_ENV_ROOT}/admin/worker.sh" "$section" "$name" "${command_args[@]}"; then rc=0; else rc=$?; fi
  fi
  case "$rc" in
    0|88) result_status=success ;;
    89) result_status=cancelled ;;
    75) result_status=busy ;;
    *) result_status=failed ;;
  esac
  if [[ "$output" == json ]]; then
    local result_rc=0
    command_result "$result_status" "$rc" "$key" "$target" "$corr_id" "$effect" "$captured" || result_rc=$?
    [[ "$rc" -ne 0 ]] || rc=$result_rc
    rm -f "$captured"
  fi
  audit_log "finish" "$caller" "$section" "$name" "$args_redacted" "$rc" "$corr_id" || return 1
  # Package changes: fill the apt answer cache now, so the next software and
  # PHP listing (the panel's next click) is fast.
  case "$key" in
    software:install|software:remove|software:update|software:refresh|php:install|php:remove|php:update|php:extension|site:apache|db:pgsql-install)
      apt_cache_warm ;;
  esac
  # The panel's own certificate changed: its APP_URL and cookie follow.
  if [[ "$rc" == 0 ]] && declare -F panel_scheme_sync >/dev/null; then
    case "$key" in
      ssl:letsencrypt|ssl:install|ssl:remove) panel_scheme_sync "$(command_arg domain "${command_args[@]}")" || true ;;
    esac
  fi
  if [[ -n "${SIMAI_EXECUTION_RECEIPT:-}" ]]; then
    python3 "${SIMAI_ENV_ROOT}/lib/command_contract.py" record "$SIMAI_EXECUTION_RECEIPT" "$key" "$rc" "$corr_id"
  fi
  return $rc
}

apt_cache_warm() {
  [[ "$(id -u)" == 0 ]] || return 0
  python3 -I "${SIMAI_ENV_ROOT}/lib/software_state.py" json >/dev/null 2>&1 || true
  python3 -I "${SIMAI_ENV_ROOT}/lib/php_versions.py" json "$(platform_native_php_version 2>/dev/null || true)" >/dev/null 2>&1 || true
}

# Runs each site-scoped command as that site's own user (see site_utils.sh).
site_command_context() {
  if declare -F site_apply_user_context >/dev/null; then
    site_apply_user_context "$@" || return 1
  fi
  return 0
}

parse_kv_args() {
  declare -Ag PARSED_ARGS=()
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --*=*)
        local k="${1%%=*}"
        local v="${1#*=}"
        PARSED_ARGS["${k#--}"]="$v"
        shift
        ;;
      --*)
        local key="${1#--}"
        local val="${2:-}"
        if [[ $# -eq 1 || "$val" == --* ]]; then
          PARSED_ARGS["$key"]="yes"
          shift
        else
          PARSED_ARGS["$key"]="$val"
          shift 2
        fi
        ;;
      *)
        error "Unexpected positional argument: $1"
        return 1
        ;;
    esac
  done
}

progress_init() {
  PROGRESS_TOTAL=$1
  PROGRESS_CURRENT=0
}

progress_step() {
  local msg="$*"
  if [[ -z "${PROGRESS_TOTAL:-}" ]]; then
    info "[?/?] ${msg}"
    progress_record 0 0 "$msg"
    return
  fi
  PROGRESS_CURRENT=$((PROGRESS_CURRENT+1))
  info "[${PROGRESS_CURRENT}/${PROGRESS_TOTAL}] ${msg}"
  progress_record "$PROGRESS_CURRENT" "$PROGRESS_TOTAL" "$msg"
}

# A panel job's steps (job:status steps/progress): the top command's only;
# commands it runs do not see the file (SIMAI_JOB_STEPS is taken at start).
progress_record() {
  [[ -n "${SIMAI_JOB_STEPS_FILE:-}" ]] || return 0
  printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${3//[$'\t\n\r']/ }" >>"$SIMAI_JOB_STEPS_FILE" 2>/dev/null || true
}

progress_done() {
  local msg="${1:-Done}"
  if [[ -n "${PROGRESS_TOTAL:-}" && -n "${PROGRESS_CURRENT:-}" ]]; then
    info "[${PROGRESS_TOTAL}/${PROGRESS_TOTAL}] ${msg}"
  else
    info "${msg}"
  fi
  unset PROGRESS_TOTAL PROGRESS_CURRENT
}

require_args() {
  local required_list="$1"
  local missing=()
  local key
  for key in $required_list; do
    if [[ -z "${PARSED_ARGS[$key]:-}" ]]; then
      missing+=("$key")
    fi
  done
  if [[ ${#missing[@]} -gt 0 ]]; then
    error "Missing required options: ${missing[*]}"
    return 1
  fi
}

run_as_simai() {
  local cmd="$1"
  sudo -u "$ADMIN_USER" -H bash -lc "$cmd"
}

ensure_audit_log() {
  local dir
  dir=$(dirname "$AUDIT_LOG_FILE")
  mkdir -p "$dir"
  touch "$AUDIT_LOG_FILE"
  chmod 640 "$AUDIT_LOG_FILE" 2>/dev/null || true
  chown root:root "$AUDIT_LOG_FILE" 2>/dev/null || true
  [[ -f "$LOG_FILE" ]] && chmod 640 "$LOG_FILE" 2>/dev/null
  ensure_simai_logrotate
  return 0
}

# simai logs grow forever otherwise; they can hold paths and site names, so
# rotated files keep 0640 root-only permissions.
ensure_simai_logrotate() {
  local conf="/etc/logrotate.d/simai-env"
  [[ -d /etc/logrotate.d ]] || return 0
  grep -qs 'simai-logrotate-v3' "$conf" && return 0
  cat >"$conf" <<'EOF' || return 0
# simai-logrotate-v3 (managed by simai-env)
/var/log/simai-admin.log /var/log/simai-audit.log /var/log/simai-env.log /var/log/simai-scheduler.log /var/log/simai-backup.log {
    weekly
    rotate 12
    compress
    delaycompress
    missingok
    notifempty
    create 0640 root root
}
# Per-site PHP-FPM error and slow-request logs; the master keeps them open.
/var/log/php*-fpm-*.log {
    weekly
    rotate 8
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
}
EOF
  chmod 0644 "$conf"
}

redact_by_key() {
  local key="$1" value="$2"
  if [[ "$key" =~ (pass|password|secret|token|key|cert|value) ]]; then
    echo "***"
  elif [[ "$key" == url && "$value" == *\?* ]]; then
    # A signed URL: the query string is the signature.
    printf '%s?***\n' "${value%%\?*}" | sed -E 's#(https?://)[^/[:space:]]*@#\1***@#g'
  else
    printf '%s\n' "$value" | sed -E 's#(https?://)[^/[:space:]]*@#\1***@#g'
  fi
}

redact_args() {
  local out=()
  while [[ $# -gt 0 ]]; do
    local arg="$1"
    shift
    if [[ "$arg" == --* ]]; then
      if [[ "$arg" =~ ^--([^=]+)=(.*)$ ]]; then
        local k="${BASH_REMATCH[1]}" v="${BASH_REMATCH[2]}"
        out+=("--${k}=$(redact_by_key "$k" "$v")")
      else
        local k="${arg#--}"
        local v="${1:-}"
        if [[ -n "$v" && "$v" != --* ]]; then
          v=$(redact_by_key "$k" "$v")
          out+=("--${k} ${v}")
          shift
        else
          out+=("$arg")
        fi
      fi
    else
      out+=("$arg")
    fi
  done
  echo "${out[*]}"
}

audit_log() {
  local phase="$1" user="$2" section="$3" cmd="$4" args="$5" exit_code="${6:-}" corr_id="${7:-}"
  local ts
  ts=$(date +"%Y-%m-%dT%H:%M:%S%z")
  ensure_audit_log || return 1
  echo "${ts} user=${user} section=${section} cmd=${cmd} phase=${phase} exit=${exit_code:-n/a} corr_id=${corr_id:-n/a} args=\"${args}\"" >>"$AUDIT_LOG_FILE"
}
