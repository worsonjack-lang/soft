<p align="center"><img src="Resources/AppIcon.png" width="112" alt="Codex Link 图标"></p>

# Codex Link

**macOS 上的 ChatGPT 桌面连接助手** · Apple Silicon · macOS 13+ · Swift / SwiftUI

切换系统代理后，已经运行的 ChatGPT 可能还在沿用启动时的代理配置。Codex Link 会读取当前系统代理，检查目标接口能否访问，并在启动 ChatGPT 时传入代理环境变量。已有会话需要重启时，由你决定是否继续。

[下载 1.2.2（Apple Silicon）](https://github.com/worsonjack-lang/soft/releases/download/v1.2.2/CodexLink-1.2.2-build5.app.zip) · [所有版本](https://github.com/worsonjack-lang/soft/releases) · [反馈问题](https://github.com/worsonjack-lang/soft/issues)

## 开始使用

1. 确认 Mac 使用 Apple 芯片，已安装兼容的 ChatGPT 桌面版，位置为 `/Applications/ChatGPT.app`。两个应用的系统要求需同时满足。
2. 解压下载的 ZIP，将 **Codex Link.app** 拖入「应用程序」。此版本使用本地 ad hoc 签名，未经 Apple 公证。若系统阻止打开，可先审阅源码并在本机编译。
3. 启用已有的系统代理，打开 Codex Link。连接成功后助手会自动退出。
4. 若提示重启 ChatGPT，请先保存工作。选「保留当前会话」可以取消重启。

## 连接检查与隐私

- 读取系统代理配置，不切换节点，不修改系统代理。需要检查运行中的 ChatGPT 是否使用当前代理时，会在本机比对进程环境。
- 通过代理匿名请求 `chatgpt.com/backend-api/codex/models`。预期的 HTTP 401 仅表示接口可达，登录状态和模型加载结果请在 ChatGPT 中确认。
- 连接失败时，按需检查代理端口，并通过同一代理访问 `www.gstatic.com/generate_204` 辅助判断。对照站点本身不可用也会影响诊断。
- 本项目为独立第三方工具，与 OpenAI 无隶属关系。反馈问题时请隐去账号、代理地址、订阅链接和令牌。

## 从源码构建

在 Apple Silicon Mac 上准备带 Swift 编译器和 macOS SDK 的 Xcode 命令行工具。无需额外下载第三方库。

```bash
git clone https://github.com/worsonjack-lang/soft.git
cd soft
bash Scripts/test.sh
bash Scripts/build.sh
```

生成的应用在 `Build/Products/Codex Link.app`。运行 `bash Scripts/package.sh` 可在 `Dist/` 生成 ZIP 与 SHA-256 校验文件。

## 1.2.2 更新

- 并发读取子进程的标准输出与错误输出，处理超时和输出截断。
- 耗时检查移到后台执行，分别提示代理端口、网络和目标服务问题。
- 重启前复核代理与进程状态，避免配置变化后沿用先前的确认。

本版通过 50 项隔离测试。测试使用模拟的 ChatGPT 进程与网络响应，不会重启真实客户端。
