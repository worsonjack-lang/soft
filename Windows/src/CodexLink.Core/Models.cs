namespace CodexLink.Core;

/// <summary>Explicit per-user HTTP/HTTPS proxy configuration observed from the OS.</summary>
public sealed record ProxyConfig(string Url, string Host, int Port)
{
    public override string ToString() => Url;
}

public enum LaunchPhase { Working, Success, Failure, Cancelled }

/// <summary>PID plus the OS-reported creation time: identifies one process instance, not a reused PID.</summary>
public sealed record ChatGPTProcess(int Pid, string StartTime);

public sealed record LaunchOutcome(bool Ok, string Message);
public sealed record RestartApproval(ProxyConfig Proxy, ChatGPTProcess Process);

public enum RuntimeCheckFailure
{
    ProcessRegistryUnavailable,
    StartTimeQueryFailed,
    StartTimeQueryTimedOut,
    StartTimeOutputInvalid,
    EnvironmentQueryFailed,
    EnvironmentQueryTimedOut,
    EnvironmentOutputUnreadable,
    SignalDeliveryFailed,
    ActivationUnavailable,
    WindowMetadataUnavailable,
}

public static class RuntimeCheckFailureExtensions
{
    public static string SafeLabel(this RuntimeCheckFailure failure) => failure switch
    {
        RuntimeCheckFailure.ProcessRegistryUnavailable => "系统运行应用列表不可用",
        RuntimeCheckFailure.StartTimeQueryFailed => "无法读取进程启动时间",
        RuntimeCheckFailure.StartTimeQueryTimedOut => "读取进程启动时间超时",
        RuntimeCheckFailure.StartTimeOutputInvalid => "进程启动时间结果无效",
        RuntimeCheckFailure.EnvironmentQueryFailed => "无法读取进程的代理环境状态",
        RuntimeCheckFailure.EnvironmentQueryTimedOut => "读取进程的代理环境状态超时",
        RuntimeCheckFailure.EnvironmentOutputUnreadable => "代理环境状态结果不完整",
        RuntimeCheckFailure.SignalDeliveryFailed => "无法向已核验进程发送正常退出请求",
        RuntimeCheckFailure.ActivationUnavailable => "无法执行窗口显示请求",
        RuntimeCheckFailure.WindowMetadataUnavailable => "无法读取系统窗口公开元数据",
        _ => "系统检查失败",
    };
}

public sealed record ProcessQueryResult(bool Ok, IReadOnlyList<ChatGPTProcess> Processes, RuntimeCheckFailure? Failure)
{
    public static ProcessQueryResult Success(IReadOnlyList<ChatGPTProcess> processes) => new(true, processes, null);
    public static ProcessQueryResult Failed(RuntimeCheckFailure failure) => new(false, Array.Empty<ChatGPTProcess>(), failure);
}

public enum EnvironmentStatus { Matched, Mismatch, NotRunning, Unverifiable, Failure }

public sealed record EnvironmentCheckResult(EnvironmentStatus Status, RuntimeCheckFailure? Failure = null)
{
    public static readonly EnvironmentCheckResult Matched = new(EnvironmentStatus.Matched);
    public static readonly EnvironmentCheckResult Mismatch = new(EnvironmentStatus.Mismatch);
    public static readonly EnvironmentCheckResult NotRunning = new(EnvironmentStatus.NotRunning);
    public static readonly EnvironmentCheckResult Unverifiable = new(EnvironmentStatus.Unverifiable);
    public static EnvironmentCheckResult Failed(RuntimeCheckFailure failure) => new(EnvironmentStatus.Failure, failure);
}

public enum TerminationStatus { Sent, NotRunning, ProxyChanged, Failure }
public sealed record TerminationOutcome(TerminationStatus Status, RuntimeCheckFailure? Failure = null)
{
    public static readonly TerminationOutcome Sent = new(TerminationStatus.Sent);
    public static readonly TerminationOutcome NotRunning = new(TerminationStatus.NotRunning);
    public static readonly TerminationOutcome ProxyChanged = new(TerminationStatus.ProxyChanged);
    public static TerminationOutcome Failed(RuntimeCheckFailure failure) => new(TerminationStatus.Failure, failure);
}

public enum ActivationStatus { Finished, Unavailable }
public sealed record ActivationOutcome(ActivationStatus Status, bool ReportedSuccess, RuntimeCheckFailure? Failure = null)
{
    public static ActivationOutcome Finished(bool reportedSuccess) => new(ActivationStatus.Finished, reportedSuccess);
    public static ActivationOutcome Unavailable(RuntimeCheckFailure failure) => new(ActivationStatus.Unavailable, false, failure);
}

public enum ReopenOutcome { Requested, SkippedAlreadyVisible, SkippedUserSwitchedAway, SkippedProxyChanged, SkippedNotRunning, Failed }

/// <summary>
/// All operating-system effects go through this boundary. No raw environment text or proxy
/// credentials ever cross it; only typed in-memory results do.
/// </summary>
public interface ILauncherDriver
{
    bool IsChatGptInstalled();
    ProxyConfig? ReadSystemProxy();
    ProxyConfig? PeekSystemProxy();
    void BindExpectedProxy(ProxyConfig proxy);
    Task<ProbeOutcome> ProbeProxyAsync(ProxyConfig proxy);
    Task<ProcessQueryResult> GetRunningProcessesAsync();
    Task<EnvironmentCheckResult> CheckProxyEnvironmentAsync(ChatGPTProcess process, ProxyConfig proxy);
    Task<TerminationOutcome> TerminateAsync(ChatGPTProcess process);
    Task<ActivationOutcome> ActivateAsync(ChatGPTProcess process);
    Task<ReopenOutcome> RequestReopenAsync(ChatGPTProcess process);
    Task<WindowObservationResult> ObserveWindowAsync(ChatGPTProcess process);
    Task<LaunchOutcome> LaunchChatGptAsync(ProxyConfig proxy);
    Task PauseAsync(int milliseconds);
    void AutoExit();
    void OpenWeb(string url);
}

// MARK: - Public window metadata classifier (no titles, pixels, accessibility or input hooks)

public sealed record PublicWindowDescriptor(
    int OwnerPid,
    int Width,
    int Height,
    bool IsVisible,
    bool IsMinimized,
    bool IsCloaked,
    bool IsToolWindow);

public sealed record WindowSnapshot(
    bool AppIsHidden,
    bool AppIsActive,
    int MainWindowCount,
    int VisibleMainWindowCount,
    int IgnoredSmallWindowCount,
    bool FrontmostIsCodexLink)
{
    public WindowVisibilityState Visibility
    {
        get
        {
            if (AppIsHidden) return WindowVisibilityState.Hidden;
            if (MainWindowCount == 0) return WindowVisibilityState.NoWindow;
            if (VisibleMainWindowCount > 0) return AppIsActive ? WindowVisibilityState.VisibleForeground : WindowVisibilityState.VisibleBackground;
            return WindowVisibilityState.MinimizedOrOffscreen;
        }
    }

    public static WindowSnapshot Foreground => new(false, true, 1, 1, 0, false);
    public static WindowSnapshot BackgroundVisible => new(false, false, 1, 1, 0, false);
    public static WindowSnapshot Hidden => new(true, false, 1, 0, 0, true);
    public static WindowSnapshot Minimized => new(false, false, 1, 0, 0, true);
    public static WindowSnapshot NoWindow => new(false, true, 0, 0, 0, false);
}

public enum WindowVisibilityState { VisibleForeground, VisibleBackground, Hidden, MinimizedOrOffscreen, NoWindow }

public sealed record WindowObservationResult(WindowObserveStatus Status, WindowSnapshot? Snapshot = null, RuntimeCheckFailure? Failure = null)
{
    public static WindowObservationResult Observed(WindowSnapshot snapshot) => new(WindowObserveStatus.Observed, snapshot);
    public static readonly WindowObservationResult NotRunning = new(WindowObserveStatus.NotRunning);
    public static WindowObservationResult Failed(RuntimeCheckFailure failure) => new(WindowObserveStatus.Failure, null, failure);
}
public enum WindowObserveStatus { Observed, NotRunning, Failure }

public static class WindowMetadataClassifier
{
    // Conservative floor shared with the macOS version. If a user shrinks the main window
    // below this, CodexLink reports "cannot confirm" instead of risking a false success.
    public const int MinimumMainWidth = 480;
    public const int MinimumMainHeight = 320;
}

public static class PublicWindowClassifier
{
    public static WindowSnapshot Snapshot(
        bool targetIsForeground,
        IReadOnlyList<PublicWindowDescriptor> windows,
        int ownerPid,
        int? foregroundPid,
        int selfPid)
    {
        var relevant = windows.Where(w => w.OwnerPid == ownerPid && !w.IsToolWindow).ToList();
        var main = relevant.Where(w => w.Width >= WindowMetadataClassifier.MinimumMainWidth &&
                                        w.Height >= WindowMetadataClassifier.MinimumMainHeight).ToList();
        var ignoredSmall = relevant.Count - main.Count;
        var visible = main.Count(w => w.IsVisible && !w.IsMinimized && !w.IsCloaked);
        // Hidden means a real main candidate exists but Windows reports it neither visible nor
        // minimized/cloaked. No visible main and no window at all is noWindow instead.
        var hidden = main.Count > 0 && main.All(w => !w.IsVisible);
        return new WindowSnapshot(
            AppIsHidden: hidden,
            AppIsActive: targetIsForeground,
            MainWindowCount: main.Count,
            VisibleMainWindowCount: visible,
            IgnoredSmallWindowCount: ignoredSmall,
            FrontmostIsCodexLink: foregroundPid == selfPid);
    }
}

// MARK: - Windows policy helpers kept platform-neutral for deterministic tests

public static class ProxyUrlPolicy
{
    public static ProxyConfig? FromHostPort(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return null;
        var text = raw.Trim();
        if (text.StartsWith("http://", StringComparison.OrdinalIgnoreCase)) text = text[7..];
        if (text.EndsWith('/')) text = text[..^1];
        if (text.Length == 0 || text.Any(char.IsWhiteSpace) || text.Contains('@') || text.Contains('/') || text.Contains('?') || text.Contains('#')) return null;
        string host, portText;
        if (text.StartsWith('['))
        {
            var end = text.IndexOf(']');
            if (end < 2 || end + 1 >= text.Length || text[end + 1] != ':') return null;
            host = text[1..end]; portText = text[(end + 2)..];
            if (!System.Net.IPAddress.TryParse(host, out var ip) || ip.AddressFamily != System.Net.Sockets.AddressFamily.InterNetworkV6) return null;
        }
        else
        {
            var colon = text.LastIndexOf(':');
            if (colon <= 0 || colon != text.IndexOf(':')) return null;
            host = text[..colon]; portText = text[(colon + 1)..];
            if (host.Length == 0 || host.Any(c => c is '[' or ']')) return null;
        }
        if (!int.TryParse(portText, System.Globalization.NumberStyles.None, System.Globalization.CultureInfo.InvariantCulture, out var port) || port is < 1 or > 65535) return null;
        var formatted = host.Contains(':') ? $"[{host}]" : host;
        return new ProxyConfig($"http://{formatted}:{port}", host, port);
    }
}

/// <summary>
/// Windows Internet Settings manual-proxy parser. PAC-only, SOCKS-only and malformed values
/// return null: CodexLink deliberately never guesses an HTTP(S) proxy it cannot use.
/// </summary>
public static class WindowsProxySettings
{
    public static ProxyConfig? Parse(bool proxyEnabled, string? proxyServer)
    {
        if (!proxyEnabled || string.IsNullOrWhiteSpace(proxyServer)) return null;
        var text = proxyServer.Trim();
        if (!text.Contains('=')) return ProxyUrlPolicy.FromHostPort(text);
        string? https = null, http = null;
        foreach (var item in text.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries))
        {
            var pos = item.IndexOf('=');
            if (pos <= 0 || pos == item.Length - 1) continue;
            var scheme = item[..pos].Trim().ToLowerInvariant();
            var endpoint = item[(pos + 1)..].Trim();
            if (scheme == "https") https = endpoint;
            else if (scheme == "http") http = endpoint;
        }
        return ProxyUrlPolicy.FromHostPort(https ?? http);
    }
}

public static class WindowsProcessEnvironment
{
    public const string NoProxyValue = "localhost,127.0.0.1,::1";
    public static IReadOnlyDictionary<string, string> ForProxy(ProxyConfig proxy) => new Dictionary<string, string>
    {
        ["NODE_USE_ENV_PROXY"] = "1",
        ["HTTPS_PROXY"] = proxy.Url,
        ["HTTP_PROXY"] = proxy.Url,
        ["NO_PROXY"] = NoProxyValue,
    };
}

public static class WindowsPathPolicy
{
    private static string Normalize(string path) => path.Replace('/', '\\').TrimEnd('\\');
    public static string? RegisteredOrFallbackExe(string? registered, string programFiles, string localAppData)
    {
        var candidates = new List<string>();
        if (!string.IsNullOrWhiteSpace(registered)) candidates.Add(registered);
        candidates.Add(System.IO.Path.Combine(localAppData, "Programs", "ChatGPT", "ChatGPT.exe"));
        candidates.Add(System.IO.Path.Combine(programFiles, "ChatGPT", "ChatGPT.exe"));
        candidates.Add(System.IO.Path.Combine(localAppData, "ChatGPT", "ChatGPT.exe"));
        return candidates.FirstOrDefault(p => File.Exists(p));
    }

    public static bool IsOfficialChatGptPath(string candidate, string programFiles, string? registeredExe = null, string? explicitOverride = null)
    {
        if (string.IsNullOrWhiteSpace(candidate)) return false;
        var c = Normalize(candidate);
        if (!string.IsNullOrWhiteSpace(registeredExe) && c.Equals(Normalize(registeredExe), StringComparison.OrdinalIgnoreCase)) return true;
        if (!string.IsNullOrWhiteSpace(explicitOverride) && c.Equals(Normalize(explicitOverride), StringComparison.OrdinalIgnoreCase)) return true;
        var windowsApps = Normalize(System.IO.Path.Combine(programFiles, "WindowsApps")) + "\\";
        if (!c.StartsWith(windowsApps, StringComparison.OrdinalIgnoreCase)) return false;
        var remainder = c[windowsApps.Length..];
        var parts = remainder.Split('\\', StringSplitOptions.RemoveEmptyEntries);
        if (parts.Length < 3) return false;
        var package = parts[0];
        var recognized = package.StartsWith("OpenAI.Codex_", StringComparison.OrdinalIgnoreCase) ||
                         package.StartsWith("OpenAI.ChatGPT-Desktop_", StringComparison.OrdinalIgnoreCase) ||
                         package.StartsWith("OpenAI.ChatGPT_", StringComparison.OrdinalIgnoreCase);
        return recognized && parts[^1].Equals("ChatGPT.exe", StringComparison.OrdinalIgnoreCase) && parts.Length >= 3;
    }
}
