using System.ComponentModel;
using System.Runtime.CompilerServices;

namespace CodexLink.Core;

/// <summary>
/// UI-independent launch/reuse/restart state machine. Every OS action goes through
/// <see cref="ILauncherDriver"/> and every asynchronous result is revalidated before a
/// subsequent side effect. The same model is exercised by the portable mock-driven tests.
/// </summary>
public sealed class LauncherModel : INotifyPropertyChanged
{
    public event PropertyChangedEventHandler? PropertyChanged;

    private readonly ILauncherDriver _driver;
    private LaunchPhase _phase = LaunchPhase.Working;
    private string _headline = "正在检查启动环境";
    private string _detail = "读取 Windows 当前系统代理…";
    private string _proxyLabel = "检测中…";
    private double _progress = 0.12;
    private bool _isWorking = true;
    private bool _showRestartConfirmation;
    private string _confirmationMessage = "";
    private NetworkDiagnosis _diagnosis = NetworkDiagnosis.NotChecked;
    private WakeRecoveryReason? _wakeRecoveryReason;
    private bool _manualActionInProgress;

    private bool _operationInProgress;
    private TaskCompletionSource<bool>? _confirmation;
    private RestartApproval? _pendingRestart;
    private VerifiedRunning? _verifiedRunning;
    private VerifiedRunning? _recoveryTarget;
    private int _launchAttempts;
    private int _successPresentationGeneration;

    private const int MaxStateIterations = 10;
    private const int MaxLaunchAttempts = 2;
    private const int LaunchWaitMilliseconds = 8000;
    private const int LaunchPollMilliseconds = 200;
    private const int TerminateWaitPolls = 15;
    private const int MaxAutomaticWakeRequests = 2;
    private const int WakeSettleMilliseconds = 700;
    private const int ReusedSuccessDwellMilliseconds = 700;
    private const int NewLaunchSuccessDwellMilliseconds = 1300;

    private sealed record VerifiedRunning(ChatGPTProcess Process, ProxyConfig Proxy);
    private enum FlowDecision { Finished, Recheck }
    private enum LaunchWatchResultKind { Matched, StateChanged, ExitedBeforeReady, TimedOut, EnvironmentMismatch, MultipleProcesses, InspectionFailed }
    private sealed record LaunchWatchResult(LaunchWatchResultKind Kind, ChatGPTProcess? Process = null, RuntimeCheckFailure? Failure = null);

    public LauncherModel(ILauncherDriver? driver = null)
    {
        _driver = driver ?? throw new ArgumentNullException(nameof(driver), "The Windows entry point supplies WindowsLauncherDriver.");
    }

    public LaunchPhase Phase { get => _phase; private set => Set(ref _phase, value); }
    public string Headline { get => _headline; private set => Set(ref _headline, value); }
    public string Detail { get => _detail; private set => Set(ref _detail, value); }
    public string ProxyLabel { get => _proxyLabel; private set => Set(ref _proxyLabel, value); }
    public double Progress { get => _progress; private set => Set(ref _progress, value); }
    public bool IsWorking { get => _isWorking; private set => Set(ref _isWorking, value); }
    public bool ShowRestartConfirmation { get => _showRestartConfirmation; private set => Set(ref _showRestartConfirmation, value); }
    public string ConfirmationMessage { get => _confirmationMessage; private set => Set(ref _confirmationMessage, value); }
    public NetworkDiagnosis Diagnosis { get => _diagnosis; private set => Set(ref _diagnosis, value); }
    public WakeRecoveryReason? RecoveryReasonState { get => _wakeRecoveryReason; private set => Set(ref _wakeRecoveryReason, value); }
    public bool ManualActionInProgress { get => _manualActionInProgress; private set => Set(ref _manualActionInProgress, value); }
    public bool ShowsWakeRecoveryActions => RecoveryReasonState is not null;
    public bool HasVerifiedRunning => _verifiedRunning is not null;

    private bool Set<T>(ref T field, T value, [CallerMemberName] string? property = null)
    {
        if (EqualityComparer<T>.Default.Equals(field, value)) return false;
        field = value;
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(property));
        if (property == nameof(RecoveryReasonState) || property == nameof(ManualActionInProgress))
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(ShowsWakeRecoveryActions)));
        if (property == nameof(Phase) || property == nameof(IsWorking))
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(nameof(ShowsWakeRecoveryActions)));
        return true;
    }

    private Task PauseAsync(int milliseconds) => _driver.PauseAsync(milliseconds);

    private void Fail(string title, string message, NetworkDiagnosis? diagnosis = null)
    {
        _verifiedRunning = null;
        _recoveryTarget = null;
        RecoveryReasonState = null;
        _successPresentationGeneration++;
        Phase = LaunchPhase.Failure;
        Headline = title;
        Detail = message;
        Progress = 1;
        IsWorking = false;
        if (diagnosis is not null) Diagnosis = diagnosis;
    }

    private void FailProcessInspection(RuntimeCheckFailure failure, string operation)
    {
        Fail("无法确认 ChatGPT 运行状态，未执行操作",
            $"{operation}时系统检查失败（{failure.SafeLabel()}）。\n检查失败不等于 ChatGPT 未运行，也不等于代理环境不匹配；为避免误启动或误杀，本次没有启动、退出或激活任何进程。\n请稍后重新连接。",
            NetworkDiagnosis.Indeterminate(failure.SafeLabel()));
    }

    private async Task FailSystemProxyClosedAsync()
    {
        ProxyLabel = "已关闭";
        var running = await _driver.GetRunningProcessesAsync();
        if (!running.Ok)
        {
            Fail("系统代理已关闭，进程状态未确认",
                $"系统代理当前未开启；同时进程检查失败（{running.Failure!.Value.SafeLabel()}）。\n没有启动、退出或激活任何进程，不能断言 ChatGPT 是否仍在运行。\n请先在代理软件中启用“系统代理”，然后再点「重新连接」。",
                NetworkDiagnosis.SystemProxyClosed);
        }
        else if (running.Processes.Count > 0)
        {
            Fail("系统代理已关闭",
                "系统代理已关闭，旧的探测结果已作废。\n没有关闭或重启正在运行的 ChatGPT，当前会话未被中断。\n请重新启用系统代理，然后再点「重新连接」。",
                NetworkDiagnosis.SystemProxyClosed);
        }
        else
        {
            Fail("系统代理已关闭",
                "系统代理已关闭，旧的探测结果已作废，未启动 ChatGPT。\n请先在代理软件中启用“系统代理”，然后再点「重新连接」。\nPAC、SOCKS-only、TUN 或 VPN 模式不能被本助手当作可注入的 HTTP(S) 代理。",
                NetworkDiagnosis.SystemProxyClosed);
        }
    }

    private async Task<bool> AskRestartConfirmationAsync(ProxyConfig proxy, ChatGPTProcess process, ProbeOutcome probe, EnvironmentStatus reason)
    {
        _pendingRestart = new RestartApproval(proxy, process);
        ConfirmationMessage = reason == EnvironmentStatus.Unverifiable
            ? $"检测到 ChatGPT（PID {process.Pid}）已在运行。Windows 版无法在不读取其他进程私有内存的前提下核验它的代理环境。\n新的系统代理 {proxy.Url} 已探测可用；重启会结束当前会话，需要你确认后才会请求正常关闭旧窗口。"
            : $"当前 ChatGPT（PID {process.Pid}）正在使用旧代理，或没有带上代理参数。\n新的系统代理 {proxy.Url} 已探测可用，但重启会结束当前正在运行的会话。";
        Phase = LaunchPhase.Working;
        IsWorking = true;
        Headline = "需要重启 ChatGPT";
        Detail = $"{probe.Detail}。在你确认之前，不会关闭或打断当前会话。";
        Progress = 0.56;
        ShowRestartConfirmation = true;
        _confirmation = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        return await _confirmation.Task;
    }

    public void AnswerRestartConfirmation(bool approved)
    {
        if (!ShowRestartConfirmation) return;
        ShowRestartConfirmation = false;
        var continuation = _confirmation;
        _confirmation = null;
        continuation?.TrySetResult(approved);
    }

    /// <summary>Success-screen action. Explicit user click may reveal the already-verified instance.</summary>
    public void OpenChatGPT()
    {
        if (RecoveryReasonState is not null || _verifiedRunning is null || ManualActionInProgress) return;
        ManualActionInProgress = true;
        _successPresentationGeneration++;
        var target = _verifiedRunning;
        _ = RunManualShowAsync(target);
    }

    public void RetryShowWindow()
    {
        if (RecoveryReasonState is null || _recoveryTarget is null || ManualActionInProgress) return;
        ManualActionInProgress = true;
        _successPresentationGeneration++;
        var target = _recoveryTarget;
        _ = RunManualShowAsync(target);
    }

    private async Task RunManualShowAsync(VerifiedRunning target)
    {
        try { await PerformManualShowAsync(target); }
        catch (Exception ex) { PresentWakeRecovery(WakeRecoveryReason.VerificationChanged, target.Process, target.Proxy, manualMessage: $"操作未完成（{ex.GetType().Name}），未继续自动重试"); }
    }

    /// <summary>Closes only Codex Link; never sends a signal or termination request to ChatGPT.</summary>
    public void ExitDirectly()
    {
        if (RecoveryReasonState is null || ManualActionInProgress) return;
        ManualActionInProgress = true;
        _successPresentationGeneration++;
        IsWorking = true;
        Headline = "正在退出 Codex Link";
        Detail = "仅关闭本助手；不会退出、重启或激活 ChatGPT。";
        _driver.AutoExit();
    }

    public void OpenWeb() => _driver.OpenWeb("https://chatgpt.com/codex");

    private static WakeRecoveryReason? RecoveryReason(WindowVisibilityState state) => state switch
    {
        WindowVisibilityState.VisibleForeground => null,
        WindowVisibilityState.VisibleBackground => WakeRecoveryReason.UserSwitchedAway,
        WindowVisibilityState.Hidden => WakeRecoveryReason.Hidden,
        WindowVisibilityState.MinimizedOrOffscreen => WakeRecoveryReason.MinimizedOrOffscreen,
        WindowVisibilityState.NoWindow => WakeRecoveryReason.NoMainWindow,
        _ => WakeRecoveryReason.VerificationChanged,
    };

    private void PresentWakeRecovery(WakeRecoveryReason reason, ChatGPTProcess process, ProxyConfig proxy, WindowSnapshot? snapshot = null, string? manualMessage = null)
    {
        _verifiedRunning = null;
        _recoveryTarget = new VerifiedRunning(process, proxy);
        RecoveryReasonState = reason;
        _successPresentationGeneration++;
        Phase = LaunchPhase.Failure;
        Progress = 1;
        IsWorking = false;
        ManualActionInProgress = false;
        Headline = reason.Headline();
        var phenomenon = manualMessage ?? reason.Explanation(snapshot);
        var guidance = reason == WakeRecoveryReason.VerificationChanged ? WakeRecoveryText.VerificationGuidance : WakeRecoveryText.Guidance;
        Detail = (phenomenon.EndsWith('。') ? phenomenon : phenomenon + "。") + guidance;
    }

    private async Task FinishWakeSuccessAsync(ChatGPTProcess process, ProxyConfig proxy, bool reused, bool manual, ProbeOutcome? probe)
    {
        Phase = LaunchPhase.Success;
        Progress = 1;
        IsWorking = false;
        _successPresentationGeneration++;
        var presentationGeneration = _successPresentationGeneration;
        _verifiedRunning = new VerifiedRunning(process, proxy);
        _recoveryTarget = null;
        RecoveryReasonState = null;
        if (reused)
        {
            if (probe is not null)
            {
                Diagnosis = probe.Diagnosis;
                Detail = "代理探测通过，主窗口已在前台显示。\n若仍等待加载，请以 ChatGPT 界面为准。";
            }
            else Detail = "已重新核验代理与原窗口，主窗口已在前台显示。";
            Headline = "ChatGPT 已在运行";
        }
        else
        {
            Diagnosis = NetworkDiagnosis.StartedPendingLoad;
            Headline = "已启动，等待模型加载";
            Detail = "已用当前代理启动 ChatGPT，主窗口已在前台显示。\n请以界面出现模型名为加载完成。";
        }
        await PauseAsync(reused ? ReusedSuccessDwellMilliseconds : NewLaunchSuccessDwellMilliseconds);
        if (manual) _driver.AutoExit();
        else if (presentationGeneration == _successPresentationGeneration && !ManualActionInProgress &&
                 RecoveryReasonState is null && Phase == LaunchPhase.Success)
            _driver.AutoExit();
    }

    private async Task<FlowDecision> WakeExistingAsync(ChatGPTProcess process, ProxyConfig proxy, ProbeOutcome probe, bool reused)
    {
        _verifiedRunning = null;
        _recoveryTarget = null;
        RecoveryReasonState = null;
        if (_driver.ReadSystemProxy() != proxy) return FlowDecision.Recheck;
        var beforeResult = await _driver.GetRunningProcessesAsync();
        if (_driver.PeekSystemProxy() != proxy) return FlowDecision.Recheck;
        if (!beforeResult.Ok) { FailProcessInspection(beforeResult.Failure!.Value, "唤醒前复核进程"); return FlowDecision.Finished; }
        if (!beforeResult.Processes.SequenceEqual(new[] { process })) return FlowDecision.Recheck;
        var envBefore = await _driver.CheckProxyEnvironmentAsync(process, proxy);
        if (_driver.PeekSystemProxy() != proxy) return FlowDecision.Recheck;
        if (envBefore.Status == EnvironmentStatus.Failure) { FailProcessInspection(envBefore.Failure!.Value, "唤醒前核对代理环境"); return FlowDecision.Finished; }
        if (envBefore.Status != EnvironmentStatus.Matched) return FlowDecision.Recheck;

        for (var requestNumber = 1; requestNumber <= MaxAutomaticWakeRequests; requestNumber++)
        {
            if (requestNumber > 1)
            {
                if (_driver.ReadSystemProxy() != proxy) return FlowDecision.Recheck;
                var retryProcess = await _driver.GetRunningProcessesAsync();
                if (_driver.PeekSystemProxy() != proxy) return FlowDecision.Recheck;
                if (!retryProcess.Ok) { FailProcessInspection(retryProcess.Failure!.Value, "重新显示前复核进程"); return FlowDecision.Finished; }
                if (!retryProcess.Processes.SequenceEqual(new[] { process })) return FlowDecision.Recheck;
                var retryEnv = await _driver.CheckProxyEnvironmentAsync(process, proxy);
                if (_driver.PeekSystemProxy() != proxy) return FlowDecision.Recheck;
                if (retryEnv.Status == EnvironmentStatus.Failure) { FailProcessInspection(retryEnv.Failure!.Value, "重新显示前核对代理环境"); return FlowDecision.Finished; }
                if (retryEnv.Status != EnvironmentStatus.Matched) return FlowDecision.Recheck;
            }

            Progress = reused ? 0.80 : 0.90;
            _driver.BindExpectedProxy(proxy);
            if (requestNumber == 1)
            {
                Headline = "正在唤醒 ChatGPT";
                Detail = "代理与进程核验通过，正在请求原实例显示窗口…";
                var activation = await _driver.ActivateAsync(process);
                if (_driver.PeekSystemProxy() != proxy) return FlowDecision.Recheck;
                if (activation.Status == ActivationStatus.Unavailable) { FailProcessInspection(activation.Failure!.Value, "激活窗口前复核"); return FlowDecision.Finished; }
            }
            else
            {
                // Windows has no AppleEvent reopen. The second-line request is a distinct,
                // bounded Win32 restore/foreground request; it never starts a new process.
                Headline = "正在请原实例重新显示窗口";
                Detail = "首次请求后仍未见主窗口，正在请原实例重新显示窗口…";
                var reopened = await _driver.RequestReopenAsync(process);
                if (_driver.PeekSystemProxy() != proxy) return FlowDecision.Recheck;
                if (reopened == ReopenOutcome.SkippedUserSwitchedAway) { PresentWakeRecovery(WakeRecoveryReason.UserSwitchedAway, process, proxy); return FlowDecision.Finished; }
                if (reopened is ReopenOutcome.SkippedProxyChanged or ReopenOutcome.SkippedNotRunning) return FlowDecision.Recheck;
                if (reopened == ReopenOutcome.Failed) { PresentWakeRecovery(WakeRecoveryReason.ReopenFailed, process, proxy); return FlowDecision.Finished; }
            }
            await PauseAsync(WakeSettleMilliseconds);

            if (_driver.ReadSystemProxy() != proxy) return FlowDecision.Recheck;
            var afterResult = await _driver.GetRunningProcessesAsync();
            if (_driver.PeekSystemProxy() != proxy) return FlowDecision.Recheck;
            if (!afterResult.Ok) { FailProcessInspection(afterResult.Failure!.Value, "唤醒后复核进程"); return FlowDecision.Finished; }
            if (!afterResult.Processes.SequenceEqual(new[] { process })) return FlowDecision.Recheck;
            var envAfter = await _driver.CheckProxyEnvironmentAsync(process, proxy);
            if (_driver.PeekSystemProxy() != proxy) return FlowDecision.Recheck;
            if (envAfter.Status == EnvironmentStatus.Failure) { FailProcessInspection(envAfter.Failure!.Value, "唤醒后核对代理环境"); return FlowDecision.Finished; }
            if (envAfter.Status != EnvironmentStatus.Matched) return FlowDecision.Recheck;

            var observation = await _driver.ObserveWindowAsync(process);
            if (_driver.PeekSystemProxy() != proxy) return FlowDecision.Recheck;
            if (observation.Status == WindowObserveStatus.NotRunning) return FlowDecision.Recheck;
            if (observation.Status == WindowObserveStatus.Failure) { PresentWakeRecovery(WakeRecoveryReason.MetadataUnavailable, process, proxy); return FlowDecision.Finished; }
            var snapshot = observation.Snapshot!;
            var reason = RecoveryReason(snapshot.Visibility);
            if (reason is not null)
            {
                if (!snapshot.AppIsActive && !snapshot.FrontmostIsCodexLink)
                {
                    PresentWakeRecovery(WakeRecoveryReason.UserSwitchedAway, process, proxy, snapshot);
                    return FlowDecision.Finished;
                }
                if (reason == WakeRecoveryReason.UserSwitchedAway)
                {
                    PresentWakeRecovery(WakeRecoveryReason.UserSwitchedAway, process, proxy, snapshot);
                    return FlowDecision.Finished;
                }
                if (requestNumber >= MaxAutomaticWakeRequests ||
                    reason == WakeRecoveryReason.MinimizedOrOffscreen || reason == WakeRecoveryReason.Hidden)
                {
                    // The Win32 second request is only meaningful after the first request
                    // returned but produced no confirmable main window. Do not spin.
                    PresentWakeRecovery(reason.Value, process, proxy, snapshot);
                    return FlowDecision.Finished;
                }
                continue;
            }
            await FinishWakeSuccessAsync(process, proxy, reused, false, probe);
            return FlowDecision.Finished;
        }
        PresentWakeRecovery(WakeRecoveryReason.ReopenFailed, process, proxy);
        return FlowDecision.Finished;
    }

    private async Task PerformManualShowAsync(VerifiedRunning target)
    {
        var process = target.Process;
        var proxy = target.Proxy;
        void Reject(string message, WakeRecoveryReason reason = WakeRecoveryReason.VerificationChanged)
        {
            PresentWakeRecovery(reason, process, proxy, manualMessage: message);
        }
        if (_driver.ReadSystemProxy() != proxy) { Reject("重新核验未通过：系统代理已关闭或切换"); return; }
        var beforeResult = await _driver.GetRunningProcessesAsync();
        if (_driver.PeekSystemProxy() != proxy) { Reject("重新核验未通过：系统代理已关闭或切换"); return; }
        if (!beforeResult.Ok) { Reject("暂时无法确认原 ChatGPT 进程状态"); return; }
        if (!beforeResult.Processes.SequenceEqual(new[] { process })) { Reject("原 ChatGPT 进程已退出或已变化"); return; }
        var envBefore = await _driver.CheckProxyEnvironmentAsync(process, proxy);
        if (_driver.PeekSystemProxy() != proxy) { Reject("重新核验未通过：系统代理已关闭或切换"); return; }
        if (envBefore.Status == EnvironmentStatus.Failure) { Reject("暂时无法核对原进程的代理环境"); return; }
        if (envBefore.Status != EnvironmentStatus.Matched) { Reject("原进程的代理环境已变化或进程已退出"); return; }

        Phase = LaunchPhase.Working;
        IsWorking = true;
        Progress = 0.90;
        Headline = "正在重新显示 ChatGPT 窗口";
        Detail = "代理与原进程核验通过，正在请求原窗口重新显示…";
        _driver.BindExpectedProxy(proxy);
        var activation = await _driver.ActivateAsync(process);
        if (_driver.PeekSystemProxy() != proxy) { Reject("请求期间系统代理已关闭或切换"); return; }
        if (activation.Status == ActivationStatus.Unavailable) { Reject("暂时无法执行窗口显示请求"); return; }
        await PauseAsync(WakeSettleMilliseconds);

        if (_driver.PeekSystemProxy() != proxy) { Reject("等待期间系统代理已关闭或切换"); return; }
        var afterResult = await _driver.GetRunningProcessesAsync();
        if (_driver.PeekSystemProxy() != proxy) { Reject("等待期间系统代理已关闭或切换"); return; }
        if (!afterResult.Ok) { Reject("暂时无法确认原 ChatGPT 进程状态"); return; }
        if (!afterResult.Processes.SequenceEqual(new[] { process })) { Reject("原 ChatGPT 进程已退出或已变化"); return; }
        var envAfter = await _driver.CheckProxyEnvironmentAsync(process, proxy);
        if (_driver.PeekSystemProxy() != proxy) { Reject("等待期间系统代理已关闭或切换"); return; }
        if (envAfter.Status == EnvironmentStatus.Failure) { Reject("暂时无法核对原进程的代理环境"); return; }
        if (envAfter.Status != EnvironmentStatus.Matched) { Reject("原进程的代理环境已变化或进程已退出"); return; }
        var observation = await _driver.ObserveWindowAsync(process);
        if (_driver.PeekSystemProxy() != proxy) { Reject("核验窗口期间系统代理已关闭或切换"); return; }
        if (observation.Status == WindowObserveStatus.NotRunning) { Reject("核验时原 ChatGPT 进程已退出"); return; }
        if (observation.Status == WindowObserveStatus.Failure) { Reject("暂时无法确认 ChatGPT 主窗口状态", WakeRecoveryReason.MetadataUnavailable); return; }
        var snapshot = observation.Snapshot!;
        var reason = RecoveryReason(snapshot.Visibility);
        if (reason is not null)
        {
            var effective = (!snapshot.AppIsActive && !snapshot.FrontmostIsCodexLink) ? WakeRecoveryReason.UserSwitchedAway : reason.Value;
            var message = effective == WakeRecoveryReason.UserSwitchedAway
                ? "前台已不是 ChatGPT，已停止自动唤醒"
                : snapshot.IgnoredSmallWindowCount > 0 && snapshot.MainWindowCount == 0
                    ? "仍只发现小浮窗，未确认主窗口"
                    : "仍未能确认主窗口已显示在前台";
            Reject(message, effective);
            return;
        }
        await FinishWakeSuccessAsync(process, proxy, reused: true, manual: true, probe: null);
    }

    private async Task<LaunchWatchResult> AwaitLaunchedProcessAsync(ProxyConfig proxy)
    {
        var maxPolls = Math.Max(1, LaunchWaitMilliseconds / LaunchPollMilliseconds + 1);
        var sawProcess = false;
        for (var poll = 0; poll < maxPolls; poll++)
        {
            if (_driver.ReadSystemProxy() != proxy) return new LaunchWatchResult(LaunchWatchResultKind.StateChanged);
            var processResult = await _driver.GetRunningProcessesAsync();
            if (_driver.PeekSystemProxy() != proxy) return new LaunchWatchResult(LaunchWatchResultKind.StateChanged);
            if (!processResult.Ok) return new LaunchWatchResult(LaunchWatchResultKind.InspectionFailed, Failure: processResult.Failure);
            var processes = processResult.Processes;
            if (processes.Count > 1) return new LaunchWatchResult(LaunchWatchResultKind.MultipleProcesses);
            if (processes.Count == 1)
            {
                var process = processes[0]; sawProcess = true;
                var env = await _driver.CheckProxyEnvironmentAsync(process, proxy);
                if (_driver.PeekSystemProxy() != proxy) return new LaunchWatchResult(LaunchWatchResultKind.StateChanged);
                if (env.Status == EnvironmentStatus.Failure) return new LaunchWatchResult(LaunchWatchResultKind.InspectionFailed, Failure: env.Failure);
                if (env.Status == EnvironmentStatus.Matched) return new LaunchWatchResult(LaunchWatchResultKind.Matched, process);
            }
            else if (sawProcess) return new LaunchWatchResult(LaunchWatchResultKind.ExitedBeforeReady);
            if (poll < maxPolls - 1) await PauseAsync(LaunchPollMilliseconds);
        }
        if (_driver.ReadSystemProxy() != proxy) return new LaunchWatchResult(LaunchWatchResultKind.StateChanged);
        var finalResult = await _driver.GetRunningProcessesAsync();
        if (_driver.PeekSystemProxy() != proxy) return new LaunchWatchResult(LaunchWatchResultKind.StateChanged);
        if (!finalResult.Ok) return new LaunchWatchResult(LaunchWatchResultKind.InspectionFailed, Failure: finalResult.Failure);
        if (finalResult.Processes.Count > 1) return new LaunchWatchResult(LaunchWatchResultKind.MultipleProcesses);
        if (finalResult.Processes.Count == 1)
        {
            var env = await _driver.CheckProxyEnvironmentAsync(finalResult.Processes[0], proxy);
            if (_driver.PeekSystemProxy() != proxy) return new LaunchWatchResult(LaunchWatchResultKind.StateChanged);
            if (env.Status == EnvironmentStatus.Failure) return new LaunchWatchResult(LaunchWatchResultKind.InspectionFailed, Failure: env.Failure);
            if (env.Status == EnvironmentStatus.Matched) return new LaunchWatchResult(LaunchWatchResultKind.Matched, finalResult.Processes[0]);
            return new LaunchWatchResult(LaunchWatchResultKind.EnvironmentMismatch);
        }
        return new LaunchWatchResult(sawProcess ? LaunchWatchResultKind.ExitedBeforeReady : LaunchWatchResultKind.TimedOut);
    }

    private async Task<FlowDecision> LaunchAndWakeAsync(ProxyConfig proxy, ProbeOutcome probe)
    {
        _verifiedRunning = null;
        if (_driver.ReadSystemProxy() != proxy) return FlowDecision.Recheck;
        var existingResult = await _driver.GetRunningProcessesAsync();
        if (_driver.PeekSystemProxy() != proxy) return FlowDecision.Recheck;
        if (!existingResult.Ok) { FailProcessInspection(existingResult.Failure!.Value, "启动前确认无现有进程"); return FlowDecision.Finished; }
        if (existingResult.Processes.Count > 0) return FlowDecision.Recheck;
        if (_launchAttempts >= MaxLaunchAttempts)
        {
            Fail("启动未稳定，已停止重试", $"本次连接已尝试启动 {_launchAttempts} 次，ChatGPT 进程未能保持就绪。\n为避免反复拉起进程，已停止自动重试；没有关闭或重启其他正在运行的进程。请稍后再点「重新连接」。");
            return FlowDecision.Finished;
        }
        _launchAttempts++;
        Progress = 0.74;
        Headline = "正在启动 ChatGPT";
        Detail = "代理核验通过，ChatGPT 未运行；正在启动新实例并设置本次进程的代理环境…";
        _driver.BindExpectedProxy(proxy);
        var launch = await _driver.LaunchChatGptAsync(proxy);
        if (_driver.PeekSystemProxy() != proxy) return FlowDecision.Recheck;
        if (!launch.Ok) { Fail("启动 ChatGPT 失败", $"系统返回错误：{launch.Message}"); return FlowDecision.Finished; }
        var watch = await AwaitLaunchedProcessAsync(proxy);
        switch (watch.Kind)
        {
            case LaunchWatchResultKind.Matched:
                return await WakeExistingAsync(watch.Process!, proxy, probe, reused: false);
            case LaunchWatchResultKind.StateChanged:
            case LaunchWatchResultKind.ExitedBeforeReady:
            case LaunchWatchResultKind.EnvironmentMismatch:
                return FlowDecision.Recheck;
            case LaunchWatchResultKind.MultipleProcesses:
                Fail("检测到多个 ChatGPT 主进程", "启动后出现多个符合条件的 ChatGPT 根进程，为避免操作错对象，没有唤醒、关闭或重启任何进程。\n请手动只保留一个 ChatGPT 后重试。");
                return FlowDecision.Finished;
            case LaunchWatchResultKind.TimedOut:
                Fail("启动超时，未唤醒 ChatGPT", $"已等待约 {LaunchWaitMilliseconds / 1000} 秒，仍未检测到符合官方安装路径、PID 与启动时间要求的唯一根进程。\n没有显示成功，也没有切换到旧进程；请稍后重新连接。");
                return FlowDecision.Finished;
            default:
                FailProcessInspection(watch.Failure!.Value, "启动后核对进程");
                return FlowDecision.Finished;
        }
    }

    private async Task<FlowDecision> RestartConfirmedAsync(ChatGPTProcess process, ProxyConfig proxy, ProbeOutcome probe)
    {
        _verifiedRunning = null;
        if (_driver.ReadSystemProxy() != proxy) return FlowDecision.Recheck;
        var beforeResult = await _driver.GetRunningProcessesAsync();
        if (_driver.PeekSystemProxy() != proxy) return FlowDecision.Recheck;
        if (!beforeResult.Ok) { FailProcessInspection(beforeResult.Failure!.Value, "退出前复核进程"); return FlowDecision.Finished; }
        if (!beforeResult.Processes.SequenceEqual(new[] { process })) return FlowDecision.Recheck;

        Progress = 0.64;
        Headline = "正在重启 ChatGPT";
        Detail = "代理与进程身份复核一致，正在请求旧窗口正常退出…";
        _driver.BindExpectedProxy(proxy);
        var termination = await _driver.TerminateAsync(process);
        if (_driver.PeekSystemProxy() != proxy) return FlowDecision.Recheck;
        if (termination.Status == TerminationStatus.NotRunning || termination.Status == TerminationStatus.ProxyChanged) return FlowDecision.Recheck;
        if (termination.Status == TerminationStatus.Failure) { FailProcessInspection(termination.Failure!.Value, "发送正常退出请求前复核"); return FlowDecision.Finished; }

        var exited = false;
        for (var i = 0; i < TerminateWaitPolls; i++)
        {
            await PauseAsync(1000);
            if (_driver.PeekSystemProxy() != proxy) return FlowDecision.Recheck;
            var runningResult = await _driver.GetRunningProcessesAsync();
            if (_driver.PeekSystemProxy() != proxy) return FlowDecision.Recheck;
            if (!runningResult.Ok) { FailProcessInspection(runningResult.Failure!.Value, "等待旧进程退出时检查进程"); return FlowDecision.Finished; }
            if (!runningResult.Processes.Contains(process)) { exited = true; break; }
        }
        if (!exited)
        {
            Fail("ChatGPT 没有按时退出", $"已等待约 {TerminateWaitPolls} 秒。没有再发送强制结束请求；请在 ChatGPT 菜单或系统托盘选择退出，然后再点「重新连接」。");
            return FlowDecision.Finished;
        }
        await PauseAsync(500);
        if (_driver.ReadSystemProxy() != proxy) return FlowDecision.Recheck;
        var nowResult = await _driver.GetRunningProcessesAsync();
        if (_driver.PeekSystemProxy() != proxy) return FlowDecision.Recheck;
        if (!nowResult.Ok) { FailProcessInspection(nowResult.Failure!.Value, "确认旧进程退出后状态"); return FlowDecision.Finished; }
        if (nowResult.Processes.Count != 0) return FlowDecision.Recheck;
        return await LaunchAndWakeAsync(proxy, probe);
    }

    public async Task ConnectAsync()
    {
        if (_operationInProgress || ManualActionInProgress) return;
        _operationInProgress = true;
        try { await ConnectCoreAsync(); }
        catch (Exception ex)
        {
            Fail("操作未完成", $"发生未预期的本地错误（{ex.GetType().Name}）。没有继续重试，也没有再发送退出或启动请求；请重新连接。");
        }
        finally { _operationInProgress = false; }
    }

    private async Task ConnectCoreAsync()
    {
        _verifiedRunning = null;
        _recoveryTarget = null;
        RecoveryReasonState = null;
        ManualActionInProgress = false;
        _launchAttempts = 0;
        IsWorking = true;
        Phase = LaunchPhase.Working;
        Headline = "正在检查启动环境";
        Detail = "读取 Windows 当前系统代理…";
        Progress = 0.12;
        ShowRestartConfirmation = false;
        _pendingRestart = null;
        Diagnosis = NetworkDiagnosis.NotChecked;

        if (!_driver.IsChatGptInstalled())
        {
            ProxyLabel = "未安装";
            Fail("没有找到 ChatGPT", "请确认官方 ChatGPT for Windows 已从 Microsoft Store 安装并至少启动过一次。\n也可用环境变量 CODEXLINK_CHATGPT_EXE 指向官方 ChatGPT.exe 的非默认位置。");
            return;
        }

        RestartApproval? approvedRestart = null;
        var iterations = 0;
        while (iterations < MaxStateIterations)
        {
            iterations++;
            IsWorking = true;
            Phase = LaunchPhase.Working;
            _verifiedRunning = null;
            var proxy = _driver.ReadSystemProxy();
            if (proxy is null)
            {
                approvedRestart = null; _pendingRestart = null;
                await FailSystemProxyClosedAsync();
                return;
            }
            if (approvedRestart is not null && approvedRestart.Proxy != proxy) { approvedRestart = null; _pendingRestart = null; }
            ProxyLabel = proxy.Url;
            await PauseAsync(180);
            if (_driver.ReadSystemProxy() != proxy) { approvedRestart = null; _pendingRestart = null; continue; }

            Progress = 0.30;
            Headline = "正在探测当前代理";
            Detail = $"检查当前系统代理 {proxy.Url} 到 ChatGPT 的 HTTPS 链路…";
            var probe = await _driver.ProbeProxyAsync(proxy);
            var proxyAfterProbe = _driver.ReadSystemProxy();
            if (proxyAfterProbe is null) { approvedRestart = null; _pendingRestart = null; await FailSystemProxyClosedAsync(); return; }
            if (proxyAfterProbe != proxy)
            {
                approvedRestart = null; _pendingRestart = null;
                ProxyLabel = proxyAfterProbe.Url;
                Progress = 0.24;
                Headline = "代理已切换，重新探测";
                Detail = $"系统代理已从 {proxy.Url} 切换为 {proxyAfterProbe.Url}，刚才的探测结果已作废，正在按新代理重新检查…";
                await PauseAsync(180);
                continue;
            }

            var processesResult = await _driver.GetRunningProcessesAsync();
            if (_driver.PeekSystemProxy() != proxy) { approvedRestart = null; _pendingRestart = null; continue; }
            if (!processesResult.Ok) { FailProcessInspection(processesResult.Failure!.Value, "探测后检查 ChatGPT 进程"); return; }
            var processes = processesResult.Processes;
            if (!probe.Ok)
            {
                approvedRestart = null; _pendingRestart = null;
                if (processes.Count == 0) Fail("当前代理暂不可用，ChatGPT 未启动", $"{probe.Detail}。\n请检查代理软件是否已连接、节点是否可用，然后再点「重新连接」。", probe.Diagnosis);
                else Fail("当前代理暂不可用，已保留 ChatGPT", $"{probe.Detail}。\n没有关闭或重启正在运行的 ChatGPT，当前会话未被中断。\n请检查新代理是否就绪，然后再点「重新连接」。", probe.Diagnosis);
                return;
            }

            Progress = 0.50;
            if (processes.Count > 1)
            {
                approvedRestart = null; _pendingRestart = null;
                Fail("检测到多个 ChatGPT 主进程", "识别到多个符合官方安装路径的根进程，无法确定应当操作哪一个。\n为安全起见没有唤醒、关闭或重启任何进程，请手动只保留一个 ChatGPT 后重试。");
                return;
            }
            if (processes.Count == 1)
            {
                var process = processes[0];
                var environment = await _driver.CheckProxyEnvironmentAsync(process, proxy);
                if (_driver.PeekSystemProxy() != proxy) { approvedRestart = null; _pendingRestart = null; continue; }
                if (environment.Status == EnvironmentStatus.Failure) { FailProcessInspection(environment.Failure!.Value, "探测后核对代理环境"); return; }
                if (environment.Status == EnvironmentStatus.Matched)
                {
                    approvedRestart = null; _pendingRestart = null;
                    Progress = 0.66;
                    Headline = "代理探测通过";
                    Detail = $"ChatGPT（PID {process.Pid}）的环境由本助手在本次运行中设置，正在复核并切换到现有窗口…";
                    var decision = await WakeExistingAsync(process, proxy, probe, reused: true);
                    if (decision == FlowDecision.Finished) return;
                    continue;
                }
                if (environment.Status == EnvironmentStatus.NotRunning) { approvedRestart = null; _pendingRestart = null; continue; }
                if (_driver.ReadSystemProxy() != proxy) { approvedRestart = null; _pendingRestart = null; continue; }
                var currentResult = await _driver.GetRunningProcessesAsync();
                if (_driver.PeekSystemProxy() != proxy) { approvedRestart = null; _pendingRestart = null; continue; }
                if (!currentResult.Ok) { FailProcessInspection(currentResult.Failure!.Value, "确认重启确认框绑定对象"); return; }
                if (!currentResult.Processes.SequenceEqual(new[] { process })) { approvedRestart = null; _pendingRestart = null; continue; }
                var snapshotApproval = new RestartApproval(proxy, process);
                if (approvedRestart == snapshotApproval)
                {
                    approvedRestart = null; _pendingRestart = null;
                    var decision = await RestartConfirmedAsync(process, proxy, probe);
                    if (decision == FlowDecision.Finished) return;
                    continue;
                }
                approvedRestart = null;
                var approved = await AskRestartConfirmationAsync(proxy, process, probe, environment.Status);
                if (!approved)
                {
                    approvedRestart = null; _pendingRestart = null; _verifiedRunning = null;
                    Phase = LaunchPhase.Cancelled;
                    IsWorking = false; Progress = 1;
                    Headline = "已取消，ChatGPT 保持不变";
                    Detail = $"没有关闭或重启当前会话。\n新代理 {proxy.Url} 已探测可用，需要时再点「重新连接」。";
                    return;
                }
                approvedRestart = snapshotApproval;
                _pendingRestart = null;
                continue;
            }
            approvedRestart = null; _pendingRestart = null;
            var launchDecision = await LaunchAndWakeAsync(proxy, probe);
            if (launchDecision == FlowDecision.Finished) return;
        }
        Fail("状态持续变化，已停止操作", "操作期间系统代理或 ChatGPT 状态多次变化，已达到安全重试上限。\n没有继续重试，也没有显示成功；当前进程未被额外中断，请稍后重新连接。");
    }
}
