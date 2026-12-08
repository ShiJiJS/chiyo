---
status: accepted
---
# 桌面 App 唯一枢纽、轻量 `sessionToken` 与简化凭据交付架构

2026-12，用户审阅 Chiyo（知予）SSH 与凭据访问架构后确认：前序实现叠入了过多面向同机恶意 Agent、本机二进制/配置篡改与远端恶意脚本的高防假设，以及在 [ADR0024](0024-online-multidevice-service.md) 中保留的“关闭桌面 App 时 CLI 仍独立直连服务器（NAS）”这一衍生目标。这导致本地 `CHIYO_CONTEXT` 文件权限、`OpenSSH`/`gh`/`aws` 精确版本号硬锁、远端强制灌入 Python 3 代理脚本和全局 `known_hosts` 快照作废机制频繁阻塞正常使用。本决定正式修订并取代 ADR0024 中关于 CLI 独立直连服务端及无 App 运行的约束，同时修订 [ADR0008](0008-local-credential-runtime-injection.md)、[ADR0010](0010-reusable-credential-use-grants.md) 与 [ADR0031](0031-device-credential-delivery-and-reveal.md) 的对应运行边界，跟踪单见 [#148](https://github.com/ShiJiJS/chiyo/issues/148)。

## 1. 安全边界（守住什么 vs 不防什么）

本架构不以防住同机恶意 Agent 或恶意篡改本机配置、系统工具为目标，集中守住三条核心底线：

1. 密码、私钥、Token 原文不进入 Agent 聊天上下文：由本机运行中的桌面 App 后台直接送入目标连接、子进程或原生密码框，并对返回给 Agent 的输出持续执行已知凭据原文脱敏；
2. 每次敏感资料读取或凭据使用均需用户在 App 显式审批，且随时可撤销；
3. 临时凭据文件仅存于受控私有路径，用完或目标进程树退出后必须清理。

## 2. 桌面 App 唯一枢纽与轻量 `sessionToken`

本机运行中的知予桌面 App 作为 `chiyo` CLI 唯一的本机回环入口（`app-endpoint.json`）；不再支持“退出桌面 App 后由 CLI 独立直连同步服务器”，未启动 App 时 CLI 返回明确提示 `app_not_running`（退出码 `3`）。本地模式下，App 直接操作本地加密库并审批；服务器同步模式下，CLI 仍只连接本机 App，由 App 复用已认证的 Owner 互信连接转发至同步服务器，完整保留多端跨设备审批能力，而附件领取、SSH 会话、原生密码框填写与子进程执行继续在发起命令的本机完成。

废弃本地 `CHIYO_CONTEXT` / `context.json` 文件、`--context-out` 参数以及特定宿主适配（如 `info-codex`、`info-codex-hook`），统一以通用 `chiyo` CLI（`schemaVersion: 3`）交付。每次独立聊天通过 `chiyo chat start` 获取轻量 `sessionToken`，并在后续命令通过环境变量 `CHIYO_SESSION_TOKEN` 或 `--session` 传递；`chiyo chat end` 或 App 撤销立即注销该令牌及关联授权。

## 3. 凭据交付能力收束为三大类与原文兜底

淘汰旧版写死精确小版本号的固定工具专用接收器（`ssh_identity`、`gh_token`、`aws_shared_credentials`；仅保留只读历史记录兼容），所有凭据交付统一收束为三类能力：

- **SSH 专用（`chiyo ssh`）**：以本机原生 OpenSSH PTY 状态机与 `sudo -S -p` 单次喂密替代远端 Python 3 代理脚本，对远端零依赖（支持标准 Linux、macOS、OpenWrt、Alpine）；默认保留用户 `~/.ssh/config`（支持 `ProxyJump`、`ProxyCommand` 与 `Host` 别名），私钥登录仅附加轻量 `IdentitiesOnly=yes`；密码登录放开 `keyboard-interactive` 并在本机 `SSH_ASKPASS` 回调施加单次计数与提示语守卫；`known_hosts` 简化为受信任主机公钥清单，增删无关主机不再连坐作废既有 SSH 授权，并支持用户自主开启“同时信任本机连过的 SSH 服务器（只读参考 `~/.ssh/known_hosts`，保持 `StrictHostKeyChecking=yes`）”。
- **通用命令行（`chiyo exec`）**：承接任意本机 CLI 工具（含 `gh`、`aws`、`curl`、`psql`、单次 `ssh -i`），统一通过 `--via file / env / stdin` 交付；取消可执行文件 SHA-256 哈希与修改时间冻结，默认继承常规系统环境变量（自动剥离知予内部变量）并叠加获批凭据变量。
- **图形界面与网页密码框（`chiyo fill`）**：继续沿用 [ADR0033](0033-native-fill-by-control-capability.md) 按控件能力后台直填，不适用于普通黑框终端；CLI 识别常见终端误用与系统权限不足并给出明确改道与排查指引。

当上述自动通道均不可行且目标凭据为字符串类型时，保留独立高门槛审批的 `chiyo credentials reveal` 兜底通道；文件类型凭据（如 SSH 私钥）禁止读取原文。新建与管理托管凭据维持默认 `discoverable = false` 安全边界，并在桌面端提供清晰勾选与未勾选提示。
