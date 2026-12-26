<p align="center"><img src="Resources/AppIcon.png" width="112" alt="Codex Link 图标"></p>

# Codex Link

**ChatGPT 桌面连接助手** · macOS 13+（Apple Silicon）· Windows 10+ x64

切换代理后，正在运行的 ChatGPT 可能仍沿用启动时的配置。Codex Link 会检查当前系统代理和目标接口。如果 ChatGPT 已使用正确的代理，助手会尝试把原窗口带到前台。需要重启时，由你决定是否继续。

[下载 macOS 1.2.3（Apple Silicon）](https://github.com/worsonjack-lang/soft/releases/download/v1.2.3/CodexLink-1.2.3-build6.app.zip) · [下载 Windows 1.2.3（x64 预览版）](https://github.com/worsonjack-lang/soft/releases/download/v1.2.3-windows.1/CodexLink-1.2.3-windows.1-x64.zip) · [Windows 使用说明](Windows/README-WINDOWS.md) · [所有版本](https://github.com/worsonjack-lang/soft/releases) · [反馈问题](https://github.com/worsonjack-lang/soft/issues)

## macOS 开始使用

1. 准备 Apple 芯片 Mac，安装兼容的 ChatGPT 桌面版到 `/Applications/ChatGPT.app`。请同时满足两个应用的系统要求。
2. 解压 ZIP，将 **Codex Link.app** 拖入「应用程序」。此版本使用本地 ad hoc 签名，未经 Apple 公证。若系统阻止打开，可审阅源码并在本机编译。
3. 启用系统代理，打开 Codex Link。检查通过且检测到 ChatGPT 的前台窗口后，助手会自动退出。
4. 若提示重启，请先保存工作。选「保留当前会话」可以取消重启。

## 窗口没有出现时

- **重新显示窗口** 会再次核对进程身份、代理和启动环境，尝试唤醒原实例。若仍无可见主窗口，助手会向该进程请求重开一次。客户端或系统可能拒绝请求。
- **直接退出** 只关闭 Codex Link，ChatGPT 继续运行。也可以点击程序坞中的 ChatGPT 图标，或切到它所在的桌面。
- 判断依据是应用前台状态和系统公开的窗口信息。尺寸小于 480 × 320 点的窗口可能被忽略。助手不能确定具体聊天页是否可见，也不会为恢复窗口而重启 ChatGPT。

## 连接检查与隐私

- 只读取系统代理，不切换节点。比对启动环境时只在本机处理。窗口检测使用进程标识、层级、尺寸、透明度和屏幕显示状态，不读窗口标题、聊天内容或屏幕图像。
- 使用现有代理匿名请求 `chatgpt.com/backend-api/codex/models`。预期的 HTTP 401 仅表示接口可达，登录状态和模型加载结果请在 ChatGPT 中确认。
- 连接失败时，按需检查代理端口，并通过同一代理访问 `www.gstatic.com/generate_204` 辅助判断。对照站点本身不可用也会影响诊断。
- 本项目是独立第三方工具，与 OpenAI 无隶属关系。反馈问题时请隐去账号、代理地址、订阅链接和令牌。

## macOS 从源码构建

在 Apple Silicon Mac 上准备带 Swift 编译器和 macOS SDK 的 Xcode 命令行工具。无需第三方库。

```bash
git clone https://github.com/worsonjack-lang/soft.git
cd soft
bash Scripts/test.sh
bash Scripts/build.sh
```

生成的应用在 `Build/Products/Codex Link.app`。运行 `bash Scripts/package.sh` 可在 `Dist/` 生成 ZIP 与 SHA-256 校验文件。

## macOS 1.2.3 更新

- 增加隐藏窗口恢复和原进程重开请求，排除常见小浮窗。无法确认时保留手动操作入口。
- 用户切换到其他应用时停止自动争取焦点。手动重试会使先前的自动退出计时失效。
- 复用成功后的提示停留约 0.7 秒，新启动约 1.3 秒，不含联网及进程检查时间。

本版通过 71 项隔离测试。仓库里的测试使用模拟的 ChatGPT 进程和网络响应，不会重启真实客户端。

## Windows x64（预览构建）

`Windows/` 是独立于 Swift 工程的原生 WinForms 版，沿用相同的深色卡片界面、匿名连接检查和恢复流程。它是 .NET 10 **win-x64 自包含单文件** `CodexLink.exe`，无需预装 .NET 或管理员权限，不修改 macOS 源码。

1. 准备 Windows 10/11 x64 和官方 ChatGPT for Windows，解压 ZIP 后直接运行 `CodexLink.exe`。
2. 启用手工 HTTP/HTTPS 系统代理，再打开助手。只支持显式手工代理；PAC-only、SOCKS-only 和 TUN 全局接管不注入。
3. Windows 不允许普通程序核验其他进程的私有环境，因此已运行的外部 ChatGPT 会显示“需要重启”确认卡片。确认后只请求正常关闭，不强制结束；关闭到托盘时需手动退出。
4. 详细行为、限制和从源码构建见 [Windows 说明](Windows/README-WINDOWS.md)。

Windows 源码已交叉编译并通过 53 项可移植回归（模型、代理/路径策略、诊断，以及真实回环假代理的 HTTP 传输）；详细的 Windows 驱动仍需真实 Windows 验收。此构建未做 Authenticode 签名，SmartScreen 可能提示未知发布者。

## Codex 云端归档技能

查询云端归档、确认并逐条删除会话。 [技能安装与使用](skills/codex-cloud-archive/README.md)
