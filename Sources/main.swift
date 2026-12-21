import AppKit
import SwiftUI
import Foundation
import SystemConfiguration

// MARK: - Palette
private extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xff) / 255,
                  green: Double((hex >> 8) & 0xff) / 255,
                  blue: Double(hex & 0xff) / 255,
                  opacity: opacity)
    }
    static let linkMint = Color(hex: 0x67F5E6)
    static let linkAqua = Color(hex: 0x24B9E6)
    static let linkInk = Color(hex: 0x071426)
    static let linkRose = Color(hex: 0xFF8A8A)
    static let linkAmber = Color(hex: 0xFFC66D)
}

// MARK: - Assets
enum AppAssets {
    static let icon: NSImage? = {
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns") {
            return NSImage(contentsOf: url)
        }
        return NSImage(named: NSImage.applicationIconName)
    }()
}

// MARK: - Views
struct PrimaryButtonStyle: ButtonStyle {
    var tint: Color = .linkMint
    var tintEnd: Color = .linkAqua
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .bold, design: .rounded))
            .foregroundStyle(Color.linkInk.opacity(configuration.isPressed ? 0.7 : 1))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background(
                LinearGradient(colors: [tint, tintEnd],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            )
            .clipShape(Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.35), lineWidth: 0.7))
            .shadow(color: tintEnd.opacity(0.30), radius: 16, y: 7)
            .scaleEffect(configuration.isPressed ? 0.975 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold, design: .rounded))
            .foregroundStyle(Color.white.opacity(configuration.isPressed ? 0.6 : 0.88))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 13)
            .background(Color.white.opacity(configuration.isPressed ? 0.13 : 0.075))
            .clipShape(Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 1))
            .scaleEffect(configuration.isPressed ? 0.975 : 1)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

struct BrandHeader: View {
    var body: some View {
        HStack(spacing: 21) {
            Group {
                if let icon = AppAssets.icon {
                    Image(nsImage: icon).resizable().interpolation(.high)
                } else {
                    Image(systemName: "link.circle.fill").resizable().foregroundStyle(Color.linkMint)
                }
            }
            .frame(width: 102, height: 102)
            .shadow(color: Color.black.opacity(0.38), radius: 16, x: 0, y: 10)

            VStack(alignment: .leading, spacing: 7) {
                Text("Codex Link")
                    .font(.system(size: 35, weight: .heavy, design: .rounded))
                    .foregroundStyle(
                        LinearGradient(colors: [.white, Color(hex: 0xBDF7F2)],
                                       startPoint: .topLeading, endPoint: .bottomTrailing)
                    )
                    .fixedSize()
                Text("桌面连接助手")
                    .font(.system(size: 16, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.white.opacity(0.72))
                HStack(spacing: 6) {
                    Circle().fill(Color.linkMint).frame(width: 6, height: 6)
                    Text("自动识别当前系统代理")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color.linkMint.opacity(0.92))
                }
                .padding(.top, 1)
            }
            Spacer(minLength: 0)
        }
    }
}

struct ProxyCard: View {
    @ObservedObject var model: LauncherModel

    private var indicatorColor: Color {
        switch model.phase {
        case .failure: return .linkRose
        case .cancelled: return .linkAmber
        case .working: return .linkAqua
        case .success: return .linkMint
        }
    }

    private var statusText: String {
        if model.showRestartConfirmation { return "待确认" }
        switch model.phase {
        case .failure: return "需要处理"
        case .cancelled: return "已取消"
        case .working: return "处理中"
        case .success: return "参数就绪"
        }
    }

    var body: some View {
        HStack(spacing: 15) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.linkMint.opacity(0.12))
                    .frame(width: 46, height: 46)
                Image(systemName: "network")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(Color.linkMint)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("当前系统代理")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.52))
                Text(model.proxyLabel)
                    .font(.system(size: 16.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.94))
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
            }
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                Circle()
                    .fill(indicatorColor)
                    .frame(width: 7, height: 7)
                    .shadow(color: indicatorColor.opacity(0.65), radius: 5)
                Text(statusText)
                    .font(.system(size: 12, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.white.opacity(0.64))
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .fill(Color.white.opacity(0.068))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(Color.white.opacity(0.105), lineWidth: 1)
        )
    }
}

struct StatusCard: View {
    @ObservedObject var model: LauncherModel

    private var accent: Color {
        switch model.phase {
        case .success: return Color.linkMint
        case .failure: return Color.linkRose
        case .working: return Color.linkAqua
        case .cancelled: return Color.linkAmber
        }
    }

    private var symbol: String {
        switch model.phase {
        case .success: return "checkmark"
        case .failure: return "exclamationmark"
        case .working: return "bolt.horizontal.fill"
        case .cancelled: return "pause.fill"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            HStack(alignment: .center, spacing: 16) {
                ZStack {
                    Circle().fill(accent.opacity(0.13)).frame(width: 50, height: 50)
                    Circle().stroke(accent.opacity(0.34), lineWidth: 1).frame(width: 50, height: 50)
                    if model.isWorking {
                        ProgressView()
                            .progressViewStyle(.circular)
                            .controlSize(.small)
                            .tint(accent)
                            .scaleEffect(0.95)
                    } else {
                        Image(systemName: symbol)
                            .font(.system(size: 21, weight: .heavy, design: .rounded))
                            .foregroundStyle(accent)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text(model.headline)
                        .font(.system(size: 19, weight: .bold, design: .rounded))
                        .foregroundStyle(Color.white.opacity(0.96))
                    Text(model.detail)
                        .font(.system(size: 13.5, weight: .regular))
                        .lineSpacing(4)
                        .foregroundStyle(Color.white.opacity(0.65))
                        .fixedSize(horizontal: false, vertical: true)
                        .multilineTextAlignment(.leading)
                }
                Spacer(minLength: 0)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.075))
                    Capsule()
                        .fill(LinearGradient(colors: [accent.opacity(0.75), accent],
                                             startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(7, geo.size.width * model.progress))
                        .shadow(color: accent.opacity(0.45), radius: 6)
                }
            }
            .frame(height: 5)
            .animation(.easeInOut(duration: 0.35), value: model.progress)
        }
        .padding(20)
        .frame(maxWidth: .infinity, minHeight: 150, alignment: .topLeading)
        .background(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .fill(Color.white.opacity(0.052))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(accent.opacity(model.phase == .failure ? 0.28 : 0.19), lineWidth: 1)
        )
        .animation(.easeInOut(duration: 0.25), value: model.phase)
    }
}

struct RestartConfirmationCard: View {
    @ObservedObject var model: LauncherModel

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack(spacing: 14) {
                ZStack {
                    Circle().fill(Color.linkAmber.opacity(0.14)).frame(width: 52, height: 52)
                    Circle().stroke(Color.linkAmber.opacity(0.36), lineWidth: 1).frame(width: 52, height: 52)
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 21, weight: .bold))
                        .foregroundStyle(Color.linkAmber)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("要重启 ChatGPT 吗？")
                        .font(.system(size: 21, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    Text("当前会话尚未被打断")
                        .font(.system(size: 12.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(Color.linkAmber.opacity(0.95))
                }
                Spacer(minLength: 0)
            }

            Text(model.confirmationMessage)
                .font(.system(size: 14, weight: .regular))
                .lineSpacing(5)
                .foregroundStyle(Color.white.opacity(0.76))
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 11) {
                Button(action: { model.answerRestartConfirmation(false) }) {
                    HStack(spacing: 7) {
                        Image(systemName: "hand.raised.fill")
                        Text("保留当前会话")
                    }
                }
                .buttonStyle(SecondaryButtonStyle())
                .keyboardShortcut(.cancelAction)

                Button(action: { model.answerRestartConfirmation(true) }) {
                    HStack(spacing: 7) {
                        Image(systemName: "arrow.clockwise")
                        Text("确认重启")
                    }
                }
                .buttonStyle(PrimaryButtonStyle(tint: Color.linkAmber, tintEnd: Color(hex: 0xFF9E69)))
            }
        }
        .padding(24)
        .frame(width: 454)
        .background(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .fill(
                    LinearGradient(colors: [Color(hex: 0x122A3C), Color(hex: 0x0B1C2F)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                )
        )
        .overlay(
            RoundedRectangle(cornerRadius: 26, style: .continuous)
                .stroke(Color.linkAmber.opacity(0.30), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.55), radius: 34, x: 0, y: 18)
    }
}

struct ContentView: View {
    @StateObject private var model = LauncherModel()

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(hex: 0x061225), Color(hex: 0x0A2038), Color(hex: 0x0A3242)],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .ignoresSafeArea()

            Circle()
                .fill(Color(hex: 0x22D3EE).opacity(0.145))
                .frame(width: 350, height: 350)
                .blur(radius: 85)
                .offset(x: -215, y: -220)
            Circle()
                .fill(Color(hex: 0x5B6CFF).opacity(0.095))
                .frame(width: 290, height: 290)
                .blur(radius: 90)
                .offset(x: 225, y: 210)
            RadialGradient(colors: [Color.white.opacity(0.06), .clear],
                           center: .top, startRadius: 10, endRadius: 390)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                BrandHeader()
                Spacer().frame(height: 24)
                ProxyCard(model: model)
                Spacer().frame(height: 15)
                StatusCard(model: model)
                Spacer().frame(height: 21)

                HStack(spacing: 12) {
                    if model.showsWakeRecoveryActions {
                        Button(action: { model.retryShowWindow() }) {
                            HStack(spacing: 8) {
                                if model.manualActionInProgress {
                                    Image(systemName: "ellipsis").font(.system(size: 15, weight: .bold))
                                    Text("正在处理…")
                                } else {
                                    Image(systemName: "arrow.up.forward.app.fill")
                                    Text("重新显示窗口")
                                }
                            }
                        }
                        .buttonStyle(PrimaryButtonStyle(tint: Color.linkMint))
                        .disabled(model.manualActionInProgress || model.isWorking)
                        .opacity((model.manualActionInProgress || model.isWorking) ? 0.72 : 1)

                        Button(action: { model.exitDirectly() }) {
                            HStack(spacing: 7) {
                                Image(systemName: "power")
                                Text("直接退出")
                            }
                        }
                        .buttonStyle(SecondaryButtonStyle())
                        .frame(width: 148)
                        .disabled(model.manualActionInProgress || model.isWorking)
                        .opacity((model.manualActionInProgress || model.isWorking) ? 0.66 : 1)
                    } else {
                        Button(action: {
                            if model.phase == .success && !model.isWorking {
                                model.openChatGPT()
                            } else if !model.isWorking {
                                Task { await model.connect() }
                            }
                        }) {
                            HStack(spacing: 8) {
                                if model.isWorking {
                                    Image(systemName: "ellipsis").font(.system(size: 15, weight: .bold))
                                    Text("正在连接…")
                                } else if model.phase == .success {
                                    Image(systemName: "arrow.up.forward.app.fill")
                                    Text("返回 ChatGPT")
                                } else {
                                    Image(systemName: "arrow.clockwise")
                                    Text("重新连接")
                                }
                            }
                        }
                        .buttonStyle(PrimaryButtonStyle(tint: Color.linkMint))
                        .disabled(model.isWorking)
                        .opacity(model.isWorking ? 0.72 : 1)

                        Button(action: { model.openWeb() }) {
                            HStack(spacing: 7) {
                                Image(systemName: "globe.asia.australia.fill")
                                Text("打开网页版")
                            }
                        }
                        .buttonStyle(SecondaryButtonStyle())
                        .frame(width: 148)
                    }
                }

                Spacer().frame(height: 17)
                HStack(spacing: 6) {
                    Image(systemName: "lock.shield.fill").font(.system(size: 10.5, weight: .semibold))
                    Text("仅在本机启动 ChatGPT · 不保存账号或代理密码")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(Color.white.opacity(0.36))
            }
            .padding(.horizontal, 34)
            .padding(.top, 42)
            .padding(.bottom, 25)

            if model.showRestartConfirmation {
                Color.black.opacity(0.56)
                    .ignoresSafeArea()
                    .transition(.opacity)
                RestartConfirmationCard(model: model)
                    .transition(.scale(scale: 0.94).combined(with: .opacity))
                    .zIndex(10)
            }
        }
        .frame(width: 540, height: 552)
        .preferredColorScheme(.dark)
        .task { await model.connect() }
        .animation(.easeOut(duration: 0.20), value: model.showRestartConfirmation)
    }
}

// MARK: - Application
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

#if !CODEXLINK_TESTS
@main
struct CodexLinkApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup("Codex Link") {
            ContentView()
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(replacing: .newItem) { }
        }
    }
}
#endif
