#!/usr/bin/env bash

set -u

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_PATH="$BASE_DIR/monitor.sh"
ENV_FILE="${ENV_FILE:-$BASE_DIR/.monitor.env}"

LAST_HEALTH_REASON=""
LAST_PORT_REASON=""
LOG_WATCHER_PID=""
LOG_WATCH_TARGETS_SIGNATURE=""

load_env() {
  if [[ -f "$ENV_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$ENV_FILE"
  fi

  APP_NAME="${APP_NAME:-checking-app}"
  APP_CMD="${APP_CMD:-go run main.go}"
  APP_STOP_CMD="${APP_STOP_CMD:-}"
  APP_MANAGEMENT_MODE="${APP_MANAGEMENT_MODE:-local}"
  APP_WORKDIR="${APP_WORKDIR:-$BASE_DIR}"
  LOG_DIR="${LOG_DIR:-$BASE_DIR/runtime}"
  APP_LOG="${APP_LOG:-$LOG_DIR/app.log}"
  MONITOR_LOG="${MONITOR_LOG:-$LOG_DIR/monitor.log}"
  PID_FILE="${PID_FILE:-$LOG_DIR/app.pid}"
  MONITOR_PID_FILE="${MONITOR_PID_FILE:-$LOG_DIR/monitor.pid}"
  LOG_OFFSET_DIR="${LOG_OFFSET_DIR:-$LOG_DIR/log_offsets}"
  CHECK_INTERVAL="${CHECK_INTERVAL:-10}"
  HEALTHCHECK_URL="${HEALTHCHECK_URL:-}"
  HEALTHCHECK_TIMEOUT="${HEALTHCHECK_TIMEOUT:-5}"
  HEALTHCHECK_FAIL_THRESHOLD="${HEALTHCHECK_FAIL_THRESHOLD:-3}"
  PROCESS_MONITOR_ENABLED="${PROCESS_MONITOR_ENABLED:-true}"
  AUTO_RESTART="${AUTO_RESTART:-true}"
  PORT_CHECK_ENABLED="${PORT_CHECK_ENABLED:-false}"
  PORT_CHECK_MODE="${PORT_CHECK_MODE:-tcp}"
  PORT_CHECK_HOST="${PORT_CHECK_HOST:-127.0.0.1}"
  MONITOR_PORTS="${MONITOR_PORTS:-}"
  PORT_CHECK_FAIL_THRESHOLD="${PORT_CHECK_FAIL_THRESHOLD:-2}"
  PORT_CHECK_GRACE_SECONDS="${PORT_CHECK_GRACE_SECONDS:-15}"
  AUTO_RESTART_ON_PORT_FAILURE="${AUTO_RESTART_ON_PORT_FAILURE:-true}"
  AUTO_RESTART_ON_HEALTHCHECK="${AUTO_RESTART_ON_HEALTHCHECK:-false}"
  NOTIFY_COOLDOWN_SECONDS="${NOTIFY_COOLDOWN_SECONDS:-300}"
  LOG_NOTIFY_COOLDOWN_SECONDS="${LOG_NOTIFY_COOLDOWN_SECONDS:-60}"
  LOG_KEYWORD_ALERT_ENABLED="${LOG_KEYWORD_ALERT_ENABLED:-true}"
  LOG_KEYWORD_PATTERN="${LOG_KEYWORD_PATTERN:-error|panic|fatal}"
  LOG_KEYWORD_CASE_INSENSITIVE="${LOG_KEYWORD_CASE_INSENSITIVE:-true}"
  LOG_KEYWORD_MAX_MATCH_LINES="${LOG_KEYWORD_MAX_MATCH_LINES:-5}"
  LOG_SCAN_GLOB="${LOG_SCAN_GLOB:-$APP_LOG}"
  LOG_REALTIME_ENABLED="${LOG_REALTIME_ENABLED:-true}"
  LOG_SOURCE_MODE="${LOG_SOURCE_MODE:-local}"
  REMOTE_SSH_HOST="${REMOTE_SSH_HOST:-}"
  REMOTE_SSH_PORT="${REMOTE_SSH_PORT:-22}"
  REMOTE_SSH_USER="${REMOTE_SSH_USER:-}"
  REMOTE_SSH_KEY_PATH="${REMOTE_SSH_KEY_PATH:-}"
  SSH_CONNECT_TIMEOUT="${SSH_CONNECT_TIMEOUT:-5}"
  SSH_STRICT_HOST_KEY_CHECKING="${SSH_STRICT_HOST_KEY_CHECKING:-accept-new}"
  DINGTALK_WEBHOOK="${DINGTALK_WEBHOOK:-}"
  DINGTALK_SECRET="${DINGTALK_SECRET:-}"
  AT_ALL="${AT_ALL:-false}"
  HOST_NAME="${HOST_NAME:-$(hostname)}"
}

ensure_runtime() {
  mkdir -p "$LOG_DIR" "$LOG_OFFSET_DIR"
  touch "$APP_LOG" "$MONITOR_LOG"
}

timestamp() {
  date '+%Y-%m-%d %H:%M:%S'
}

log() {
  local line
  line="[$(timestamp)] $1"
  printf '%s\n' "$line" >> "$MONITOR_LOG"
  if [[ -t 1 ]]; then
    printf '%s\n' "$line"
  fi
}

cleanup_monitor() {
  stop_log_watcher
  rm -f "$MONITOR_PID_FILE"
  exit 0
}

run_tcp_check() {
  local host="$1"
  local port="$2"

  if command -v nc >/dev/null 2>&1; then
    nc -z -w 2 "$host" "$port" >/dev/null 2>&1 && return 0
    nc -z -G 2 "$host" "$port" >/dev/null 2>&1 && return 0
  fi

  (exec 3<>"/dev/tcp/$host/$port") >/dev/null 2>&1
}

run_ssh_command() {
  local remote_command="$1"
  local -a ssh_cmd=(
    ssh
    -n
    -p "$REMOTE_SSH_PORT"
    -o "BatchMode=yes"
    -o "ConnectTimeout=${SSH_CONNECT_TIMEOUT}"
    -o "StrictHostKeyChecking=${SSH_STRICT_HOST_KEY_CHECKING}"
  )

  if [[ -n "$REMOTE_SSH_KEY_PATH" ]]; then
    ssh_cmd+=(-i "$REMOTE_SSH_KEY_PATH")
  fi

  ssh_cmd+=("${REMOTE_SSH_USER}@${REMOTE_SSH_HOST}" "$remote_command")
  "${ssh_cmd[@]}"
}

run_ssh_script() {
  local script="$1"
  shift
  local -a ssh_cmd=(
    ssh
    -p "$REMOTE_SSH_PORT"
    -o "BatchMode=yes"
    -o "ConnectTimeout=${SSH_CONNECT_TIMEOUT}"
    -o "StrictHostKeyChecking=${SSH_STRICT_HOST_KEY_CHECKING}"
  )

  if [[ -n "$REMOTE_SSH_KEY_PATH" ]]; then
    ssh_cmd+=(-i "$REMOTE_SSH_KEY_PATH")
  fi

  ssh_cmd+=("${REMOTE_SSH_USER}@${REMOTE_SSH_HOST}" "bash -s" -- "$@")
  printf '%s\n' "$script" | "${ssh_cmd[@]}"
}

shell_escape() {
  printf '%q' "$1"
}

normalize_bool() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

is_true() {
  case "$(normalize_bool "$1")" in
    true|1|yes|y|on)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

validate_number() {
  [[ "$1" =~ ^[0-9]+$ ]]
}

validate_choice() {
  local value="$1"
  shift
  local choice

  for choice in "$@"; do
    if [[ "$value" == "$choice" ]]; then
      return 0
    fi
  done

  return 1
}

validate_config() {
  local value name grep_status port ssh_required=false

  for name in CHECK_INTERVAL HEALTHCHECK_TIMEOUT HEALTHCHECK_FAIL_THRESHOLD NOTIFY_COOLDOWN_SECONDS LOG_NOTIFY_COOLDOWN_SECONDS LOG_KEYWORD_MAX_MATCH_LINES PORT_CHECK_FAIL_THRESHOLD PORT_CHECK_GRACE_SECONDS REMOTE_SSH_PORT SSH_CONNECT_TIMEOUT; do
    value="${!name}"
    if ! validate_number "$value"; then
      printf '配置错误: %s 必须是非负整数，当前值为 %s\n' "$name" "$value" >&2
      exit 1
    fi
  done

  if ! validate_choice "$APP_MANAGEMENT_MODE" local ssh disabled; then
    printf '配置错误: APP_MANAGEMENT_MODE 只能是 local / ssh / disabled，当前值为 %s\n' "$APP_MANAGEMENT_MODE" >&2
    exit 1
  fi

  if ! validate_choice "$LOG_SOURCE_MODE" local ssh; then
    printf '配置错误: LOG_SOURCE_MODE 只能是 local / ssh，当前值为 %s\n' "$LOG_SOURCE_MODE" >&2
    exit 1
  fi

  if ! validate_choice "$PORT_CHECK_MODE" tcp ssh; then
    printf '配置错误: PORT_CHECK_MODE 只能是 tcp / ssh，当前值为 %s\n' "$PORT_CHECK_MODE" >&2
    exit 1
  fi

  if [[ "$APP_MANAGEMENT_MODE" == "ssh" || "$LOG_SOURCE_MODE" == "ssh" ]]; then
    ssh_required=true
  fi

  if is_true "$PORT_CHECK_ENABLED"; then
    if [[ -z "$MONITOR_PORTS" ]]; then
      printf '配置错误: PORT_CHECK_ENABLED=true 时 MONITOR_PORTS 不能为空\n' >&2
      exit 1
    fi

    while IFS= read -r port; do
      [[ -z "$port" ]] && continue
      if ! validate_number "$port"; then
        printf '配置错误: MONITOR_PORTS 中的端口必须是数字，当前值为 %s\n' "$port" >&2
        exit 1
      fi
    done < <(normalize_ports)

    if [[ "$PORT_CHECK_MODE" == "ssh" ]]; then
      ssh_required=true
    fi
  fi

  if [[ "$ssh_required" == "true" ]]; then
    if ! command -v ssh >/dev/null 2>&1; then
      printf '配置错误: ssh 模式依赖 ssh 客户端，但当前系统未找到 ssh\n' >&2
      exit 1
    fi

    if [[ -z "$REMOTE_SSH_HOST" || -z "$REMOTE_SSH_USER" ]]; then
      printf '配置错误: ssh 模式需要 REMOTE_SSH_HOST 和 REMOTE_SSH_USER\n' >&2
      exit 1
    fi

    if [[ -n "$REMOTE_SSH_KEY_PATH" && ! -f "$REMOTE_SSH_KEY_PATH" ]]; then
      printf '配置错误: REMOTE_SSH_KEY_PATH 指向的文件不存在: %s\n' "$REMOTE_SSH_KEY_PATH" >&2
      exit 1
    fi
  fi

  if is_true "$LOG_KEYWORD_ALERT_ENABLED"; then
    if [[ -z "$LOG_KEYWORD_PATTERN" ]]; then
      printf '配置错误: LOG_KEYWORD_PATTERN 不能为空\n' >&2
      exit 1
    fi

    if [[ -z "$LOG_SCAN_GLOB" ]]; then
      printf '配置错误: LOG_SCAN_GLOB 不能为空\n' >&2
      exit 1
    fi

    if is_true "$LOG_KEYWORD_CASE_INSENSITIVE"; then
      printf '' | grep -Eiq "$LOG_KEYWORD_PATTERN" >/dev/null 2>&1
    else
      printf '' | grep -Eq "$LOG_KEYWORD_PATTERN" >/dev/null 2>&1
    fi
    grep_status=$?

    if [[ "$grep_status" -eq 2 ]]; then
      printf '配置错误: LOG_KEYWORD_PATTERN 不是合法的正则表达式: %s\n' "$LOG_KEYWORD_PATTERN" >&2
      exit 1
    fi

    if [[ "$LOG_SOURCE_MODE" == "ssh" ]] && ! is_true "$LOG_REALTIME_ENABLED"; then
      printf '配置错误: 远程日志模式当前只支持实时监听，请将 LOG_REALTIME_ENABLED 设为 true\n' >&2
      exit 1
    fi
  fi
}

get_pid_from_file() {
  local file="$1"
  if [[ -f "$file" ]]; then
    tr -d '[:space:]' < "$file"
  fi
}

is_pid_running() {
  local pid="$1"
  if [[ -z "$pid" ]]; then
    return 1
  fi
  kill -0 "$pid" >/dev/null 2>&1
}

get_app_pid() {
  get_pid_from_file "$PID_FILE"
}

get_monitor_pid() {
  get_pid_from_file "$MONITOR_PID_FILE"
}

is_app_running() {
  local pid
  pid="$(get_app_pid)"
  is_pid_running "$pid"
}

is_monitor_running() {
  local pid
  pid="$(get_monitor_pid)"
  is_pid_running "$pid"
}

json_escape() {
  local value="$1"
  value="${value//\\/\\\\}"
  value="${value//\"/\\\"}"
  value="${value//$'\n'/\\n}"
  value="${value//$'\r'/}"
  printf '%s' "$value"
}

rawurlencode() {
  local string="$1"
  local encoded=""
  local pos char hex

  for ((pos = 0; pos < ${#string}; pos++)); do
    char="${string:$pos:1}"
    case "$char" in
      [a-zA-Z0-9.~_-])
        encoded+="$char"
        ;;
      *)
        printf -v hex '%%%02X' "'$char"
        encoded+="$hex"
        ;;
    esac
  done

  printf '%s' "$encoded"
}

build_dingtalk_webhook() {
  local webhook="$DINGTALK_WEBHOOK"
  local separator timestamp_ms string_to_sign sign

  if [[ -z "$webhook" ]]; then
    return 1
  fi

  if [[ -n "$DINGTALK_SECRET" ]]; then
    if ! command -v openssl >/dev/null 2>&1; then
      log "未找到 openssl，无法为钉钉机器人追加签名。"
      printf '%s' "$webhook"
      return 0
    fi

    timestamp_ms="$(( $(date +%s) * 1000 ))"
    string_to_sign="${timestamp_ms}\n${DINGTALK_SECRET}"
    sign="$(
      printf '%b' "$string_to_sign" \
        | openssl dgst -sha256 -hmac "$DINGTALK_SECRET" -binary \
        | base64 \
        | tr -d '\n'
    )"

    separator='?'
    if [[ "$webhook" == *'?'* ]]; then
      separator='&'
    fi

    webhook="${webhook}${separator}timestamp=${timestamp_ms}&sign=$(rawurlencode "$sign")"
  fi
  
  printf '%s' "$webhook"
}

send_dingtalk_message() {
  local title="$1"
  local text="$2"
  local at_all_value="false"
  local webhook payload response

  if [[ -z "$DINGTALK_WEBHOOK" ]]; then
    log "未配置 DINGTALK_WEBHOOK，跳过钉钉通知: $title"
    return 0
  fi

  if is_true "$AT_ALL"; then
    at_all_value="true"
  fi

  webhook="$(build_dingtalk_webhook)" || return 1
  payload=$(
    cat <<EOF
{"msgtype":"markdown","markdown":{"title":"$(json_escape "$title")","text":"$(json_escape "$text")"},"at":{"isAtAll":$at_all_value}}
EOF
  )

  response="$(
    curl --silent --show-error \
      --max-time 10 \
      --header 'Content-Type: application/json' \
      --data "$payload" \
      "$webhook"
  )"

  if [[ "$response" == *'"errcode":0'* || "$response" == *'"errmsg":"ok"'* ]]; then
    log "钉钉通知发送成功: $title"
    return 0
  fi

  log "钉钉通知返回异常: $response"
  return 1
}

cooldown_file() {
  printf '%s/.notify_%s.ts' "$LOG_DIR" "$1"
}

can_notify() {
  local key="$1"
  local cooldown="${2:-$NOTIFY_COOLDOWN_SECONDS}"
  local now last_sent file

  if [[ "$cooldown" -eq 0 ]]; then
    return 0
  fi

  now="$(date +%s)"
  file="$(cooldown_file "$key")"

  if [[ ! -f "$file" ]]; then
    return 0
  fi

  last_sent="$(tr -d '[:space:]' < "$file" 2>/dev/null)"
  if ! validate_number "$last_sent"; then
    return 0
  fi

  if (( now - last_sent >= cooldown )); then
    return 0
  fi

  return 1
}

mark_notified() {
  local key="$1"
  date +%s > "$(cooldown_file "$key")"
}

notify_with_cooldown() {
  local key="$1"
  local title="$2"
  local text="$3"
  local cooldown="${4:-$NOTIFY_COOLDOWN_SECONDS}"

  if ! can_notify "$key" "$cooldown"; then
    log "通知仍处于冷却期，跳过发送: $title"
    return 0
  fi

  if send_dingtalk_message "$title" "$text"; then
    mark_notified "$key"
    return 0
  fi

  return 1
}

tail_app_log() {
  if [[ -f "$APP_LOG" ]]; then
    tail -n 8 "$APP_LOG" 2>/dev/null
  fi
}

app_failure_message() {
  local reason="$1"
  local log_snippet

  log_snippet="$(tail_app_log)"
  cat <<EOF
### ${APP_NAME} 运行异常

- 主机: ${HOST_NAME}
- 时间: $(timestamp)
- 原因: ${reason}
- 工作目录: ${APP_WORKDIR}
- 启动命令: \`${APP_CMD}\`

最近日志:
\`\`\`
${log_snippet}
\`\`\`
EOF
}

app_recovery_message() {
  local reason="$1"
  cat <<EOF
### ${APP_NAME} 已恢复

- 主机: ${HOST_NAME}
- 时间: $(timestamp)
- 说明: ${reason}
- 当前 PID: $(get_app_pid)
EOF
}

health_failure_message() {
  cat <<EOF
### ${APP_NAME} 健康检查失败

- 主机: ${HOST_NAME}
- 时间: $(timestamp)
- 检查地址: ${HEALTHCHECK_URL}
- 原因: ${LAST_HEALTH_REASON}
- 当前 PID: $(get_app_pid)
EOF
}

port_failure_message() {
  cat <<EOF
### ${APP_NAME} 关键端口异常

- 主机: ${HOST_NAME}
- 时间: $(timestamp)
- 监控端口: ${MONITOR_PORTS}
- 原因: ${LAST_PORT_REASON}
EOF
}

log_keyword_message() {
  local log_file="$1"
  local match_count="$2"
  local matches="$3"

  cat <<EOF
### ${APP_NAME} 日志命中异常关键字

- 主机: ${HOST_NAME}
- 时间: $(timestamp)
- 关键字规则: \`${LOG_KEYWORD_PATTERN}\`
- 本次命中行数: ${match_count}
- 日志文件: \`${log_file}\`

命中内容（最多展示 ${LOG_KEYWORD_MAX_MATCH_LINES} 行）:
\`\`\`
${matches}
\`\`\`
EOF
}

sanitize_for_filename() {
  printf '%s' "$1" | sed 's/[^A-Za-z0-9._-]/_/g'
}

get_file_size() {
  local file="$1"

  if [[ ! -f "$file" ]]; then
    printf '0'
    return 0
  fi

  wc -c < "$file" | tr -d '[:space:]'
}

normalize_ports() {
  printf '%s\n' "$MONITOR_PORTS" | tr ', ' '\n\n' | awk 'NF'
}

is_port_listening() {
  local port="$1"

  case "$PORT_CHECK_MODE" in
    tcp)
      run_tcp_check "$PORT_CHECK_HOST" "$port"
      ;;
    ssh)
      run_ssh_script '
set -e

port="$1"

if command -v lsof >/dev/null 2>&1; then
  lsof -nP -iTCP:"$port" -sTCP:LISTEN >/dev/null 2>&1
elif command -v ss >/dev/null 2>&1; then
  ss -ltn 2>/dev/null | awk "NR > 1 {print \$4}" | grep -Eq "(^|[\\[\\]:.*])${port}$"
elif command -v netstat >/dev/null 2>&1; then
  netstat -an 2>/dev/null | grep -E "[\\.:]${port}[[:space:]].*LISTEN" >/dev/null 2>&1
else
  echo "未找到 lsof / ss / netstat，无法执行 SSH 端口检查" >&2
  exit 127
fi
' "$port"
      ;;
  esac
}

check_ports() {
  local port
  local missing_ports=()

  if ! is_true "$PORT_CHECK_ENABLED"; then
    LAST_PORT_REASON=""
    return 0
  fi

  while IFS= read -r port; do
    [[ -z "$port" ]] && continue
    if ! is_port_listening "$port"; then
      missing_ports+=("$port")
    fi
  done < <(normalize_ports)

  if [[ "${#missing_ports[@]}" -eq 0 ]]; then
    LAST_PORT_REASON=""
    return 0
  fi

  LAST_PORT_REASON="缺失监听端口: ${missing_ports[*]}"
  return 1
}

should_skip_app_start() {
  if [[ "$APP_MANAGEMENT_MODE" == "disabled" ]]; then
    return 0
  fi

  if is_true "$PROCESS_MONITOR_ENABLED"; then
    return 1
  fi

  if ! is_true "$PORT_CHECK_ENABLED"; then
    return 1
  fi

  if check_ports; then
    return 0
  fi

  return 1
}

execute_in_app_workdir() {
  local command="$1"
  local escaped_workdir

  printf -v escaped_workdir '%q' "$APP_WORKDIR"

  case "$APP_MANAGEMENT_MODE" in
    local)
      bash -lc "cd ${escaped_workdir} || exit 1; ${command}"
      ;;
    ssh)
      run_ssh_command "bash -lc 'cd ${escaped_workdir} || exit 1; ${command}'"
      ;;
    disabled)
      return 1
      ;;
  esac
}

offset_file_for_log() {
  local log_file="$1"
  printf '%s/%s.offset' "$LOG_OFFSET_DIR" "$(sanitize_for_filename "$log_file")"
}

get_offset_from_file() {
  local offset_file="$1"
  local offset="0"

  if [[ -f "$offset_file" ]]; then
    offset="$(tr -d '[:space:]' < "$offset_file" 2>/dev/null)"
  fi

  if ! validate_number "$offset"; then
    offset="0"
  fi

  printf '%s' "$offset"
}

save_offset_to_file() {
  local offset_file="$1"
  local offset="$2"
  printf '%s' "$offset" > "$offset_file"
}

list_log_targets() {
  local quoted_glob

  if [[ -z "$LOG_SCAN_GLOB" ]]; then
    return 0
  fi

  if [[ "$LOG_SOURCE_MODE" == "ssh" ]]; then
    printf -v quoted_glob '%q' "$LOG_SCAN_GLOB"
    run_ssh_command "LOG_SCAN_GLOB=$quoted_glob bash -lc 'shopt -s nullglob; eval \"files=(\$LOG_SCAN_GLOB)\"; for f in \"\${files[@]}\"; do [[ -f \"\$f\" ]] && printf \"%s\\n\" \"\$f\"; done'"
    return 0
  fi

  compgen -G "$LOG_SCAN_GLOB" || true
}

initialize_log_offsets() {
  local log_file offset_file

  while IFS= read -r log_file; do
    [[ -z "$log_file" ]] && continue
    offset_file="$(offset_file_for_log "$log_file")"
    if [[ ! -f "$offset_file" ]]; then
      save_offset_to_file "$offset_file" "$(get_file_size "$log_file")"
    fi
  done < <(list_log_targets)
}

extract_keyword_matches() {
  local content="$1"

  if is_true "$LOG_KEYWORD_CASE_INSENSITIVE"; then
    printf '%s' "$content" | grep -Ei "$LOG_KEYWORD_PATTERN" 2>/dev/null
  else
    printf '%s' "$content" | grep -E "$LOG_KEYWORD_PATTERN" 2>/dev/null
  fi
}

build_targets_signature() {
  local data="$1"

  if [[ -z "$data" ]]; then
    printf 'none'
    return 0
  fi

  printf '%s' "$data" | cksum | awk '{print $1 ":" $2}'
}

stop_log_watcher() {
  if is_pid_running "$LOG_WATCHER_PID"; then
    kill "$LOG_WATCHER_PID" >/dev/null 2>&1 || true
    wait "$LOG_WATCHER_PID" 2>/dev/null || true
  fi

  LOG_WATCHER_PID=""
  LOG_WATCH_TARGETS_SIGNATURE=""
}

scan_single_log_file() {
  local log_file="$1"
  local offset_file current_size offset new_content matches match_count displayed_matches cooldown_key

  offset_file="$(offset_file_for_log "$log_file")"
  current_size="$(get_file_size "$log_file")"
  offset="$(get_offset_from_file "$offset_file")"

  if (( current_size < offset )); then
    log "检测到日志文件被截断，日志扫描游标已重置: ${log_file}"
    offset=0
  fi

  save_offset_to_file "$offset_file" "$current_size"

  if (( current_size == offset )); then
    return 0
  fi

  new_content="$(tail -c +"$((offset + 1))" "$log_file" 2>/dev/null)"
  if [[ -z "$new_content" ]]; then
    return 0
  fi

  matches="$(extract_keyword_matches "$new_content" || true)"
  if [[ -z "$matches" ]]; then
    return 0
  fi

  match_count="$(printf '%s\n' "$matches" | wc -l | tr -d '[:space:]')"
  displayed_matches="$(printf '%s\n' "$matches" | head -n "$LOG_KEYWORD_MAX_MATCH_LINES")"
  cooldown_key="log_keyword_$(sanitize_for_filename "$log_file")"

  log "检测到日志文件 ${log_file} 命中关键字 ${match_count} 行，准备发送告警"
  notify_with_cooldown "$cooldown_key" "${APP_NAME} 日志异常" "$(log_keyword_message "$log_file" "$match_count" "$displayed_matches")" "$LOG_NOTIFY_COOLDOWN_SECONDS" || true
}

check_log_keywords() {
  local log_file

  if ! is_true "$LOG_KEYWORD_ALERT_ENABLED"; then
    return 0
  fi

  while IFS= read -r log_file; do
    [[ -z "$log_file" ]] && continue
    scan_single_log_file "$log_file"
  done < <(list_log_targets)
}

handle_realtime_log_line() {
  local log_file="$1"
  local line="$2"
  local cooldown_key

  if ! extract_keyword_matches "$line" >/dev/null 2>&1; then
    return 0
  fi

  cooldown_key="log_keyword_$(sanitize_for_filename "$log_file")"
  log "实时监听命中关键字: ${log_file}"
  notify_with_cooldown "$cooldown_key" "${APP_NAME} 日志异常" "$(log_keyword_message "$log_file" "1" "$line")" "$LOG_NOTIFY_COOLDOWN_SECONDS" || true
}

run_realtime_log_watcher() {
  local -a targets=("$@")
  local current_file=""
  local line
  local remote_tail_cmd=""
  local target
  local quoted_target

  if [[ "${#targets[@]}" -eq 1 ]]; then
    current_file="${targets[0]}"
  fi

  if [[ "$LOG_SOURCE_MODE" == "ssh" ]]; then
    remote_tail_cmd="tail -n 0 -F"
    for target in "${targets[@]}"; do
      printf -v quoted_target '%q' "$target"
      remote_tail_cmd+=" ${quoted_target}"
    done
  fi

  while IFS= read -r line; do
    if [[ "${#targets[@]}" -gt 1 && "$line" == "==>"*" <==" ]]; then
      current_file="${line#==> }"
      current_file="${current_file% <==}"
      continue
    fi

    if [[ -z "$current_file" ]]; then
      continue
    fi

    handle_realtime_log_line "$current_file" "$line"
  done < <(
    if [[ "$LOG_SOURCE_MODE" == "ssh" ]]; then
      run_ssh_command "$remote_tail_cmd 2>/dev/null"
    else
      tail -n 0 -F "${targets[@]}" 2>/dev/null
    fi
  )
}

refresh_log_watcher() {
  local -a targets=()
  local targets_data=""
  local signature
  local target

  if ! is_true "$LOG_KEYWORD_ALERT_ENABLED" || ! is_true "$LOG_REALTIME_ENABLED"; then
    stop_log_watcher
    return 0
  fi

  while IFS= read -r target; do
    [[ -z "$target" ]] && continue
    targets+=("$target")
  done < <(list_log_targets)
  if [[ "${#targets[@]}" -eq 0 ]]; then
    stop_log_watcher
    return 0
  fi

  for target in "${targets[@]}"; do
    targets_data+="${target}"$'\n'
  done
  signature="$(build_targets_signature "$targets_data")"

  if is_pid_running "$LOG_WATCHER_PID" && [[ "$LOG_WATCH_TARGETS_SIGNATURE" == "$signature" ]]; then
    return 0
  fi

  stop_log_watcher
  run_realtime_log_watcher "${targets[@]}" &
  LOG_WATCHER_PID=$!
  LOG_WATCH_TARGETS_SIGNATURE="$signature"
  log "实时日志监听已启动，监控 ${#targets[@]} 个文件"
}

check_health() {
  local http_code curl_exit

  if [[ -z "$HEALTHCHECK_URL" ]]; then
    LAST_HEALTH_REASON=""
    return 0
  fi

  http_code="$(
    curl --silent --output /dev/null --write-out '%{http_code}' \
      --max-time "$HEALTHCHECK_TIMEOUT" \
      "$HEALTHCHECK_URL"
  )"
  curl_exit=$?

  if [[ "$curl_exit" -ne 0 ]]; then
    LAST_HEALTH_REASON="curl 访问失败，退出码 ${curl_exit}"
    return 1
  fi

  if [[ "$http_code" =~ ^[23][0-9][0-9]$ ]]; then
    LAST_HEALTH_REASON=""
    return 0
  fi

  LAST_HEALTH_REASON="HTTP 状态码 ${http_code}"
  return 1
}

start_app() {
  local pid escaped_workdir

  if [[ "$APP_MANAGEMENT_MODE" == "disabled" ]]; then
    log "应用控制已禁用，跳过启动命令"
    return 1
  fi

  if [[ "$APP_MANAGEMENT_MODE" == "ssh" ]]; then
    log "正在通过 SSH 启动 ${APP_NAME} ..."
    if execute_in_app_workdir "$APP_CMD" >> "$APP_LOG" 2>&1; then
      log "${APP_NAME} 远程启动命令执行成功"
      return 0
    fi

    log "${APP_NAME} 远程启动失败，请检查 ${APP_LOG}"
    notify_with_cooldown "startup_failed" "${APP_NAME} 启动失败" "$(app_failure_message "远程启动命令执行失败")" || true
    return 1
  fi

  pid="$(get_app_pid)"
  if is_pid_running "$pid"; then
    log "${APP_NAME} 已在运行中，PID=${pid}"
    return 0
  fi

  rm -f "$PID_FILE"
  printf -v escaped_workdir '%q' "$APP_WORKDIR"

  log "正在启动 ${APP_NAME} ..."
  nohup bash -lc "cd ${escaped_workdir} || exit 1; ${APP_CMD}" >> "$APP_LOG" 2>&1 &
  pid=$!
  echo "$pid" > "$PID_FILE"
  sleep 1

  if is_pid_running "$pid"; then
    log "${APP_NAME} 启动成功，PID=${pid}"
    return 0
  fi

  rm -f "$PID_FILE"
  log "${APP_NAME} 启动失败，请检查 ${APP_LOG}"
  notify_with_cooldown "startup_failed" "${APP_NAME} 启动失败" "$(app_failure_message "启动阶段进程即退出")" || true
  return 1
}

run_stop_command() {
  if [[ -z "$APP_STOP_CMD" ]]; then
    return 1
  fi

  log "正在执行停止命令: ${APP_STOP_CMD}"

  if execute_in_app_workdir "$APP_STOP_CMD" >> "$APP_LOG" 2>&1; then
    log "停止命令执行完成"
    return 0
  fi

  log "停止命令执行失败"
  return 1
}

stop_app() {
  local pid

  if [[ "$APP_MANAGEMENT_MODE" == "disabled" ]]; then
    log "应用控制已禁用，跳过停止命令"
    return 1
  fi

  if run_stop_command; then
    rm -f "$PID_FILE"
    log "${APP_NAME} 停止流程已完成"
    return 0
  fi

  pid="$(get_app_pid)"
  if ! is_pid_running "$pid"; then
    rm -f "$PID_FILE"
    log "${APP_NAME} 当前未运行"
    return 0
  fi

  log "正在停止 ${APP_NAME}，PID=${pid}"
  kill "$pid" >/dev/null 2>&1 || true

  for _ in 1 2 3 4 5; do
    if ! is_pid_running "$pid"; then
      break
    fi
    sleep 1
  done

  if is_pid_running "$pid"; then
    kill -9 "$pid" >/dev/null 2>&1 || true
  fi

  rm -f "$PID_FILE"
  log "${APP_NAME} 已停止"
}

stop_monitor() {
  local pid

  pid="$(get_monitor_pid)"
  if ! is_pid_running "$pid"; then
    rm -f "$MONITOR_PID_FILE"
    return 0
  fi

  log "正在停止监控进程，PID=${pid}"
  kill "$pid" >/dev/null 2>&1 || true
  rm -f "$MONITOR_PID_FILE"
}

start_monitor_daemon() {
  local pid

  pid="$(get_monitor_pid)"
  if is_pid_running "$pid"; then
    log "监控进程已在运行中，PID=${pid}"
    return 0
  fi

  rm -f "$MONITOR_PID_FILE"
  nohup env ENV_FILE="$ENV_FILE" "$SCRIPT_PATH" monitor >/dev/null 2>&1 &
  pid=$!
  echo "$pid" > "$MONITOR_PID_FILE"
  log "监控进程已启动，PID=${pid}"
}

status_command() {
  local app_status monitor_status app_pid monitor_pid
  local log_mode
  local port_mode
  local source_mode

  app_pid="$(get_app_pid)"
  monitor_pid="$(get_monitor_pid)"

  if ! is_true "$PROCESS_MONITOR_ENABLED"; then
    app_status="disabled"
  elif is_pid_running "$app_pid"; then
    app_status="running"
  else
    app_status="stopped"
  fi

  if is_pid_running "$monitor_pid"; then
    monitor_status="running"
  else
    monitor_status="stopped"
  fi

  printf '应用状态: %s' "$app_status"
  if [[ -n "$app_pid" ]] && is_true "$PROCESS_MONITOR_ENABLED"; then
    printf ' (PID=%s)' "$app_pid"
  fi
  printf '\n'

  printf '监控状态: %s' "$monitor_status"
  if [[ -n "$monitor_pid" ]]; then
    printf ' (PID=%s)' "$monitor_pid"
  fi
  printf '\n'

  printf '应用日志: %s\n' "$APP_LOG"
  printf '监控日志: %s\n' "$MONITOR_LOG"
  printf '日志扫描范围: %s\n' "$LOG_SCAN_GLOB"
  if is_true "$LOG_REALTIME_ENABLED"; then
    log_mode="realtime"
  else
    log_mode="polling"
  fi
  printf '日志监听模式: %s\n' "$log_mode"
  source_mode="$LOG_SOURCE_MODE"
  if [[ "$LOG_SOURCE_MODE" == "ssh" ]]; then
    source_mode="${source_mode} (${REMOTE_SSH_USER}@${REMOTE_SSH_HOST}:${REMOTE_SSH_PORT})"
  fi
  printf '日志来源: %s\n' "$source_mode"
  if is_true "$PORT_CHECK_ENABLED"; then
    if [[ "$PORT_CHECK_MODE" == "ssh" ]]; then
      port_mode="ssh (${REMOTE_SSH_USER}@${REMOTE_SSH_HOST}:${REMOTE_SSH_PORT} => ${MONITOR_PORTS})"
    else
      port_mode="tcp (${PORT_CHECK_HOST}:${MONITOR_PORTS})"
    fi
  else
    port_mode="disabled"
  fi
  printf '端口监控: %s\n' "$port_mode"
  printf '应用控制模式: %s\n' "$APP_MANAGEMENT_MODE"
}

test_notification() {
  notify_with_cooldown "manual_test_$(date +%s)" "${APP_NAME} 测试通知" "### ${APP_NAME} 测试通知

- 主机: ${HOST_NAME}
- 时间: $(timestamp)
- 说明: 如果你收到了这条消息，说明钉钉机器人已经接通。"
}

start_command() {
  if should_skip_app_start; then
    log "检测到关键端口已就绪，跳过应用启动，仅启动监控"
  else
    start_app
  fi

  start_monitor_daemon
}

attach_command() {
  log "仅启动监控，不执行应用启动命令"
  start_monitor_daemon
}

monitor_loop() {
  local health_failures=0
  local health_alert_active=0
  local port_failures=0
  local port_alert_active=0
  local last_start_time
  local pid

  echo "$$" > "$MONITOR_PID_FILE"
  trap cleanup_monitor INT TERM EXIT
  last_start_time="$(date +%s)"

  if is_true "$LOG_REALTIME_ENABLED"; then
    refresh_log_watcher
  else
    initialize_log_offsets
  fi
  log "监控循环启动成功"

  while true; do
    if is_true "$PROCESS_MONITOR_ENABLED"; then
      pid="$(get_app_pid)"

      if ! is_pid_running "$pid"; then
        log "检测到 ${APP_NAME} 进程已退出"
        notify_with_cooldown "process_down" "${APP_NAME} 运行异常" "$(app_failure_message "监控发现进程已退出")" || true

        if is_true "$AUTO_RESTART"; then
          if start_app; then
            notify_with_cooldown "process_restart" "${APP_NAME} 已自动重启" "$(app_recovery_message "监控脚本检测到异常后已自动拉起")" || true
          else
            notify_with_cooldown "restart_failed" "${APP_NAME} 自动重启失败" "$(app_failure_message "自动重启失败")" || true
          fi
        fi

        sleep "$CHECK_INTERVAL"
        continue
      fi
    fi

    if is_true "$LOG_REALTIME_ENABLED"; then
      refresh_log_watcher
    else
      check_log_keywords
    fi

    if is_true "$PORT_CHECK_ENABLED"; then
      if (( $(date +%s) - last_start_time < PORT_CHECK_GRACE_SECONDS )); then
        :
      elif check_ports; then
        if [[ "$port_alert_active" -eq 1 ]]; then
          notify_with_cooldown "port_recovered" "${APP_NAME} 端口检查已恢复" "$(app_recovery_message "关键端口恢复正常")" || true
        fi
        port_failures=0
        port_alert_active=0
      else
        port_failures=$((port_failures + 1))
        log "端口检查失败 ${port_failures}/${PORT_CHECK_FAIL_THRESHOLD}: ${LAST_PORT_REASON}"

        if (( port_failures >= PORT_CHECK_FAIL_THRESHOLD )) && [[ "$port_alert_active" -eq 0 ]]; then
          notify_with_cooldown "port_failed" "${APP_NAME} 关键端口异常" "$(port_failure_message)" || true
          port_alert_active=1

          if is_true "$AUTO_RESTART_ON_PORT_FAILURE"; then
            stop_app
            if start_app; then
              last_start_time="$(date +%s)"
              notify_with_cooldown "port_restart" "${APP_NAME} 端口异常后已重启" "$(app_recovery_message "关键端口异常后执行自动重启")" || true
              port_failures=0
              port_alert_active=0
            else
              notify_with_cooldown "port_restart_failed" "${APP_NAME} 端口异常后重启失败" "$(app_failure_message "关键端口异常后自动重启失败")" || true
            fi
          fi
        fi
      fi
    fi

    if [[ -n "$HEALTHCHECK_URL" ]]; then
      if check_health; then
        if [[ "$health_alert_active" -eq 1 ]]; then
          notify_with_cooldown "health_recovered" "${APP_NAME} 健康检查已恢复" "$(app_recovery_message "健康检查恢复正常")" || true
        fi
        health_failures=0
        health_alert_active=0
      else
        health_failures=$((health_failures + 1))
        log "健康检查失败 ${health_failures}/${HEALTHCHECK_FAIL_THRESHOLD}: ${LAST_HEALTH_REASON}"

        if (( health_failures >= HEALTHCHECK_FAIL_THRESHOLD )) && [[ "$health_alert_active" -eq 0 ]]; then
          notify_with_cooldown "health_failed" "${APP_NAME} 健康检查失败" "$(health_failure_message)" || true
          health_alert_active=1

          if is_true "$AUTO_RESTART_ON_HEALTHCHECK"; then
            stop_app
            if start_app; then
              notify_with_cooldown "health_restart" "${APP_NAME} 健康检查异常后已重启" "$(app_recovery_message "健康检查异常后执行自动重启")" || true
              health_failures=0
              health_alert_active=0
            else
              notify_with_cooldown "health_restart_failed" "${APP_NAME} 健康检查异常后重启失败" "$(app_failure_message "健康检查异常后自动重启失败")" || true
            fi
          fi
        fi
      fi
    fi

    sleep "$CHECK_INTERVAL"
  done
}

usage() {
  cat <<EOF
用法: $0 {start|attach|stop|restart|status|monitor|notify-test}

start       如果服务未就绪则启动应用，并在后台启动监控
attach      只启动监控，不执行应用启动命令
stop        停止监控并停止应用
restart     重启应用和监控
status      查看当前状态
monitor     前台运行监控循环，便于调试
notify-test 发送一条钉钉测试通知

默认读取配置文件: ${ENV_FILE}
EOF
}

main() {
  local command="${1:-status}"

  load_env
  validate_config
  ensure_runtime

  case "$command" in
    start)
      start_command
      ;;
    attach)
      attach_command
      ;;
    stop)
      stop_monitor
      stop_app
      ;;
    restart)
      stop_monitor
      stop_app
      start_app
      start_monitor_daemon
      ;;
    status)
      status_command
      ;;
    monitor)
      monitor_loop
      ;;
    notify-test)
      test_notification
      ;;
    *)
      usage
      exit 1
      ;;
  esac
}

main "$@"
