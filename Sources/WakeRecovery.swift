import Foundation

/// Why automatic waking stopped. Every case leaves the foreground helper visible with two
/// explicit actions. User-facing text is deliberately short: StatusCard only has room for
/// three lines beside the manual buttons. No internal layer/PID terminology is shown.
enum WakeRecoveryReason: Equatable, Sendable, CaseIterable {
    case hidden
    case minimizedOrOffscreen
    case noMainWindow
    case userSwitchedAway
    case activationRejected
    case reopenFailed
    case metadataUnavailable
    case verificationChanged

    var headline: String {
        switch self {
        case .hidden: return "ChatGPT 主窗口仍隐藏"
        case .minimizedOrOffscreen: return "未确认 ChatGPT 主窗口已显示"
        case .noMainWindow: return "未找到 ChatGPT 主窗口"
        case .userSwitchedAway: return "已停止自动唤醒"
        case .activationRejected: return "未能请求显示 ChatGPT 窗口"
        case .reopenFailed: return "未能请 ChatGPT 重新显示窗口"
        case .metadataUnavailable: return "无法确认 ChatGPT 主窗口状态"
        case .verificationChanged: return "重新核验未通过，未操作窗口"
        }
    }

    func explanation(snapshot: WindowSnapshot? = nil, failure: RuntimeCheckFailure? = nil) -> String {
        switch self {
        case .hidden:
            return "ChatGPT 仍在后台，主窗口尚未显示。"
        case .minimizedOrOffscreen:
            return "主窗口可能仍最小化或未显示在当前桌面。"
        case .noMainWindow:
            if let snapshot, snapshot.ignoredSmallWindowCount > 0 {
                return "只发现小浮窗，未确认 ChatGPT 主窗口已显示。"
            }
            return "ChatGPT 仍在运行，但主窗口可能已关闭。"
        case .userSwitchedAway:
            return "前台已不是 ChatGPT，已停止自动唤醒。"
        case .activationRejected:
            return "窗口显示请求未被系统接受。"
        case .reopenFailed:
            return "系统未能请 ChatGPT 原窗口重新显示。"
        case .metadataUnavailable:
            return "暂时无法确认 ChatGPT 主窗口是否已显示。"
        case .verificationChanged:
            return "重新核验未通过，未请求显示窗口。"
        }
    }

    /// One short action sentence appended to the phenomenon; the recovery detail as a whole
    /// stays below three lines in the original 540×552 layout (about 48–62 Chinese characters).
    var guidance: String {
        switch self {
        case .verificationChanged:
            return "可点「重新显示窗口」或 Dock 图标重试；直接退出仅关闭本助手。"
        default:
            return "可点 Dock 中的 ChatGPT 图标重试；直接退出仅关闭本助手。"
        }
    }
}
