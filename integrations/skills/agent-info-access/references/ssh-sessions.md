# SSH 持续交互

需要连接远端服务器执行单次或多步命令、保留 `cd`/`export` 环境、处理普通 `y/n` 交互或 `sudo` 提权时，统一使用 `chiyo ssh`。本机后台在本地模式和服务器同步模式下都维护原生 SSH 交互终端（PTY）；CLI 每次退出不关闭连接。资料库只负责申请、审批与审计记录，**目标服务器零依赖（无需 Python 3、无需 Bash、无需 `/proc`）**，标准 Linux、macOS、OpenWrt（`ash`）、Alpine 容器（`sh`）均可直接连通。

## 连接特性与主机信任

- **兼容本机 SSH 配置**：启动系统 OpenSSH 时默认读取用户 `~/.ssh/config`，支持已配好的 `ProxyJump` 跳板机、`ProxyCommand` 与 `Host` 别名。
- **私钥与密码认证**：
  - `--auth publickey` 使用文件类型凭据（无口令私钥），附加轻量 `IdentitiesOnly=yes`，临时私钥用完自动清理；
  - `--auth password` 同时允许 `password` 与 `keyboard-interactive` 单次密码认证；本机代理通过三条守卫拒绝 2FA 验证码、私钥口令、改密提示与第 2 轮重复提问，防止密码误发。
- **受信任主机公钥清单（`known_hosts`）**：始终启用 `StrictHostKeyChecking=yes` 校验服务器主机公钥。可在 App「服务器详情 → 主机身份」或「设置 → 插件 → 服务器 → SSH 主机信任」中粘贴单行公钥、从本机 `~/.ssh/known_hosts` 同步，或开启「同时信任本机连过的 SSH 服务器（参考 `~/.ssh/known_hosts`）」开关。增删无关主机公钥不会作废其他服务器的既有 SSH 授权。

先看 `chiyo ssh --help` 与各子命令 `--help`。以下值均为示例占位，运行时替换为实际目标与凭据 ID：

```sh
chiyo ssh request --host HOST --port 22 --user USER --auth password --credential LOGIN_ID --title "部署指定服务" --summary "连接服务器，完成服务部署和检查。" --validity session --operation login-request-01 --json
chiyo requests wait REQUEST_ID --timeout 60 --json
chiyo ssh open --request REQUEST_ID --operation open-01 --json
chiyo ssh run --session SESSION_ID --operation run-01 --command 'cd /approved/work && export MODE=test' --json
chiyo ssh status --session SESSION_ID --run RUN_ID --json
chiyo ssh output --session SESSION_ID --run RUN_ID --cursor 0 --json
```

私钥登录使用 `--auth publickey` 和文件凭据 ID；不自行领取私钥路径或编写 ASKPASS／Expect。登录和 `sudo` 是不同使用范围，凭据可不同。会话内不限时授权仍随撤销、凭据变更、停用或聊天结束失效。

`run` 返回 `accepted` 只表示接收；以原 `runId` 的实际 `state`、`exitCode` 和业务检查判断结果。`busy` 时不排队。读取真实提示后，Agent 决定是否发送普通确认：

```sh
chiyo ssh input --session SESSION_ID --run RUN_ID --text y --enter --operation input-01 --json
```

`--key enter|tab|eof` 用于单独按键。每次输入绑定原运行和操作编号；响应丢失查原操作及状态，不换编号重发确认。游标返回 `gap` 时说明旧片段已丢弃，不能把缺少输出当作成功。

## `sudo` 提权（`sudo -S -p` 单次喂密）

需要 `sudo` 提权时，先为当前会话申请或复用 `sudo` 密码授权，批准后在 `chiyo ssh run` 通过 `--sudo-request` 指定该授权编号：

```sh
chiyo ssh credential request --session SESSION_ID --credential SUDO_ID --title "为安装步骤认证" --summary "给当前会话的 sudo 命令提供密码。" --operation sudo-request-01 --json
chiyo requests wait SUDO_REQUEST_ID --timeout 60 --json
chiyo ssh run --session SESSION_ID --sudo-request SUDO_REQUEST_ID --command 'sudo systemctl status nginx' --operation run-sudo-01 --json
```

本机后台自动以 `sudo -S -p` 包装命令，仅在检测到本次专属随机提示时单次写入密码，并对全部返回输出做已知密码原文脱敏。若远端 `sudo` 处于免密缓存期未弹出提示，则不发送密码直接执行完成。已有相同目标、版本、用途和有效期的 `sudo` 批准可直接复用。

- **单条提权命令约束**：带 `--sudo-request` 时，后台仅剥离命令最开头的 `sudo` 并在最外层统一包裹 `sudo -S -p`，因此 `--command` **只传单条待提权命令**，不要传入含 `&&`、`||`、`;`、`|` 或重定向的复合命令（例如不要写 `cd /app && sudo systemctl restart nginx` 或 `echo foo | sudo tee /etc/bar`，否则外层 `sudo` 会作用在 `cd`/`echo` 上导致失败或后续 `sudo` 无法喂密）。
- **正确拆法**：同一会话自动保留目录与环境变量，应先用普通 `chiyo ssh run` 执行 `cd /app` 或准备文件，再单独用 `--sudo-request` 执行单条提权命令；确需在一次提权中执行多步语句或重定向时，改用单条 `sudo sh -c '...'` 封装（切勿把密码写入命令）。

## 中断、关闭与失败兜底

```sh
chiyo ssh interrupt --session SESSION_ID --run RUN_ID --json
chiyo ssh close --session SESSION_ID --json
chiyo ssh close --session SESSION_ID --force --json
```

中断发送后查询实际结束状态。普通关闭先拒绝新命令并等待当前运行结束；`--force` 明确断开，未完成结果保留未知。撤销后不再输入或交付凭据，原控制者仍可查询、中断、关闭。

`lost`／`unknown` 不自动重连或补发命令，先用原会话及 `operations show OPERATION_ID` 核对：

- 返回 `receiver_not_ready` 或 `ssh_host_unknown`：提示缺失的目标主机 `<host>:<port>`，引导用户在桌面 App 补录主机公钥或开启「同时信任本机连过的 SSH 服务器」开关；
- 返回 `ssh_host_key_changed`：主机公钥与受信任记录不一致或已撤销，提醒用户先核实主机指纹，勿盲目覆盖；
- 返回 `ssh_login_challenge_repeated` / `ssh_login_challenge_unsupported` 或所有自动通道确实不可行：若凭据为**字符串密码**，主动告知用户原因并询问是否走一次高门槛审批（`chiyo credentials reveal request`）读取密码原文继续处理（**私钥文件不允许读取原文**）。
