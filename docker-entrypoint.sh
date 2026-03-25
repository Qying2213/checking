#!/usr/bin/env bash

set -euo pipefail

cd /app

if [[ ! -f "$ENV_FILE" ]]; then
  echo "提示: 未找到配置文件 $ENV_FILE，改为直接使用容器环境变量启动。" >&2
fi

if [[ "$#" -eq 0 ]]; then
  set -- start
fi

exec /app/monitor.sh "$@"
