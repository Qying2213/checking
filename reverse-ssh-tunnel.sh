#!/usr/bin/env bash

set -u

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${ENV_FILE:-$BASE_DIR/.reverse-tunnel.env}"

load_env() {
  if [[ -f "$ENV_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$ENV_FILE"
  fi

  TUNNEL_NAME="${TUNNEL_NAME:-local-dev-to-remote-monitor}"
  REMOTE_SERVER_HOST="${REMOTE_SERVER_HOST:-}"
  REMOTE_SERVER_PORT="${REMOTE_SERVER_PORT:-22}"
  REMOTE_SERVER_USER="${REMOTE_SERVER_USER:-}"
  REMOTE_SERVER_KEY_PATH="${REMOTE_SERVER_KEY_PATH:-}"
  REMOTE_BIND_HOST="${REMOTE_BIND_HOST:-0.0.0.0}"
  REMOTE_FORWARD_PORT="${REMOTE_FORWARD_PORT:-2222}"
  LOCAL_TARGET_HOST="${LOCAL_TARGET_HOST:-127.0.0.1}"
  LOCAL_TARGET_PORT="${LOCAL_TARGET_PORT:-22}"
  SSH_CONNECT_TIMEOUT="${SSH_CONNECT_TIMEOUT:-5}"
  SSH_SERVER_ALIVE_INTERVAL="${SSH_SERVER_ALIVE_INTERVAL:-30}"
  SSH_SERVER_ALIVE_COUNT_MAX="${SSH_SERVER_ALIVE_COUNT_MAX:-3}"
  SSH_STRICT_HOST_KEY_CHECKING="${SSH_STRICT_HOST_KEY_CHECKING:-accept-new}"
  LOG_DIR="${LOG_DIR:-$BASE_DIR/runtime}"
  PID_FILE="${PID_FILE:-$LOG_DIR/reverse-tunnel.pid}"
  TUNNEL_LOG="${TUNNEL_LOG:-$LOG_DIR/reverse-tunnel.log}"
}

timestamp() {
  date '+%Y-%m-%d %H:%M:%S'
}

log() {
  local line
  line="[$(timestamp)] $1"
  printf '%s\n' "$line" >> "$TUNNEL_LOG"
  if [[ -t 1 ]]; then
    printf '%s\n' "$line"
  fi
}

ensure_runtime() {
  mkdir -p "$LOG_DIR"
  touch "$TUNNEL_LOG"
}

validate_number() {
  [[ "$1" =~ ^[0-9]+$ ]]
}

validate_config() {
  local name value

  for name in REMOTE_SERVER_PORT REMOTE_FORWARD_PORT LOCAL_TARGET_PORT SSH_CONNECT_TIMEOUT SSH_SERVER_ALIVE_INTERVAL SSH_SERVER_ALIVE_COUNT_MAX; do
    value="${!name}"
    if ! validate_number "$value"; then
      printf '配置错误: %s 必须是非负整数，当前值为 %s\n' "$name" "$value" >&2
      exit 1
    fi
  done

  if ! command -v ssh >/dev/null 2>&1; then
    printf '配置错误: 当前系统未找到 ssh 客户端\n' >&2
    exit 1
  fi

  if [[ -z "$REMOTE_SERVER_HOST" || -z "$REMOTE_SERVER_USER" ]]; then
    printf '配置错误: REMOTE_SERVER_HOST 和 REMOTE_SERVER_USER 不能为空\n' >&2
    exit 1
  fi

  if [[ -n "$REMOTE_SERVER_KEY_PATH" && ! -f "$REMOTE_SERVER_KEY_PATH" ]]; then
    printf '配置错误: REMOTE_SERVER_KEY_PATH 指向的文件不存在: %s\n' "$REMOTE_SERVER_KEY_PATH" >&2
    exit 1
  fi
}

get_pid() {
  if [[ -f "$PID_FILE" ]]; then
    tr -d '[:space:]' < "$PID_FILE"
  fi
}

is_pid_running() {
  local pid="$1"
  [[ -n "$pid" ]] && kill -0 "$pid" >/dev/null 2>&1
}

build_ssh_command() {
  local -a ssh_cmd=(
    ssh
    -N
    -T
    -p "$REMOTE_SERVER_PORT"
    -o "BatchMode=yes"
    -o "ExitOnForwardFailure=yes"
    -o "ConnectTimeout=${SSH_CONNECT_TIMEOUT}"
    -o "ServerAliveInterval=${SSH_SERVER_ALIVE_INTERVAL}"
    -o "ServerAliveCountMax=${SSH_SERVER_ALIVE_COUNT_MAX}"
    -o "StrictHostKeyChecking=${SSH_STRICT_HOST_KEY_CHECKING}"
  )

  if [[ -n "$REMOTE_SERVER_KEY_PATH" ]]; then
    ssh_cmd+=(-i "$REMOTE_SERVER_KEY_PATH")
  fi

  ssh_cmd+=(
    -R "${REMOTE_BIND_HOST}:${REMOTE_FORWARD_PORT}:${LOCAL_TARGET_HOST}:${LOCAL_TARGET_PORT}"
    "${REMOTE_SERVER_USER}@${REMOTE_SERVER_HOST}"
  )

  printf '%q ' "${ssh_cmd[@]}"
}

start_tunnel() {
  local pid ssh_command

  pid="$(get_pid)"
  if is_pid_running "$pid"; then
    log "${TUNNEL_NAME} 已在运行中，PID=${pid}"
    return 0
  fi

  rm -f "$PID_FILE"
  ssh_command="$(build_ssh_command)"
  log "正在启动 ${TUNNEL_NAME}，远程端口 ${REMOTE_BIND_HOST}:${REMOTE_FORWARD_PORT} -> 本地 ${LOCAL_TARGET_HOST}:${LOCAL_TARGET_PORT}"

  nohup bash -lc "$ssh_command" >> "$TUNNEL_LOG" 2>&1 &
  pid=$!
  echo "$pid" > "$PID_FILE"
  sleep 1

  if is_pid_running "$pid"; then
    log "${TUNNEL_NAME} 启动成功，PID=${pid}"
    return 0
  fi

  rm -f "$PID_FILE"
  log "${TUNNEL_NAME} 启动失败，请检查 ${TUNNEL_LOG}"
  return 1
}

stop_tunnel() {
  local pid

  pid="$(get_pid)"
  if ! is_pid_running "$pid"; then
    rm -f "$PID_FILE"
    log "${TUNNEL_NAME} 当前未运行"
    return 0
  fi

  log "正在停止 ${TUNNEL_NAME}，PID=${pid}"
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
  log "${TUNNEL_NAME} 已停止"
}

status_tunnel() {
  local pid status_text

  pid="$(get_pid)"
  if is_pid_running "$pid"; then
    status_text="running"
  else
    status_text="stopped"
  fi

  printf '隧道状态: %s' "$status_text"
  if [[ -n "$pid" ]] && is_pid_running "$pid"; then
    printf ' (PID=%s)' "$pid"
  fi
  printf '\n'
  printf '远程映射: %s:%s -> %s:%s\n' "$REMOTE_BIND_HOST" "$REMOTE_FORWARD_PORT" "$LOCAL_TARGET_HOST" "$LOCAL_TARGET_PORT"
  printf '远程服务器: %s@%s:%s\n' "$REMOTE_SERVER_USER" "$REMOTE_SERVER_HOST" "$REMOTE_SERVER_PORT"
  printf '日志文件: %s\n' "$TUNNEL_LOG"
}

usage() {
  cat <<EOF
用法: $0 {start|stop|restart|status}

start   在后台启动反向 SSH 隧道
stop    停止反向 SSH 隧道
restart 重启反向 SSH 隧道
status  查看反向 SSH 隧道状态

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
      start_tunnel
      ;;
    stop)
      stop_tunnel
      ;;
    restart)
      stop_tunnel
      start_tunnel
      ;;
    status)
      status_tunnel
      ;;
    *)
      usage
      exit 1
      ;;
  esac
}

main "$@"
