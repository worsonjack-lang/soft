namespace CodexLink.Core;

public enum WakeRecoveryReason
{
    Hidden, MinimizedOrOffscreen, NoMainWindow, UserSwitchedAway,
    ActivationRejected, ReopenFailed, MetadataUnavailable, VerificationChanged,
}

public static class WakeRecoveryText
{
    public static string Headline(this WakeRecoveryReason reason) => reason switch
    {
        WakeRecoveryReason.Hidden => "ChatGPT 主窗口仍隐藏",
        WakeRecoveryReason.MinimizedOrOffscreen => "未确认 ChatGPT 主窗口已显示",
        WakeRecoveryReason.NoMainWindow => "未找到 ChatGPT 主窗口",
        WakeRecoveryReason.UserSwitchedAway => "已停止自动唤醒",
        WakeRecoveryReason.ActivationRejected => "未能请求显示 ChatGPT 窗口",
        WakeRecoveryReason.ReopenFailed => "未能请 ChatGPT 重新显示窗口",
        WakeRecoveryReason.MetadataUnavailable => "无法确认 ChatGPT 主窗口状态",
        WakeRecoveryReason.VerificationChanged => "重新核验未通过，未操作窗口",
        _ => "未能确认 ChatGPT 窗口",
    };

    public static string Explanation(this WakeRecoveryReason reason, WindowSnapshot? snapshot = null) => reason switch
    {
        WakeRecoveryReason.Hidden => "ChatGPT 仍在后台，主窗口尚未显示。",
        WakeRecoveryReason.MinimizedOrOffscreen => "主窗口可能仍最小化或未显示在当前桌面。",
        WakeRecoveryReason.NoMainWindow => snapshot is { IgnoredSmallWindowCount: > 0 }
            ? "只发现小浮窗，未确认 ChatGPT 主窗口已显示。"
            : "ChatGPT 仍在运行，但主窗口可能已关闭。",
        WakeRecoveryReason.UserSwitchedAway => "前台已不是 ChatGPT，已停止自动唤醒。",
        WakeRecoveryReason.ActivationRejected => "窗口显示请求未被系统接受。",
        WakeRecoveryReason.ReopenFailed => "系统未能请 ChatGPT 原窗口重新显示。",
        WakeRecoveryReason.MetadataUnavailable => "暂时无法确认 ChatGPT 主窗口是否已显示。",
        WakeRecoveryReason.VerificationChanged => "重新核验未通过，未请求显示窗口。",
        _ => "暂时无法确认 ChatGPT 窗口。",
    };

    // Windows has no Dock; guide the user to the taskbar instead.
    public const string Guidance = "可点任务栏中的 ChatGPT 图标重试；直接退出仅关闭本助手。";
    public const string VerificationGuidance = "可点「重新显示窗口」或任务栏图标重试；直接退出仅关闭本助手。";
}
