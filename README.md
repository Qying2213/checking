# Shell 代码监控 + 钉钉告警

这个项目现在带了一个纯 shell 的监控脚本 `monitor.sh`，它可以做几件事：

- 启动你的 Go 程序
- 持续检测进程是否还活着
- 可选检测 HTTP 健康检查接口
- 扫描新增日志里是否出现 `error`、`panic`、`fatal`
- 一旦发现程序挂掉或健康检查连续失败，立刻发钉钉通知
- 一旦新增日志命中关键字，也会发钉钉通知
- 可选自动重启程序，重启成功后再发一条恢复通知

## 1. 配置钉钉机器人

先在钉钉群里添加一个“自定义机器人”，把下面两项记下来：

- webhook 地址
- 加签 secret（如果你开启了加签）

然后复制一份配置文件：

```bash
cp .monitor.env.example .monitor.env
```

把 `.monitor.env` 里的下面几项改成你自己的：

```bash
APP_NAME="你的服务名"
APP_CMD="go run main.go"
APP_WORKDIR="/Users/qinyang/Desktop/checking"
DINGTALK_WEBHOOK="https://oapi.dingtalk.com/robot/send?access_token=你的token"
DINGTALK_SECRET="你的secret"
```

如果你的程序暴露了健康检查接口，比如 `http://127.0.0.1:8080/health`，再补上：

```bash
HEALTHCHECK_URL="http://127.0.0.1:8080/health"
```

如果你想监控日志关键字，默认已经开启，规则是：

```bash
LOG_KEYWORD_ALERT_ENABLED=true
LOG_KEYWORD_PATTERN="error|panic|fatal"
LOG_KEYWORD_CASE_INSENSITIVE=true
```

这表示新增日志里只要出现这些关键字，就会触发钉钉告警。

## 2. 给脚本执行权限

```bash
chmod +x monitor.sh
```

## 3. 先发一条测试通知

```bash
./monitor.sh notify-test
```

如果你能在钉钉里收到“测试通知”，说明 webhook 和 secret 都没问题。

## 4. 启动监控

```bash
./monitor.sh start
```

它会同时做两件事：

- 启动你的程序
- 在后台启动监控循环

如果你的服务已经提前跑起来了，只想“接管监控而不重新启动服务”，用：

```bash
./monitor.sh attach
```

这会避免因为再次执行 `start-all.sh`，把启动阶段的历史问题重新打印一遍。

## 5. 查看状态

```bash
./monitor.sh status
```

你会看到应用进程和监控进程是否正在运行，以及日志路径。

## 6. 停止监控

```bash
./monitor.sh stop
```

这会同时停掉监控脚本和你的程序。

## 常见配置说明

- `CHECK_INTERVAL`
  - 每隔多少秒检查一次程序状态。
- `AUTO_RESTART`
  - 程序进程退出后，是否自动重启。
- `AUTO_RESTART_ON_HEALTHCHECK`
  - 健康检查连续失败达到阈值后，是否自动重启。
- `HEALTHCHECK_FAIL_THRESHOLD`
  - 健康检查连续失败多少次后才告警，避免偶发网络抖动。
- `NOTIFY_COOLDOWN_SECONDS`
  - 相同问题在冷却时间内只发一次，避免钉钉被刷屏。
- `LOG_KEYWORD_PATTERN`
  - 日志关键字规则，支持正则表达式。
- `LOG_KEYWORD_CASE_INSENSITIVE`
  - 是否忽略大小写，开启后 `ERROR` 和 `error` 都会命中。
- `LOG_KEYWORD_MAX_MATCH_LINES`
  - 一条告警里最多展示多少条命中的日志。
- `LOG_NOTIFY_COOLDOWN_SECONDS`
  - 日志关键字告警自己的冷却时间，避免程序疯狂报错时把钉钉刷满。

## 日志位置

- 应用日志: `runtime/app.log`
- 监控日志: `runtime/monitor.log`

## 日志关键字告警说明

脚本只会扫描“新增写入”的应用日志，不会每次都把整份老日志重新扫一遍。

默认监控的是脚本里配置的 `APP_LOG`，也就是 `APP_CMD` 的标准输出和标准错误被重定向到的那个文件。如果你的 `start-all.sh` 只是负责拉起服务，而真正的报错日志写到了别的文件里，你需要把那些日志也统一输出到这里，或者后面再把脚本改成监控指定日志文件。

现在脚本也支持直接监控指定日志目录，例如：

```bash
PROCESS_MONITOR_ENABLED=false
LOG_SCAN_GLOB="/Users/qinyang/Desktop/GraduationProjectQY/logs/dev/*.log"
```

这特别适合 `./start-all.sh` 这种“拉起后台服务后自己退出”的启动器脚本。关闭进程监控后，监控循环会继续扫描这些服务日志，并在命中关键字时发钉钉。

如果你希望更快地收到告警，可以开启实时监听：

```bash
LOG_REALTIME_ENABLED=true
```

开启后，脚本会实时跟随日志文件新增内容，命中关键字就立即发钉钉；关闭时则退回到按 `CHECK_INTERVAL` 轮询扫描。

如果你的项目像 `start-all.sh` 这样是多服务后台启动器，更推荐再加一层端口监控，例如：

```bash
APP_STOP_CMD="./stop-all.sh"
PROCESS_MONITOR_ENABLED=false
PORT_CHECK_ENABLED=true
MONITOR_PORTS="8080 8081 8085 5173"
PORT_CHECK_FAIL_THRESHOLD=2
PORT_CHECK_GRACE_SECONDS=15
AUTO_RESTART_ON_PORT_FAILURE=true
```

这样脚本会持续检查这些关键端口是否还在监听；如果连续失败达到阈值，就先执行 `APP_STOP_CMD`，再重新执行 `APP_CMD`。

## 一个常用示例

如果你后面把 Go 项目编译成二进制文件，也可以直接这样配置：

```bash
APP_CMD="./bin/my-service"
```

如果你是用环境变量启动：

```bash
APP_CMD="PORT=8080 ./bin/my-service"
```

## 建议

生产环境里更推荐你把 `APP_CMD` 改成编译后的二进制，而不是 `go run main.go`，这样启动更快，也更稳定。

## 远程 Docker 监控本地服务

如果你的项目跑在本地电脑上，但你想把监控脚本放到远程服务器上，可以直接用这个仓库里的 Docker 方案。

现在支持两种方式：

- `方案 A: 直连 / Tailscale`
  远程服务器可以直接访问你本地电脑。
- `方案 B: 纯 SSH 反向隧道`
  你本地电脑主动连到远程服务器，远程监控再通过这条隧道回连你本机；这种方式不需要额外安装 `Tailscale`。

### 方案 A: 直连 / Tailscale

适合远程服务器已经能直接访问你本地电脑的场景。

#### 1. 准备 SSH

- 在你本地电脑开启 `Remote Login` / `SSH`
- 在远程服务器生成一把 SSH key，并把公钥加入你本地电脑的 `~/.ssh/authorized_keys`
- 如果你用的是 `Tailscale`，记下你本地电脑的 `Tailscale IP`

#### 2. 准备远程配置

```bash
cp .monitor.remote.env.example .monitor.remote.env
```

重点修改这些值：

```bash
APP_MANAGEMENT_MODE="ssh"
APP_CMD="./start-all.sh"
APP_STOP_CMD="./stop-all.sh"
APP_WORKDIR="/Users/qinyang/Desktop/GraduationProjectQY"

PORT_CHECK_ENABLED=true
PORT_CHECK_MODE="tcp"
PORT_CHECK_HOST="你的本地电脑 Tailscale IP"
MONITOR_PORTS="8080 8081 8085 5173"

LOG_SOURCE_MODE="ssh"
LOG_SCAN_GLOB="/Users/qinyang/Desktop/GraduationProjectQY/logs/dev/*.log"

REMOTE_SSH_HOST="你的本地电脑 Tailscale IP"
REMOTE_SSH_PORT=22
REMOTE_SSH_USER="你的本地电脑用户名"
REMOTE_SSH_KEY_PATH="/app/ssh/monitor_local_mac"
```

如果你不希望远程服务器自动执行 `start-all.sh / stop-all.sh`，可以改成：

```bash
APP_MANAGEMENT_MODE="disabled"
AUTO_RESTART_ON_PORT_FAILURE=false
```

### 方案 B: 纯 SSH 反向隧道

适合你本地电脑没有公网 IP、远程服务器也碰不到你本机端口的场景。

#### 1. 先准备两条 SSH 权限

你需要两条 SSH 关系：

- 本地电脑 -> 远程服务器
  用来建立反向隧道。
- 远程服务器 -> 本地电脑
  用来让 `monitor.sh` 通过隧道回到你本机读取日志、检查端口、执行 `start-all.sh`。

#### 2. 确认远程服务器允许反向端口转发

如果你的监控跑在 Docker 容器里，而且容器走默认 bridge 网络，建议远程服务器的 `sshd_config` 允许：

```text
GatewayPorts clientspecified
```

改完后重启远程服务器 SSH 服务。这样本地电脑建立反向隧道时，远程服务器上的 `2222` 端口才能让容器访问到。

#### 3. 本地电脑启动反向 SSH 隧道

先复制配置：

```bash
cp .reverse-tunnel.env.example .reverse-tunnel.env
chmod +x reverse-ssh-tunnel.sh
```

把 `.reverse-tunnel.env` 改成你自己的值，最关键的是：

```bash
REMOTE_SERVER_HOST="你的远程服务器 IP"
REMOTE_SERVER_USER="你的远程服务器用户名"
REMOTE_SERVER_KEY_PATH="/Users/qinyang/.ssh/id_ed25519"

REMOTE_BIND_HOST="0.0.0.0"
REMOTE_FORWARD_PORT=2222

LOCAL_TARGET_HOST="127.0.0.1"
LOCAL_TARGET_PORT=22
```

然后在你本地电脑执行：

```bash
./reverse-ssh-tunnel.sh start
./reverse-ssh-tunnel.sh status
```

这表示远程服务器上的 `2222` 会被转发回你本地电脑的 `22`。

#### 4. 远程服务器使用“反向隧道版”监控配置

```bash
cp .monitor.reverse-ssh.env.example .monitor.remote.env
```

重点改这些值：

```bash
APP_MANAGEMENT_MODE="ssh"
APP_CMD="./start-all.sh"
APP_STOP_CMD="./stop-all.sh"
APP_WORKDIR="/Users/qinyang/Desktop/GraduationProjectQY"

PORT_CHECK_ENABLED=true
PORT_CHECK_MODE="ssh"
MONITOR_PORTS="8080 8081 8085 5173"

LOG_SOURCE_MODE="ssh"
LOG_SCAN_GLOB="/Users/qinyang/Desktop/GraduationProjectQY/logs/dev/*.log"

REMOTE_SSH_HOST="你的远程服务器 IP"
REMOTE_SSH_PORT=2222
REMOTE_SSH_USER="你的本地电脑用户名"
REMOTE_SSH_KEY_PATH="/app/ssh/monitor_local_mac"
```

这里最容易搞混的一点是：

- `REMOTE_SSH_HOST` 填的是远程服务器自己的 IP
- `REMOTE_SSH_PORT` 填的是反向隧道暴露出来的端口，比如 `2222`
- 这条 SSH 实际上最后会穿过隧道，落到你本地电脑的 SSH 上

#### 5. 放入远程容器要用的 SSH 私钥

在远程服务器当前目录创建 `ssh/`，把“能登录你本地电脑”的私钥放进去：

```bash
mkdir -p ssh
cp /path/to/your/private_key ./ssh/monitor_local_mac
chmod 600 ./ssh/monitor_local_mac
```

#### 6. 启动监控容器

```bash
docker compose -f docker-compose.remote.yml up -d --build
```

#### 7. 查看状态和日志

```bash
docker compose -f docker-compose.remote.yml logs -f
docker exec -it remote-local-service-monitor /app/monitor.sh status
```

### 补充说明

- 现在 `PORT_CHECK_MODE` 支持 `tcp` 和 `ssh`。
- 当你用 `PORT_CHECK_MODE="ssh"` 时，远程监控会通过 SSH 到目标机器上执行端口监听检查，不再要求远程服务器能直接连上 `8080/8081/8085/5173`。
- 当前远程日志模式仍然使用 `SSH + tail -F`，因此你本地电脑上的日志路径必须对 SSH 登录用户可读。
- 远程日志模式目前只支持 `LOG_REALTIME_ENABLED=true`。
