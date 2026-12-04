# 聊天、连接与恢复

使用系统中的统一入口 `chiyo`（Windows 为 `chiyo.exe`）。先 `chiyo --help`，再用具体命令 `--help` 查看参数；不要求记住协议 JSON。命令示例里的路径和 ID 都是虚构的，运行时取实际值。

## 通过桌面 App 接入与 `sessionToken`

`chiyo` CLI 只连接本机正在运行的知予（Chiyo）桌面 App（由 App 在私有连接目录发布的本机回环入口 `app-endpoint.json`）；若桌面 App 未启动，CLI 会返回 `app_not_running`（退出码 `3`），提示先启动桌面 App。

- **本地模式**：App 直接由本地资料库服务请求，并在本地 App 内审批。
- **服务器同步模式**：CLI 仍只连接本机 App，App 通过已认证的 Owner 连接将请求转发给同步服务器，从而支持在同一服务器上的任意端（如发起端或另一台电脑的知予 App）完成审批；而凭据填写、程序执行、SSH 会话和普通附件交付仍在发起命令的本机完成。

当需要访问知予且当前聊天还没有 `sessionToken` 时，Agent 自行发起一个初始未授权聊天，无需用户单独确认：

```sh
chiyo chat start --agent "Agent Name" --label "整理资料" --json
```

成功后会返回轻量的 `sessionToken`（以及 `mode`、`approvalLocation`、`libraryId`、`executionDevice`）。将 `sessionToken` 保存在当前调用链的环境变量 `CHIYO_SESSION_TOKEN` 中，或通过 `--session TOKEN` 传入后续命令；不要写入 `CHIYO_CONTEXT` 或普通项目文件，也不要打印到公开文本或提交进日志。

可用 `chiyo connection show --json` 或 `chiyo chat show --json` 核对当前聊天的资料库、模式、审批位置和执行设备，可用 `chiyo doctor --json` 检查本机能力和可执行环境。

断网或切换资料库模式后，如果原会话失效，由 Agent 按需新建未授权聊天（新聊天不继承旧批准）；被拒绝、到期或撤销不是重连理由。

## 提交与结果不确定

每次创建或执行可用 `--operation` 指定稳定编号，省略则软件生成。新业务动作与故障恢复分开：保存返回编号，丢失编号时从本聊天 requests／proposals／operations 列表找回；不按参数相似判断两次调用是不是同一次。

```sh
chiyo requests list --json
chiyo requests show REQUEST_ID --json
chiyo requests wait REQUEST_ID --timeout 60 --json
chiyo operations show OPERATION_ID --json
chiyo operations retry OPERATION_ID --json
```

retry 恢复原事实；未知填写或程序执行不重放。服务尚未找到记录也不证明网络中原提交永远不会到达。对于预检后提交，CLI 固定来源和模板摘要；普通本地记录不保存密码材料。stdin 来源未另存，必要时需要原内容和原编号，不靠摘要重建正文。

JSON 公共外层为 schemaVersion=1、ok、data，失败另有 error.code/message。退出码 0 表示本次命令按约定成功，2 输入错误，3 连接（含 `app_not_running`）／会话／能力不可用，4 执行未获准，5 执行失败，6 等待超时，7 结果未知，8 版本或操作内容冲突。查询读到 denied 或 failed 可以仍为退出码 0；要看业务状态，不把查询成功当作执行成功。普通诊断不输出原始异常、配置或密码。

聊天结束使用 `chiyo chat end --json`。CLI 单条命令退出不代表聊天结束，不因等待一分钟就自动结束已批准任务。
