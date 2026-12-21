# Codex Link for Windows 1.2.3（Windows build 1）

Codex Link 是本地 ChatGPT 桌面端连接助手。Windows 版沿用 macOS 1.2.3 的安全目标、深色卡片界面与核心状态机，但系统操作使用独立 Win32 实现，不是把 Mac 二进制改名。

## 直接使用

1. 解压 `CodexLink-1.2.3-windows.1-x64.zip`，无需安装、无需管理员权限；运行 `CodexLink.exe`。
2. 保持官方 **ChatGPT for Windows** 已安装（Microsoft Store / MSIX）并至少启动过一次。Codex Link 会通过已注册 App Paths、常见官方位置和 `Get-AppxPackage` 的只读查询定位 `ChatGPT.exe`。
3. 在代理软件中启用普通 HTTP/HTTPS **系统代理**，然后打开 Codex Link。它只读取当前用户的 Windows Internet Settings 手工代理（`ProxyEnable`、`ProxyServer`），支持单地址或 `http=...;https=...` 格式，优先 HTTPS 映射，其次 HTTP。
4. 若官方 ChatGPT 未运行：检测匿名 HTTPS 链路后，用当前系统代理以最小环境变量启动新实例：`NODE_USE_ENV_PROXY=1`、`HTTPS_PROXY`、`HTTP_PROXY`、`NO_PROXY=localhost,127.0.0.1,::1`。不持久化这些变量，不写注册表环境、不创建服务。
5. 若 ChatGPT 已在运行：Windows 不允许普通程序读取另一进程的私有环境（本版不使用 `ReadProcessMemory`/PEB 等未文档化手段）。因此外部/先前启动的实例显示“需要重启 ChatGPT”确认卡片；在你确认前不结束任何会话。确认后仅发送正常 `WM_CLOSE`，退出成功才重新启动并设置代理。若 ChatGPT 关闭到托盘而未退出，等待15秒后停止，不发送强制结束信号，请从托盘菜单手动退出后重新连接。
6. 成功后显示约1.3秒（新启动）或0.7秒（本助手已知环境实例）即自动退出。帮手的“直接退出”只关闭 Codex Link，不操作 ChatGPT。

**仅支持显式 HTTP/HTTPS 代理。** SOCKS-only、PAC-only 或带 PAC URL、TUN/VPN 全局接管不被当作可注入的 HTTP(S) 代理；系统配置可能被绕过时，本版宁可报告不可用也不猜测。

## 与 macOS 1.2.3/6 对齐的能力

- 同一版本血统与深色 540×552 单窗布局：品牌图标、当前系统代理卡、状态/进度卡、主/副胶囊按钮、可截断进度、确认遮罩与底部隐私提示。
- 同一条匿名探测主路径：`https://chatgpt.com/backend-api/codex/models`，只把**不跟随重定向**的 HTTP 401 当快路径成功；200/204/3xx/403/407/5xx 不冒充成功。
- 分层诊断：主请求失败后才复查代理→TCP未发载荷探测代理端口→再复查代理→经同一代理请求 `gstatic generate_204`，区分代理端口不可达、独立外网失败、仅目标链路异常、代理被关闭/切换。
- 系统代理或 ChatGPT 进程状态在异步探测/环境核对/激活等待期间变化时，旧结果作废并重新检查；最多10轮状态重试。启动最多2次，失败/超时/多实例均不成功退出。
- 进程身份不是只看 PID：Toolhelp 枚举 + `QueryFullProcessImageNameW`官方路径校验 + `GetProcessTimes`创建时间唯一实例。ChatGPT/Codex 的 GPU、renderer、crashpad 等 `ChatGPT.exe` 子进程不算独立主进程；只选父进程不属于官方进程集合的根。
- 窗口判定只用公开 Win32 元数据：`EnumWindows`、PID、矩形宽高、`IsWindowVisible`、`IsIconic`、tool-window 样式、DWM cloaked；**不读取标题、正文、像素，不安装鼠标/键盘钩子、不请求辅助功能/录屏/输入权限**。小窗不计主窗口，保守最小主窗480×320。
- 不盲信激活返回值：只认事后元数据。首次 `ShowWindowAsync` + `SetForegroundWindow`；若无可见主窗且用户未切走，Windows 版第二线仅再发一次限定已验证根 PID/窗口的显示请求（不是 AppleEvent reopen，不启动第二实例）。仍失败停在“重新显示窗口 / 直接退出”人工恢复卡；若前台已切到第三应用立即停止不抢焦点。手动“重新显示窗口”单飞并重新核对代理、PID/启动时间、环境绑定。
- 跨进程环境诚实边界：仅对**本次运行中由 CodexLink 以显式环境变量启动**且 PID+创建时间仍匹配的进程报告 `Matched`。其它运行实例报告 `Unverifiable` 而非谎称匹配；更改代理时须显式确认正常重启。原生 macOS 的 `ps eww` 等价读取在 Windows 版未采用，这是有意的安全取舍。
- 不安装软件/服务、不常驻轮询、不发送遥测、不保存账号或代理密码。只启动官方安装路径；`CODEXLINK_CHATGPT_EXE` 仅供高级用户指向官方 `ChatGPT.exe` 的非默认位置，不用于下载或提供应用。

## 文件与离线自包含

发布文件是 .NET 10 win-x64 自包含单文件 GUI 可执行程序，压缩后仅一个 `CodexLink.exe`；运行不要求预装 .NET，也不需要联网下载依赖。首次运行由 .NET 单文件宿主在本机用户临时目录解压内嵌运行时，这是 .NET 自身行为；程序本身不写配置、不保存环境。最低目标 Windows 10 1809+ / Windows 11 x64。未做原生 ARM64 发布；Windows 11 ARM 可尝试系统内置 x64 仿真但本轮未验证。

## 已知验收边界

- 本机是 macOS arm64，没有 Windows 内核、Wine 或 Windows VM。因此本版已完成：真实跨平台编译发布、PE x64 GUI/图标/版本/清单静态校验、**53项**可在宿主执行的模型/解析器/诊断/回环代理传输回归全通过、Mock驱动的启动/复用/确认重启/正常退出超时/代理切换/窗口恢复行为。**未在真实 Windows 上启动窗口、MSIX ChatGPT、注册表或 Win32 驱动做端到端实机验收。**
- Windows 官方 ChatGPT/Codex 的具体根进程层级、MSIX 路径发现、直接以自定义环境启动是否生效以及关闭到托盘的行为会随 OpenAI 更新变化；这些是本版上线前最需要 Windows 实机确认的项目。若实际差异导致无法启动或未匹配，程序应保守报错/人工恢复，不应用强杀、提权或绕过安全机制来“修好”。
- 二进制**未做 Authenticode 代码签名**（当前工程没有 Windows EV/代码签名证书）；SmartScreen 可能提示未知发布者。未修改系统安全设置。可自行用组织信任的证书重签发布产物。
- 没有修改或替代 macOS 1.2.3/6 工件、签名、历史报告；两者共享设计但运行时二进制分别构建。

## 从源码构建

需要 .NET 10 SDK。Windows 上可安装 SDK 后直接 `dotnet build`；在 macOS/Linux 上可交叉编译（需联网让 SDK 获取 Windows targeting/runtime pack）：

```bash
git clone https://github.com/worsonjack-lang/soft.git
cd soft/Windows
bash test.sh       # 53项可移植回归，不启动真实 ChatGPT、不改代理
bash build.sh      # 测试 + publish 自包含 win-x64 单文件到 Build/win-x64/CodexLink.exe
bash package.sh    # 生成候选 ZIP 与 SHA256；拒绝覆盖既有 Dist 产物
```

若 SDK 不在 `PATH`，脚本会尝试隔离缓存位置，或者设置 `DOTNET=/path/to/dotnet`。测试记录保存在仓库根 `TestRecords/CodexLink-1.2.3-windows.1-build1/`（不提交到 Git）。Windows 开发者可在 PowerShell 使用 `dotnet run --project tests/CodexLink.Tests` 与 `dotnet publish src/CodexLink.Windows -c Release -r win-x64 --self-contained true -p:EnableWindowsTargeting=true`。

源码：`src/CodexLink.Core/`（跨平台模型、诊断、纯策略与可测试状态机），`src/CodexLink.Windows/`（WinForms界面、Win32驱动、HTTP传输、图标、清单），`tests/CodexLink.Tests/`（无第三方测试框架的53项回归，其中6项用真实回环TCP假代理验证托管HTTP传输）。测试和构建只在本地运行，不启动真实 ChatGPT、不修改系统代理；发布前请按“已知验收边界”在真实 Windows 环境验收。
