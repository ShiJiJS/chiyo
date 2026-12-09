# 知予 Windows 开发包

本包支持本地加密资料库，也可以与现有知予 NAS 服务同步。设置中的“本地模式”和“服务器同步”决定当前使用方式；主题、通知、关窗行为及设备操作记录保存在当前 Windows 用户下。

新版业务 CLI 统一为 `cli/chiyo.exe`。正式安装后的稳定路径是 `C:\Software\AgentInfoManage\current\cli\chiyo.exe`；安装器只将这个目录加入当前用户 PATH。旧宿主尚未刷新环境时，使用公开运行描述中的绝对路径。便携解压仍使用解压目录下的完整路径，不自动修改系统环境。

准确版本、源码提交、SDK 和逐文件 SHA256 见 manifest.json。完整解压后使用 app/info_desktop.exe，保留相邻 DLL、data、cli 和 tools 目录。移动时移动整个目录；更新时把新 ZIP 解压到新目录。

## 打开和连接

1. 对照 ZIP 旁的 .sha256 核对归档。
2. 启动 app/info_desktop.exe。新配置可以使用本地资料库；连接 NAS 时填写现有服务的 HTTPS 地址、管理 Token 和证书。程序固定服务器身份；地址、证书或身份不符时先核对原配置。
3. 配置默认位于 %APPDATA%/Chiyo/online，由当前用户 DPAPI 和私有 ACL 保护。已有配置会正常重连；不要把另一台电脑的加密文件当作本机登记。
4. App 运行后发布本机回环入口 `app-endpoint.json`，AI Agent 统一通过同包 `chiyo.exe`（见 [CLI 命令](../cli.md) 与随包 `template/SKILL.md`）申请轻量 `sessionToken` 访问；管理 Token 始终留在 App，不交给 Agent。

已有 NAS 配置继续使用原服务，不会在升级时用空本地库替换服务器资料。启用本地副本和同步时先完成初次同步；双方都有不同资料时保留双方内容，先备份再选择空目标。不要自动导入旧 Windows 测试库，也不要复制其他电脑的数据库密钥。

“本地模式”的申请、提案和使用历史由本机处理；“服务器同步”在本地浏览资料副本，但申请、提案和使用历史仍在 NAS 处理。切换模式不会搬迁待审批事项或旧许可；新聊天使用当前模式，已有聊天保留原服务连接。本地模式退出 App 后，本机服务也会关闭；NAS 服务独立运行。断网可用范围取决于当前模式，服务器审批和同步需要恢复连接。

同步需配套包含本地库同步协议和附件版本模型的服务端，不能只凭旧版支持联网就认定同步可用。当前资料库格式最高为 63，备份内容格式最高为 26；旧程序可能无法打开新库或新备份。升级前保留恢复材料和旧备份，恢复仍使用独立空目标。业务更新等待期间保留当前页面，单次连接检查失败不会立即覆盖界面。

这是 Windows x64 开发包；本轮检查机器为 Windows 11 x64。运行需要兼容的 Microsoft Visual C++ v14 x64 Runtime，包不自动安装系统运行库。相关官方说明见 [Microsoft C++ Runtime](https://learn.microsoft.com/en-us/cpp/windows/latest-supported-vc-redist)。无需安装 Flutter、Dart 或 Python 来运行本包。

## 主要使用方式

- 在信息库管理资料、目录、标签、关联和回收，点击搜索框查找。Agent 修改资料提交提案，由主人在原页面整份核对后保存。
- 访问申请按字段、附件版本和期限批准。普通附件可由 Agent 领取本机受管副本，用完释放；系统打开产生的临时副本按原登记回收。主人自行另存的文件不会因此删除。
- Token、SSH 私钥和 AWS 文件经批准后交给当前电脑的获批程序（通用 `chiyo exec --via env / file / stdin` 与 `chiyo ssh`，已移除固定工具版本号硬锁与二进制 SHA-256 冻结），普通读取不会返回凭据原文。随包可附带常用工具载荷（如 GH / AWS CLI）及许可，SSH 使用系统 OpenSSH；使用时不再受限于固定小版本号。
- 凭据设备执行要求 NAS 支持 Windows 绝对路径。修补候选源码为 a9eccb3c5746e8aaa932debdfa2e1af27e86d90e；本轮当前 NAS 的兼容与运行验收状态以交付记录为准，不能只因服务器声明通用设备能力就假定 Windows 流程已通过。
- 凭据详情的申请和使用记录需要服务器提供对应只读查询接口（4b7bfc55d1a8af57259f3f4f00040c706457b2c2 起提供）。旧服务器会明确提示尚未提供该功能；更新运行版本按当次授权执行，不重建资料或现有连接。
- “备份”独立保存恢复材料，再导出完整加密备份。已有文件不覆盖；恢复只允许空目标，保留历史不恢复旧许可、材料路径或受管副本。恢复前核对目标，NAS 原库不作为验证恢复目标。
- 允许后台且托盘可用时，关窗转入后台；完全退出使用现有菜单或设置入口。退出会关闭本机资料库服务，NAS 及其有效许可继续由服务器管理。
- 再次启动同一安装目录、同一连接配置时唤回原窗口，保留当前页面及编辑弹窗；不同连接配置可以独立运行。
- 断线或操作结果未知时保留原编号，恢复后核对原结果。未知不等于未执行，不能更换编号重做同一次保存、发布、恢复或凭据操作。

## 包内容和检查

app 为完整桌面程序、同版 worker 与原生辅助程序；cli 含统一 `chiyo.exe`、worker 及随包 Skill 模板（`schemaVersion: 3`）。notices 与 provenance 保存第三方许可、依赖锁和来源清单。

diagnostics/bin/info-storage-check.exe 在新临时目录检查 SQLCipher/当前用户 DPAPI、重开和迁移，不打开实际资料库。运行时保留 diagnostics/lib。

归档的 .verified.json 表示打包脚本完成了其声明的解包/CLI/存储检查，不代替实际桌面或宿主事件验收。[ACCEPTANCE.md](ACCEPTANCE.md) 说明连续使用及需要用户在场的检查；实际通过范围、候选 SHA 和限制由对应交付记录给出。

## 本机安装与源码重建

使用 `-PackageOnly` 的开发构建只产包。用户授权安装时，安装器按仓库 windows-delivery.md 的“本机安装与清理”切换安装、更新公开 CLI 登记和当前用户 PATH；不自动启用 hooks 或授予信任。用户原资料、共享 SDK/缓存及运行中的材料不属于构建清理范围。

从干净已提交源码，在已有工具链下运行（示例路径替换为实际位置）：

```powershell
.\scripts\package-windows.ps1 -FlutterBin 'C:\SDK\flutter\bin' -Python 'C:\Tools\python.exe' -OutputDirectory 'C:\Artifacts\chiyo-new' -Offline -PackageOnly
```

输出目录必须为新目录。离线构建需要已缓存的锁定依赖与官方工具归档；去掉 -Offline 只允许补取依赖，不改变版本锁。构建脚本先检查当前主机适用的全部测试和分析，再生成同提交载荷、清单、ZIP 与摘要；平台专用检查按其声明执行，跳过不算通过。
