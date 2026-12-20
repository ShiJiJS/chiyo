---
name: agent-info-access
description: 使用知予查询目录和动态模板，提交资料新增、修改、删除提案，申请阅读资料或使用托管凭据；用户在 App 审批和管理。
---

# 知予使用说明

App 管理资料和审批，CLI 查询、提案和使用获准内容。模板格式、说明和例子由实际连接的插件提供，不在 Skill 里固定另一套。连接成功不代表获准，保存资料也不授予 AI 读取或使用许可。

## 入口与当前聊天

本包的 `Bundle executable` 是统一入口 `chiyo`（Windows 为 `chiyo.exe`）。使用定位器已经核对的完整路径，先看 `--help`，再看所用子命令的 `--help`。帮助不需要 App、连接或私有配置。普通任务使用参数，复杂批量内容使用 `--input`；机器结果加 `--json`。凭据使用申请先取 `exec/ssh/fill template`，填写简短 title、用途 summary 与独立执行参数，再 `request --input FILE`；模板离线可用，`--out FILE` 只写新文件。

先读[聊天、连接与恢复](references/remote-connection.md)。统一入口 `chiyo`（Windows 为 `chiyo.exe`）只连接本机运行中的知予（Chiyo）桌面 App：未启动 App 时会返回 `app_not_running`；已连接同步服务器的桌面 App 会代为向服务器提交审批与查询，同时由本机完成附件下载、SSH、凭据填写与程序执行。每次独立聊天通过 `chiyo chat start` 向 App 申请轻量 `sessionToken`，并在后续命令中通过环境变量 `CHIYO_SESSION_TOKEN` 或 `--session` 传入；不能用公开聊天 ID 或最近一次聊天找回权限。普通终端和任意通用 AI Agent 均可接入，无需特定宿主适配器或 `CHIYO_CONTEXT` 文件。

| 本次工作 | 先看什么、怎么开始 |
| --- | --- |
| 用户给文件，要求新增或更新资料 | 读[来源整理与文件例子](references/information-file-intake.md)，查 `directories list`、`catalog list`、`credentials list`，再查 `templates list/show/examples` |
| 阅读已保存的普通字段 | 从 `catalog list` 选准确资料与字段，用 `access request`；等待原申请后 `access read` |
| 读取或上传已保存的普通附件 | 读[普通附件](references/information-files.md)，用 `access request` 申请 file 字段，获准后 `files fetch/status/release` |
| SSH 远程连接（持续终端 / 单次命令 / sudo） | 读[SSH 持续交互](references/ssh-sessions.md)，使用 `chiyo ssh`（零远端依赖，支持 `~/.ssh/config`、跳板机与 `sudo -S -p`） |
| 本地命令行工具（`gh` / `aws` / `curl` / `ssh -i` 等） | 读[凭据使用](references/credential-use.md)，使用 `chiyo exec`（`--via env / file / stdin`） |
| 桌面图形界面软件或浏览器密码框 | 读[凭据使用](references/credential-use.md)，先查 `doctor`，使用 `chiyo fill`（黑框终端请改用 `chiyo ssh` / `chiyo exec`） |
| 自动通道均不可行时的兜底（仅字符串凭据） | 向用户说明自动通道受阻原因，询问是否走一次高门槛审批（`chiyo credentials reveal request`）读取密码原文；私钥文件不可读原文 |
| 继续旧版整理任务 | 按下方兼容说明使用原聊天的旧协议；不要换聊天继承批准 |

## 整理和提交

用户给定文件是来源范围，由 Agent 自行判断条目、分类、关联及版本，不让用户逐条指挥。先完整查看目录和已有同类资料；目录可查不代表正文可读。没有合适模板或缺填写例子时，说明需要什么格式并暂缓该项，不自行装插件或拿通用文字凑数。

1. 选择实际动态模板，读取说明和完整例子。名称写真实对象；应用名用软件名，部署位置可区分名称，设备配置单独关联。描述写简短用途，结构字段写准确值，长正文按模板声明的 plain／markdown 格式填写。公开名称和说明不放密码或私人正文。
2. 同一材料的前后修订保存版本，不同用途分别建资料。完整提取后没有独立用途的原件不再附存；确需保管的原件建文件类型资料并关联，复用同一原件，不加“保留原字段”等额外字段。已由其他 Skill 维护的操作流程不重复保存。
3. 按 `templates examples TEMPLATE_ID` 返回的业务例子准备 JSON。新增包含 title、purpose、items，修改使用 update，删除指明 itemId、baseVersion，以及可选 recordKind（`information` 或 `credential`，删除凭据时传 `credentials list` 的 version）和普通资料可选 fieldId；不填写内部 command、聊天证明、Agent 别名或模板摘要。CLI 绑定当前聊天并取得实际模板版本。
4. 用 `proposals check --kind import|update|delete --input FILE --json` 预检，再用同来源和 `--check CHECK_ID` 提交。预检不入库、不创建申请、不上传原件。正文、附件或模板变化后重新预检；相对文件路径以 JSON 所在目录解析，stdin 以当前工作目录解析。已存在的私有值若来源里没有，先正常申请读取，不猜填或靠省略清空。
5. 提案标题说明本次工作，例如“补齐 NAS 应用清单”；purpose 解释变化，不写过程日记。新增／修改的一份提案整体保存，多条也是一次操作，切换条目只是预览。全部必填内容、文件、密码及关联齐全后才一起入库；用户在提案里填密码不再单独审批自己的输入。
6. 保存 proposalId 和 operationId，通过 `proposals show/list` 查原提案。待审批、等待关联、已入库分别报告；只有返回正式资料 ID、版本并核对类型、目录和必要关联后才报告完成。来源有用信息都有去向才算整理完成。

模板定义变动时重新查询当前例子。更新需要准确 itemId、baseVersion 和完整有来源的修改内容，用户看前后变化后批准。缺少已有私有值时先申请读取。修订旧提案及尚未迁移的特殊操作继续使用原聊天的兼容入口，不把重新提交当作修订或故障恢复。

## 密码与凭据录入

从动态模板选择 credential 类型，读材料分支及例子，直接关联实际服务器／应用，账号按模板的账号位置保存，不塞进长描述。来源格式是 JSON 或 Markdown 不代表凭据类型是文件；认证程序真正需要整份文件时才用文件凭据。

- 尚未看到的人设密码由用户在 App 补填；密码管理器生成后设置为登录密码的也这样处理。不要为了录入而先读取它。
- 用户指定来源里已实际看到的密码直接由 Agent 填，并说明原文可能已进入上下文；其他 Token、API Key 也由 Agent 填。可在内存中提取明确字段并通过业务 stdin 提交，不必输出原文；CLI 不承担各软件配置字段的提取协议。
- 整份私钥／会话文件直接给 filePath，不必打开或输出原文，不让用户重新选文件。程序读文件不等于 AI 已看过；只有确实读过才标记已接触。
- 只知道账号或 SSH 用户名不能证明需要密码；认证方式未知时保留未知。确认密码登录但缺当前密码时才走用户补填。旧密码、哈希不能冒充当前可登录密码。

密码原文不放普通字段、公开说明或 CLI 参数。批准录入和批准使用是两件事。

## 查询、等待与结果

`requests list/show/wait` 查询当前已认证聊天的申请；`proposals list/show` 只看提案，`operations list/show/retry` 找原提交或执行。列表有分页时按返回信息继续，不能把第一页当全部。正常读取字段先申请准确 itemId/fieldId，用户批准后 `access read --request ID --item ID --field ID`；只读取最终获准字段，拒绝、到期、撤销或聊天结束即停止。

申请收件、获批、实际执行和登录结果分别判断。等待超时不会取消申请或延长许可。回复丢失先按原操作编号查询／恢复，不能换编号重做未知输入；恢复也不继承其他聊天的批准。修改同一操作内容会冲突。确需新的业务动作，明确使用新编号。

## 会话结束与权限边界

使用 `chiyo chat show` 或 `chiyo connection show` 核对当前聊天、资料库与审批位置；需要结束本次聊天许可时执行 `chiyo chat end`。普通 CLI 退出、子 Agent 完成或切换终端不等于结束根聊天；撤销或聊天结束后立即停止后续使用。服务器普通重启不延长批准或恢复已结束许可；撤销阻止后续使用，不能追回已经披露的内容或撤销外部程序已经做的事。

下面由安装或打包脚本提供本机 `chiyo` 命令；先运行 `chiyo --help` 确认可用路径与帮助。
