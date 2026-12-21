using System.Text.Json;
using CodexLink.Core;
using CodexLink.Windows;
using System.Net;
using System.Net.Sockets;
using System.Text;

namespace CodexLink.Tests;

internal static class Program
{
    private static readonly List<object> Results = new();
    private static int _passed;
    private static int _failed;
    private static readonly string RunId = "1.2.3-windows.1-test-build1";

    private static async Task<int> Main(string[] args)
    {
        await Run("Proxy.PlainHostPort", () => Check(WindowsProxySettings.Parse(true, "127.0.0.1:7890") == new ProxyConfig("http://127.0.0.1:7890", "127.0.0.1", 7890)));
        await Run("Proxy.DisabledOrBlankIsClosed", () =>
        {
            Check(WindowsProxySettings.Parse(false, "127.0.0.1:7890") is null);
            Check(WindowsProxySettings.Parse(true, " ") is null);
            Check(WindowsProxySettings.Parse(true, null) is null);
        });
        await Run("Proxy.PerSchemePrefersHttpsThenHttp", () =>
        {
            Check(WindowsProxySettings.Parse(true, "http=10.0.0.2:8080;https=10.0.0.1:8443;socks=10.0.0.3:1080") == new ProxyConfig("http://10.0.0.1:8443", "10.0.0.1", 8443));
            Check(WindowsProxySettings.Parse(true, "http=127.0.0.1:7890;socks=127.0.0.1:1080") == new ProxyConfig("http://127.0.0.1:7890", "127.0.0.1", 7890));
            Check(WindowsProxySettings.Parse(true, "socks=127.0.0.1:1080") is null);
        });
        await Run("Proxy.RejectCredentialsOrMalformed", () =>
        {
            Check(WindowsProxySettings.Parse(true, "user:pass@127.0.0.1:7890") is null);
            Check(WindowsProxySettings.Parse(true, "127.0.0.1") is null);
            Check(WindowsProxySettings.Parse(true, "127.0.0.1:0") is null);
            Check(WindowsProxySettings.Parse(true, "127.0.0.1:65536") is null);
            Check(WindowsProxySettings.Parse(true, "http://127.0.0.1:7890") == new ProxyConfig("http://127.0.0.1:7890", "127.0.0.1", 7890));
        });
        await Run("Proxy.IPv6BracketsCanonical", () => Check(WindowsProxySettings.Parse(true, "[::1]:7890") == new ProxyConfig("http://[::1]:7890", "::1", 7890)));
        await Run("Environment.ExactMinimalProxyKeys", () =>
        {
            var env = WindowsProcessEnvironment.ForProxy(new ProxyConfig("http://127.0.0.1:7890", "127.0.0.1", 7890));
            Check(env.Count == 4);
            Check(env["NODE_USE_ENV_PROXY"] == "1");
            Check(env["HTTPS_PROXY"] == "http://127.0.0.1:7890");
            Check(env["HTTP_PROXY"] == "http://127.0.0.1:7890");
            Check(env["NO_PROXY"] == "localhost,127.0.0.1,::1");
        });
        await Run("WindowsPath.OfficialPackageShapesOnly", () =>
        {
            const string pf = @"C:\Program Files";
            Check(WindowsPathPolicy.IsOfficialChatGptPath(@"C:\Program Files\WindowsApps\OpenAI.Codex_26.820.9563.0_x64__2p2nqsd0c76g0\app\ChatGPT.exe", pf));
            Check(WindowsPathPolicy.IsOfficialChatGptPath(@"C:\Program Files\WindowsApps\OpenAI.ChatGPT-Desktop_26.1.0.0_x64__2p2nqsd0c76g0\app\ChatGPT.exe", pf));
            Check(!WindowsPathPolicy.IsOfficialChatGptPath(@"C:\Users\me\Downloads\ChatGPT.exe", pf));
            Check(!WindowsPathPolicy.IsOfficialChatGptPath(@"C:\Program Files\WindowsApps\Evil.Codex_1\app\ChatGPT.exe", pf));
            Check(!WindowsPathPolicy.IsOfficialChatGptPath(@"C:\Program Files\WindowsApps\OpenAI.Codex_1\app\other.exe", pf));
            Check(WindowsPathPolicy.IsOfficialChatGptPath(@"D:\Apps\Official\ChatGPT.exe", pf, explicitOverride: @"D:\Apps\Official\ChatGPT.exe"));
        });

        await Run("Window.FullSizeVisibleIsForeground", () =>
        {
            var s = PublicWindowClassifier.Snapshot(true, new[] { W(10, 1470, 862) }, 10, 10, 99);
            Check(s.Visibility == WindowVisibilityState.VisibleForeground && s.MainWindowCount == 1 && s.VisibleMainWindowCount == 1);
        });
        await Run("Window.SmallFloatingWindowsNeverSuccess", () =>
        {
            var s = PublicWindowClassifier.Snapshot(true, new[] { W(10, 332, 261), W(10, 332, 261) }, 10, 10, 99);
            Check(s.Visibility == WindowVisibilityState.NoWindow && s.MainWindowCount == 0 && s.IgnoredSmallWindowCount == 2);
        });
        await Run("Window.HiddenMinimizedCloakedClassification", () =>
        {
            var hidden = PublicWindowClassifier.Snapshot(false, new[] { W(10, 900, 700, visible: false) }, 10, 99, 99);
            Check(hidden.Visibility == WindowVisibilityState.Hidden && hidden.AppIsHidden && hidden.FrontmostIsCodexLink);
            var min = PublicWindowClassifier.Snapshot(false, new[] { W(10, 900, 700, minimized: true) }, 10, 99, 99);
            Check(min.Visibility == WindowVisibilityState.MinimizedOrOffscreen && !min.AppIsHidden);
            var cloak = PublicWindowClassifier.Snapshot(false, new[] { W(10, 900, 700, cloaked: true) }, 10, 99, 99);
            Check(cloak.Visibility == WindowVisibilityState.MinimizedOrOffscreen);
        });
        await Run("Window.OtherPidToolWindowAndBackground", () =>
        {
            var s = PublicWindowClassifier.Snapshot(false, new[] { W(11, 900, 700), W(10, 900, 700, tool: true), W(10, 900, 700) }, 10, 99, 99);
            Check(s.Visibility == WindowVisibilityState.VisibleBackground && s.MainWindowCount == 1 && s.AppIsActive == false && s.FrontmostIsCodexLink);
            var third = PublicWindowClassifier.Snapshot(true, new[] { W(10, 900, 700) }, 10, 55, 99);
            Check(third.Visibility == WindowVisibilityState.VisibleForeground && !third.FrontmostIsCodexLink);
        });
        await Run("Recovery.WindowsNeutralTaskbarTextNoDockOrCommandQ", () =>
        {
            foreach (var r in Enum.GetValues<WakeRecoveryReason>())
            {
                var combined = r.Headline() + r.Explanation() + WakeRecoveryText.Guidance;
                Check(combined.Length <= 100 && !combined.Contains("Dock") && !combined.Contains("⌘Q"));
            }
        });

        await RunNetworkTests();
        await RunLoopbackTransportTests();
        await RunModelTests();

        var finished = DateTimeOffset.Now;
        var report = new { run = RunId, finished_at = finished.ToString("o"), passed = _passed, failed = _failed, tests = Results };
        var jsonIndex = Array.IndexOf(args, "--json");
        if (jsonIndex >= 0 && jsonIndex + 1 < args.Length)
        {
            var path = args[jsonIndex + 1];
            Directory.CreateDirectory(Path.GetDirectoryName(Path.GetFullPath(path))!);
            await File.WriteAllTextAsync(path, JsonSerializer.Serialize(report, new JsonSerializerOptions { WriteIndented = true }) + "\n");
        }
        Console.WriteLine($"SUMMARY {RunId}: {_passed} passed, {_failed} failed");
        return _failed == 0 ? 0 : 1;
    }

    private static PublicWindowDescriptor W(int pid, int w, int h, bool visible = true, bool minimized = false, bool cloaked = false, bool tool = false) => new(pid, w, h, visible, minimized, cloaked, tool);
    private static readonly ProxyConfig P1 = new("http://127.0.0.1:7891", "127.0.0.1", 7891);
    private static readonly ProxyConfig P2 = new("http://127.0.0.1:7892", "127.0.0.1", 7892);
    private static readonly ChatGPTProcess Old = new(4321, "01DB000000000001");
    private static readonly ChatGPTProcess Fresh = new(4322, "01DB000000000002");
    private static readonly WindowSnapshot Foreground = new(false, true, 1, 1, 0, false);
    private static ProbeOutcome OkProbe() => new(true, "HTTP 401，原匿名接口可达", NetworkDiagnosis.Reachable());
    private static ProbeOutcome BadProbe() => new(false, "连接或 TLS 握手超时；代理端口和独立外网检查正常，问题在目标链路或服务", NetworkDiagnosis.TargetPathUnavailable("连接或 TLS 握手超时"));
    private static ProcessQueryResult Running(params ChatGPTProcess[] p) => ProcessQueryResult.Success(p);

    private static async Task RunNetworkTests()
    {
        await Run("Network.401FastPathNoExtraTraffic", async () =>
        {
            var t = new ScriptTransport { Primary = HttpProbeResult.Http(401) };
            var d = new LayeredNetworkDiagnostics(t);
            var r = await d.ProbeAsync(P1, () => P1);
            Check(r.Ok && r.Diagnosis.Kind == NetworkDiagnosisKind.Reachable && r.Detail.Contains("401"));
            Check(t.Requests.Count == 1 && t.PortChecks == 0);
        });
        await Run("Network.AbnormalStatusesNeverSuccess", async () =>
        {
            foreach (var status in new[] { 200, 204, 301, 302, 403, 407, 500 })
            {
                var t = new ScriptTransport { Primary = HttpProbeResult.Http(status) };
                var r = await new LayeredNetworkDiagnostics(t).ProbeAsync(P1, () => P1);
                Check(!r.Ok);
                if (status == 407) Check(r.Diagnosis.Kind == NetworkDiagnosisKind.ProxyAuthenticationRequired);
                else Check(r.Diagnosis.Kind == NetworkDiagnosisKind.TargetHttpAbnormal && r.Diagnosis.Status == status);
                Check(t.Requests.Count == 1 && t.PortChecks == 0);
            }
        });
        await Run("Network.FailureThenProxyClosed", async () =>
        {
            var t = new ScriptTransport { Primary = HttpProbeResult.TimedOut };
            var r = await new LayeredNetworkDiagnostics(t).ProbeAsync(P1, () => null);
            Check(!r.Ok && r.Diagnosis.Kind == NetworkDiagnosisKind.SystemProxyClosed && t.PortChecks == 0 && t.Requests.Count == 1);
        });
        await Run("Network.FailureThenProxyChangedNoStalePortOrControl", async () =>
        {
            var t = new ScriptTransport { Primary = HttpProbeResult.TimedOut };
            var r = await new LayeredNetworkDiagnostics(t).ProbeAsync(P1, () => P2);
            Check(!r.Ok && r.Diagnosis.Kind == NetworkDiagnosisKind.Indeterminate && t.PortChecks == 0 && t.Requests.Count == 1);
        });
        await Run("Network.PortUnreachableSkipsControl", async () =>
        {
            var t = new ScriptTransport { Primary = HttpProbeResult.ConnectionLost, PortOpen = false };
            var r = await new LayeredNetworkDiagnostics(t).ProbeAsync(P1, () => P1);
            Check(r.Diagnosis.Kind == NetworkDiagnosisKind.ProxyPortUnreachable && r.Detail.Contains("TCP 不可达"));
            Check(t.PortChecks == 1 && t.Requests.Count == 1);
        });
        await Run("Network.ProxyChangesDuringPortYieldSkipsControl", async () =>
        {
            var t = new ScriptTransport { Primary = HttpProbeResult.TlsFailure, PortOpen = true };
            var reads = 0;
            var r = await new LayeredNetworkDiagnostics(t).ProbeAsync(P1, () => ++reads == 1 ? P1 : P2);
            Check(r.Diagnosis.Kind == NetworkDiagnosisKind.Indeterminate && r.Detail.Contains("未继续向旧代理"));
            Check(t.PortChecks == 1 && t.Requests.Count == 1);
        });
        await Run("Network.PortOpenControl204MeansTargetPath", async () =>
        {
            var t = new ScriptTransport { Primary = HttpProbeResult.ConnectionLost, PortOpen = true, Control = HttpProbeResult.Http(204) };
            var r = await new LayeredNetworkDiagnostics(t).ProbeAsync(P1, () => P1);
            Check(r.Diagnosis.Kind == NetworkDiagnosisKind.TargetPathOrServiceUnavailable && r.Detail.Contains("独立外网检查正常"));
            Check(t.Requests.Count == 2 && t.Requests[1].url == LayeredNetworkDiagnostics.ExternalControlUri && t.Requests[1].proxy == P1);
        });
        await Run("Network.ControlFailureMeansGeneralInternet", async () =>
        {
            var t = new ScriptTransport { Primary = HttpProbeResult.TlsFailure, PortOpen = true, Control = HttpProbeResult.TimedOut };
            var r = await new LayeredNetworkDiagnostics(t).ProbeAsync(P1, () => P1);
            Check(r.Diagnosis.Kind == NetworkDiagnosisKind.GeneralInternetUnavailable && r.Diagnosis.Detail == "连接或 TLS 握手超时");
        });
        await Run("Network.TransportNeverLogsOrChangesProxyConfig", async () =>
        {
            var t = new ScriptTransport { Primary = HttpProbeResult.Http(401) };
            var target = new Uri("https://chatgpt.com/backend-api/codex/models");
            _ = await new LayeredNetworkDiagnostics(t, target).ProbeAsync(P1, () => P1);
            Check(t.Requests[0].url == target && t.Requests[0].proxy == P1 && t.Requests[0].timeout == 8);
        });
    }

    private static async Task RunLoopbackTransportTests()
    {
        foreach (var status in new[] { 401, 407, 302, 204 })
        {
            await Run($"Transport.LoopbackProxyReturnsHttp{status}WithoutRedirect", async () =>
            {
                using var proxy = new LoopbackProxy(status);
                var cfg = new ProxyConfig($"http://127.0.0.1:{proxy.Port}", "127.0.0.1", proxy.Port);
                var r = await new WindowsConnectivityTransport().RequestAsync(new Uri("http://codexlink-test.invalid/check"), cfg, 3);
                Check(r.Kind == HttpProbeKind.Http && r.Status == status, $"kind={r.Kind} status={r.Status} label={r.FailureLabel}");
                Check(proxy.RequestLine.StartsWith("GET http://codexlink-test.invalid/check HTTP/1.1"), "proxy did not receive absolute-form GET");
            });
        }
        await Run("Transport.LoopbackProxyTimeoutIsTimedOut", async () =>
        {
            using var proxy = new LoopbackProxy(stall: true);
            var cfg = new ProxyConfig($"http://127.0.0.1:{proxy.Port}", "127.0.0.1", proxy.Port);
            var r = await new WindowsConnectivityTransport().RequestAsync(new Uri("http://codexlink-test.invalid/check"), cfg, 1);
            Check(r.Kind == HttpProbeKind.TimedOut, $"kind={r.Kind} label={r.FailureLabel}");
        });
        await Run("Transport.ProxyPortProbeOpenAndClosed", async () =>
        {
            using var proxy = new LoopbackProxy(204);
            var cfg = new ProxyConfig($"http://127.0.0.1:{proxy.Port}", "127.0.0.1", proxy.Port);
            var t = new WindowsConnectivityTransport();
            Check(await t.ProxyPortReachableAsync(cfg, 1.2));
            var probe = new TcpListener(IPAddress.Loopback, 0); probe.Start(); var closed = ((IPEndPoint)probe.LocalEndpoint).Port; probe.Stop();
            var closedCfg = new ProxyConfig($"http://127.0.0.1:{closed}", "127.0.0.1", closed);
            Check(!await new WindowsConnectivityTransport().ProxyPortReachableAsync(closedCfg, 0.4));
        });
    }

    private sealed class LoopbackProxy : IDisposable
    {
        private readonly TcpListener _listener = new(IPAddress.Loopback, 0);
        private readonly Task _serve;
        private readonly int _status;
        private readonly bool _stall;
        public int Port { get; }
        public string RequestLine { get; private set; } = "";
        public LoopbackProxy(int status = 204, bool stall = false)
        {
            _status = status; _stall = stall; _listener.Start(); Port = ((IPEndPoint)_listener.LocalEndpoint).Port;
            _serve = Task.Run(ServeAsync);
        }
        private async Task ServeAsync()
        {
            try
            {
                using var client = await _listener.AcceptTcpClientAsync();
                using var stream = client.GetStream();
                var buffer = new byte[8192]; var collected = new List<byte>();
                while (collected.Count < 16384)
                {
                    var n = await stream.ReadAsync(buffer);
                    if (n <= 0) break;
                    collected.AddRange(buffer.AsSpan(0, n).ToArray());
                    if (Encoding.ASCII.GetString(collected.ToArray()).Contains("\r\n\r\n")) break;
                }
                RequestLine = Encoding.ASCII.GetString(collected.ToArray()).Split("\r\n")[0];
                if (_stall) { await Task.Delay(1800); return; }
                var reason = _status switch { 401 => "Unauthorized", 407 => "Proxy Authentication Required", 302 => "Found", 204 => "No Content", _ => "Status" };
                var extra = _status == 302 ? "Location: https://login.invalid/\r\n" : "";
                var response = $"HTTP/1.1 {_status} {reason}\r\n{extra}Content-Length: 0\r\nConnection: close\r\n\r\n";
                var bytes = Encoding.ASCII.GetBytes(response);
                await stream.WriteAsync(bytes); await stream.FlushAsync();
            }
            catch { }
        }
        public void Dispose()
        {
            _listener.Stop();
            try { _serve.Wait(2500); } catch { }
        }
    }

    private static async Task RunModelTests()
    {
        await Run("Model.InstalledMissingStopsBeforeProxy", async () =>
        {
            var d = new MockDriver { Installed = false, Proxy = P1 };
            var m = new LauncherModel(d); await m.ConnectAsync();
            Check(m.Phase == LaunchPhase.Failure && m.ProxyLabel == "未安装" && m.Headline == "没有找到 ChatGPT");
            Check(d.ProbeCalls == 0 && d.LaunchCalls == 0 && d.TerminateCalls == 0 && d.ActivateCalls == 0);
        });
        await Run("Model.ProxyClosedEmptyDoesNotProbeOrLaunch", async () =>
        {
            var d = new MockDriver { Proxy = null, Running = new() };
            var m = new LauncherModel(d); await m.ConnectAsync();
            Check(m.Phase == LaunchPhase.Failure && m.Headline == "系统代理已关闭" && m.ProxyLabel == "已关闭");
            Check(d.ProbeCalls == 0 && d.LaunchCalls == 0 && d.TerminateCalls == 0 && d.AutoExitCalls == 0 && m.Detail.Contains("PAC"));
        });
        await Run("Model.ProxyClosedInspectionFailureStaysIndeterminate", async () =>
        {
            var d = new MockDriver { Proxy = null, OnProcesses = () => ProcessQueryResult.Failed(RuntimeCheckFailure.ProcessRegistryUnavailable) };
            var m = new LauncherModel(d); await m.ConnectAsync();
            Check(m.Phase == LaunchPhase.Failure && m.Headline == "系统代理已关闭，进程状态未确认" && m.Diagnosis.Kind == NetworkDiagnosisKind.SystemProxyClosed);
            Check(d.ProbeCalls == 0 && d.LaunchCalls == 0 && d.TerminateCalls == 0);
        });
        await Run("Model.ProbeFailureRunningKeepsChatGpt", async () =>
        {
            var d = new MockDriver { Proxy = P1, Running = new() { Old }, Probe = BadProbe() };
            var m = new LauncherModel(d); await m.ConnectAsync();
            Check(m.Phase == LaunchPhase.Failure && m.Headline == "当前代理暂不可用，已保留 ChatGPT" && m.Detail.Contains("未被中断"),
                $"phase={m.Phase} headline={m.Headline} detail={m.Detail} probes={d.ProbeCalls} launches={d.LaunchCalls} terms={d.TerminateCalls}");
            Check(d.TerminateCalls == 0 && d.ActivateCalls == 0 && d.LaunchCalls == 0 && d.AutoExitCalls == 0, $"terms={d.TerminateCalls} acts={d.ActivateCalls} launches={d.LaunchCalls} exits={d.AutoExitCalls}");
        });
        await Run("Model.ProbeFailureEmptyDoesNotLaunch", async () =>
        {
            var d = new MockDriver { Proxy = P1, Probe = BadProbe() };
            var m = new LauncherModel(d); await m.ConnectAsync();
            Check(m.Phase == LaunchPhase.Failure && m.Headline == "当前代理暂不可用，ChatGPT 未启动" && m.Diagnosis.Kind == NetworkDiagnosisKind.TargetPathOrServiceUnavailable);
            Check(d.LaunchCalls == 0 && d.TerminateCalls == 0 && d.AutoExitCalls == 0);
        });
        await Run("Model.MultipleRootProcessesNoAction", async () =>
        {
            var d = new MockDriver { Proxy = P1, Running = new() { Old, Fresh } };
            var m = new LauncherModel(d); await m.ConnectAsync();
            Check(m.Phase == LaunchPhase.Failure && m.Headline == "检测到多个 ChatGPT 主进程");
            Check(d.ActivateCalls == 0 && d.TerminateCalls == 0 && d.LaunchCalls == 0 && d.AutoExitCalls == 0);
        });
        await Run("Model.EnvInspectionFailureNeverRestarts", async () =>
        {
            var d = new MockDriver { Proxy = P1, Running = new() { Old }, OnEnv = (_, _) => EnvironmentCheckResult.Failed(RuntimeCheckFailure.EnvironmentQueryFailed) };
            var m = new LauncherModel(d); await m.ConnectAsync();
            Check(m.Phase == LaunchPhase.Failure && m.Headline == "无法确认 ChatGPT 运行状态，未执行操作");
            Check(d.TerminateCalls == 0 && d.ActivateCalls == 0 && d.LaunchCalls == 0);
        });
        await Run("Model.NewLaunchGetsProxyEnvironmentWakesAndAutoExits", async () =>
        {
            var d = new MockDriver { Proxy = P1 };
            d.OnLaunch = p => { d.LaunchProxy = p; d.Running.Add(Fresh); return new LaunchOutcome(true, ""); };
            d.OnEnv = (p, proxy) => p == Fresh && proxy == P1 ? EnvironmentCheckResult.Matched : EnvironmentCheckResult.NotRunning;
            d.OnObserve = _ => WindowObservationResult.Observed(Foreground);
            var m = new LauncherModel(d); await m.ConnectAsync();
            Check(m.Phase == LaunchPhase.Success && m.Headline == "已启动，等待模型加载" && m.Diagnosis.Kind == NetworkDiagnosisKind.StartedPendingLoad);
            Check(d.LaunchCalls == 1 && d.LaunchProxy == P1 && d.ActivateCalls == 1 && d.BoundProxy == P1 && d.TerminateCalls == 0 && d.AutoExitCalls == 1);
            Check(d.EnvironmentValues == null && d.Pauses.Contains(1300));
        });
        await Run("Model.LaunchFailureIsReportedWithoutWake", async () =>
        {
            var d = new MockDriver { Proxy = P1, OnLaunch = _ => new LaunchOutcome(false, "系统未能完成启动请求，请稍后重试。") };
            var m = new LauncherModel(d); await m.ConnectAsync();
            Check(m.Phase == LaunchPhase.Failure && m.Headline == "启动 ChatGPT 失败" && m.Detail.Contains("系统返回错误"));
            Check(d.LaunchCalls == 1 && d.ActivateCalls == 0 && d.AutoExitCalls == 0);
        });
        await Run("Model.LaunchTimeoutNeverClaimsSuccessOrExits", async () =>
        {
            var d = new MockDriver { Proxy = P1, OnLaunch = _ => new LaunchOutcome(true, "") };
            var m = new LauncherModel(d); await m.ConnectAsync();
            Check(m.Phase == LaunchPhase.Failure && m.Headline == "启动超时，未唤醒 ChatGPT");
            Check(d.LaunchCalls == 1 && d.ActivateCalls == 0 && d.AutoExitCalls == 0 && d.ProcessCalls > 20);
        });
        await Run("Model.UnstableLaunchBoundedAtTwoThenStops", async () =>
        {
            var d = new MockDriver { Proxy = P1 };
            var firstPolls = 0;
            d.OnLaunch = _ => { if (d.LaunchCalls == 1) d.Running.Add(Fresh); return new LaunchOutcome(true, ""); };
            d.OnEnv = (p, _) => p == Fresh && firstPolls++ == 0 ? EnvironmentCheckResult.Unverifiable : EnvironmentCheckResult.NotRunning;
            d.OnProcesses = () => { if (d.LaunchCalls == 1 && firstPolls >= 1) d.Running.Clear(); return Running(d.Running.ToArray()); };
            var m = new LauncherModel(d); await m.ConnectAsync();
            // Attempt 1 appears but does not match then vanishes. Attempt 2 launches but never appears.
            Check(d.LaunchCalls == 2);
            Check(m.Phase == LaunchPhase.Failure && (m.Headline == "启动超时，未唤醒 ChatGPT" || m.Headline == "启动未稳定，已停止重试"));
            Check(d.ActivateCalls == 0 && d.AutoExitCalls == 0);
        });
        await Run("Model.ExistingUnverifiableNeedsExplicitConfirmation_KeepLeavesUntouched", async () =>
        {
            var d = new MockDriver { Proxy = P1, Running = new() { Old }, OnEnv = (_, _) => EnvironmentCheckResult.Unverifiable };
            var m = new LauncherModel(d);
            var task = m.ConnectAsync();
            await WaitUntil(() => m.ShowRestartConfirmation);
            Check(task.IsCompleted == false && m.Headline == "需要重启 ChatGPT" && m.ConfirmationMessage.Contains("无法在不读取其他进程私有内存"));
            Check(d.TerminateCalls == 0 && d.ActivateCalls == 0 && d.LaunchCalls == 0);
            m.AnswerRestartConfirmation(false);
            await task;
            Check(m.Phase == LaunchPhase.Cancelled && m.Headline == "已取消，ChatGPT 保持不变");
            Check(d.TerminateCalls == 0 && d.LaunchCalls == 0 && d.ActivateCalls == 0 && d.AutoExitCalls == 0);
        });
        await Run("Model.MismatchConfirmedRestartGracefulThenNewLaunch", async () =>
        {
            var d = new MockDriver { Proxy = P1, Running = new() { Old }, OnEnv = (p, proxy) => p == Fresh && proxy == P1 ? EnvironmentCheckResult.Matched : EnvironmentCheckResult.Mismatch };
            d.OnTerminate = _ => { d.Running.Remove(Old); return TerminationOutcome.Sent; };
            d.OnLaunch = p => { d.LaunchProxy = p; d.Running.Add(Fresh); return new LaunchOutcome(true, ""); };
            d.OnObserve = _ => WindowObservationResult.Observed(Foreground);
            var m = new LauncherModel(d);
            var task = m.ConnectAsync();
            await WaitUntil(() => m.ShowRestartConfirmation);
            Check(m.ConfirmationMessage.Contains("旧代理") && d.TerminateCalls == 0);
            m.AnswerRestartConfirmation(true);
            await task;
            Check(m.Phase == LaunchPhase.Success && m.Headline == "已启动，等待模型加载");
            Check(d.TerminateCalls == 1 && d.LaunchCalls == 1 && d.LaunchProxy == P1 && d.ActivateCalls == 1 && d.AutoExitCalls == 1);
        });
        await Run("Model.GracefulExitTimeoutNeverForceKillsOrLaunches", async () =>
        {
            var d = new MockDriver { Proxy = P1, Running = new() { Old }, OnEnv = (_, _) => EnvironmentCheckResult.Mismatch, OnTerminate = _ => TerminationOutcome.Sent };
            var m = new LauncherModel(d);
            var task = m.ConnectAsync(); await WaitUntil(() => m.ShowRestartConfirmation); m.AnswerRestartConfirmation(true); await task;
            Check(m.Phase == LaunchPhase.Failure && m.Headline == "ChatGPT 没有按时退出" && m.Detail.Contains("托盘"));
            Check(d.TerminateCalls == 1 && d.LaunchCalls == 0 && d.ActivateCalls == 0 && d.AutoExitCalls == 0);
            Check(d.Pauses.Count(x => x == 1000) == 15);
        });
        await Run("Model.GracefulTerminationDeliveryFailureNoLaunch", async () =>
        {
            var d = new MockDriver { Proxy = P1, Running = new() { Old }, OnEnv = (_, _) => EnvironmentCheckResult.Mismatch, OnTerminate = _ => TerminationOutcome.Failed(RuntimeCheckFailure.SignalDeliveryFailed) };
            var m = new LauncherModel(d);
            var task = m.ConnectAsync(); await WaitUntil(() => m.ShowRestartConfirmation); m.AnswerRestartConfirmation(true); await task;
            Check(m.Phase == LaunchPhase.Failure && m.Headline == "无法确认 ChatGPT 运行状态，未执行操作");
            Check(d.TerminateCalls == 1 && d.LaunchCalls == 0 && d.ActivateCalls == 0);
        });
        await Run("Model.ProxyChangeDuringProbeInvalidatesResult", async () =>
        {
            var d = new MockDriver { Proxy = P1 };
            d.OnProbe = proxy =>
            {
                d.LastProbeProxy = proxy;
                if (proxy == P1) { d.Proxy = P2; return OkProbe(); }
                return OkProbe();
            };
            d.OnLaunch = p => { d.LaunchProxy = p; d.Running.Add(Fresh); return new LaunchOutcome(true, ""); };
            d.OnEnv = (p, proxy) => p == Fresh && proxy == P2 ? EnvironmentCheckResult.Matched : EnvironmentCheckResult.NotRunning;
            d.OnObserve = _ => WindowObservationResult.Observed(Foreground);
            var m = new LauncherModel(d); await m.ConnectAsync();
            Check(m.Phase == LaunchPhase.Success && d.ProbeCalls == 2 && d.LaunchProxy == P2 && d.BoundProxy == P2);
        });
        await Run("Model.ProxyChangeDuringInspectionRechecksBeforeLaunch", async () =>
        {
            var d = new MockDriver { Proxy = P1 };
            var switched = false;
            d.OnProbe = proxy => { d.LastProbeProxy = proxy; return OkProbe(); };
            d.OnProcesses = () => { if (!switched && d.ProbeCalls >= 1) { switched = true; d.Proxy = P2; } return Running(d.Running.ToArray()); };
            d.OnLaunch = p => { d.LaunchProxy = p; d.Running.Add(Fresh); return new LaunchOutcome(true, ""); };
            d.OnEnv = (p, proxy) => p == Fresh && proxy == P2 ? EnvironmentCheckResult.Matched : EnvironmentCheckResult.NotRunning;
            d.OnObserve = _ => WindowObservationResult.Observed(Foreground);
            var m = new LauncherModel(d); await m.ConnectAsync();
            Check(m.Phase == LaunchPhase.Success && d.LaunchProxy == P2 && d.ProbeCalls == 2,
                $"phase={m.Phase} headline={m.Headline} detail={m.Detail} launchProxy={d.LaunchProxy} probes={d.ProbeCalls} switched={switched}");
        });
        await Run("Model.StateThrashingBoundedTenIterations", async () =>
        {
            var d = new MockDriver { Proxy = P1 };
            var reads = 0;
            d.OnRead = () => (++reads % 2 == 1) ? P1 : P2;
            d.OnPeek = () => d.Proxy;
            var m = new LauncherModel(d); await m.ConnectAsync();
            Check(m.Phase == LaunchPhase.Failure && m.Headline == "状态持续变化，已停止操作");
            Check(d.ProbeCalls == 0 && d.LaunchCalls == 0 && d.TerminateCalls == 0 && d.AutoExitCalls == 0);
        });
        await Run("Model.ExistingMatchedWakesAndReusesDwell", async () =>
        {
            var d = new MockDriver { Proxy = P1, Running = new() { Old }, OnEnv = (_, _) => EnvironmentCheckResult.Matched, OnObserve = _ => WindowObservationResult.Observed(Foreground) };
            var m = new LauncherModel(d); await m.ConnectAsync();
            Check(m.Phase == LaunchPhase.Success && m.Headline == "ChatGPT 已在运行" && m.Detail.Contains("主窗口已在前台显示"));
            Check(d.ActivateCalls == 1 && d.ReopenCalls == 0 && d.LaunchCalls == 0 && d.TerminateCalls == 0 && d.AutoExitCalls == 1);
            Check(d.Pauses.Count(x => x == 700) == 2 && !d.Pauses.Contains(1300));
        });
        await Run("Model.WakeUsesOnlyOneActivateThenOneBoundReopen", async () =>
        {
            var d = new MockDriver { Proxy = P1, Running = new() { Old }, OnEnv = (_, _) => EnvironmentCheckResult.Matched };
            var observations = new Queue<WindowObservationResult>(new[]
            {
                WindowObservationResult.Observed(new WindowSnapshot(false, true, 0, 0, 0, false)),
                WindowObservationResult.Observed(Foreground),
            });
            d.OnObserve = _ => observations.Dequeue();
            var m = new LauncherModel(d); await m.ConnectAsync();
            Check(m.Phase == LaunchPhase.Success && d.ActivateCalls == 1 && d.ReopenCalls == 1 && d.AutoExitCalls == 1);
        });
        await Run("Model.WakeNoWindowOnBothRequestsStopsForManualRecovery", async () =>
        {
            var d = new MockDriver { Proxy = P1, Running = new() { Old }, OnEnv = (_, _) => EnvironmentCheckResult.Matched, OnObserve = _ => WindowObservationResult.Observed(new WindowSnapshot(false, true, 0, 0, 0, false)) };
            var m = new LauncherModel(d); await m.ConnectAsync();
            Check(m.Phase == LaunchPhase.Failure && m.RecoveryReasonState == WakeRecoveryReason.NoMainWindow && m.ShowsWakeRecoveryActions);
            Check(d.ActivateCalls == 1 && d.ReopenCalls == 1 && d.AutoExitCalls == 0 && m.Detail.Contains("任务栏"));
        });
        await Run("Model.UserSwitchedAwayStopsWithoutReopen", async () =>
        {
            var d = new MockDriver { Proxy = P1, Running = new() { Old }, OnEnv = (_, _) => EnvironmentCheckResult.Matched, OnObserve = _ => WindowObservationResult.Observed(new WindowSnapshot(false, false, 1, 1, 0, true)) };
            var m = new LauncherModel(d); await m.ConnectAsync();
            Check(m.Phase == LaunchPhase.Failure && m.RecoveryReasonState == WakeRecoveryReason.UserSwitchedAway);
            Check(d.ActivateCalls == 1 && d.ReopenCalls == 0 && d.AutoExitCalls == 0);
        });
        await Run("Model.WindowMetadataFailureIsRecoveryNotSuccess", async () =>
        {
            var d = new MockDriver { Proxy = P1, Running = new() { Old }, OnEnv = (_, _) => EnvironmentCheckResult.Matched, OnObserve = _ => WindowObservationResult.Failed(RuntimeCheckFailure.WindowMetadataUnavailable) };
            var m = new LauncherModel(d); await m.ConnectAsync();
            Check(m.Phase == LaunchPhase.Failure && m.RecoveryReasonState == WakeRecoveryReason.MetadataUnavailable && m.ShowsWakeRecoveryActions);
            Check(d.ActivateCalls == 1 && d.ReopenCalls == 0 && d.AutoExitCalls == 0);
        });
        await Run("Model.ManualRetryAfterRecoverySingleRequestThenExitOwns", async () =>
        {
            var d = new MockDriver { Proxy = P1, Running = new() { Old }, OnEnv = (_, _) => EnvironmentCheckResult.Matched };
            var calls = 0;
            d.OnObserve = _ => ++calls <= 2 ? WindowObservationResult.Observed(new WindowSnapshot(false, true, 0, 0, 0, false)) : WindowObservationResult.Observed(Foreground);
            var m = new LauncherModel(d); await m.ConnectAsync();
            Check(m.ShowsWakeRecoveryActions && d.ActivateCalls == 1 && d.ReopenCalls == 1);
            m.RetryShowWindow();
            await WaitUntil(() => m.Phase == LaunchPhase.Success && d.AutoExitCalls == 1);
            Check(m.Phase == LaunchPhase.Success && m.Headline == "ChatGPT 已在运行" && m.Detail.Contains("重新核验"));
            Check(d.ActivateCalls == 2 && d.ReopenCalls == 1 && d.TerminateCalls == 0 && d.AutoExitCalls == 1);
        });
        await Run("Model.DirectExitClosesOnlyHelper", async () =>
        {
            var d = new MockDriver { Proxy = P1, Running = new() { Old }, OnEnv = (_, _) => EnvironmentCheckResult.Matched, OnObserve = _ => WindowObservationResult.Observed(new WindowSnapshot(false, true, 0, 0, 0, false)) };
            var m = new LauncherModel(d); await m.ConnectAsync();
            int acts = d.ActivateCalls, terms = d.TerminateCalls, launches = d.LaunchCalls;
            m.ExitDirectly();
            Check(m.ManualActionInProgress && m.Headline == "正在退出 Codex Link" && m.Detail.Contains("不会退出、重启或激活"));
            Check(d.AutoExitCalls == 1 && d.ActivateCalls == acts && d.TerminateCalls == terms && d.LaunchCalls == launches);
        });
        await Run("Model.ManualRetryRevalidatesProxyAndIdentityBeforeRequest", async () =>
        {
            var d = new MockDriver { Proxy = P1, Running = new() { Old }, OnEnv = (_, _) => EnvironmentCheckResult.Matched, OnObserve = _ => WindowObservationResult.Observed(new WindowSnapshot(false, true, 0, 0, 0, false)) };
            var m = new LauncherModel(d); await m.ConnectAsync();
            int acts = d.ActivateCalls;
            d.Proxy = P2;
            m.RetryShowWindow();
            await WaitUntil(() => !m.ManualActionInProgress);
            Check(m.Phase == LaunchPhase.Failure && m.Detail.Contains("重新核验未通过") && d.ActivateCalls == acts && d.AutoExitCalls == 0);
        });
    }

    private sealed class ScriptTransport : IConnectivityTransport
    {
        public HttpProbeResult Primary { get; set; } = HttpProbeResult.TimedOut;
        public HttpProbeResult Control { get; set; } = HttpProbeResult.TimedOut;
        public bool PortOpen { get; set; }
        public List<(Uri url, ProxyConfig proxy, int timeout)> Requests { get; } = new();
        public int PortChecks { get; private set; }
        public Task<HttpProbeResult> RequestAsync(Uri url, ProxyConfig proxy, int timeoutSeconds, CancellationToken cancellationToken = default)
        {
            Requests.Add((url, proxy, timeoutSeconds));
            return Task.FromResult(url == LayeredNetworkDiagnostics.ExternalControlUri ? Control : Primary);
        }
        public Task<bool> ProxyPortReachableAsync(ProxyConfig proxy, double timeoutSeconds, CancellationToken cancellationToken = default)
        {
            PortChecks++; return Task.FromResult(PortOpen);
        }
    }

    private sealed class MockDriver : ILauncherDriver
    {
        public bool Installed { get; set; } = true;
        public ProxyConfig? Proxy { get; set; }
        public List<ChatGPTProcess> Running { get; set; } = new();
        public ProbeOutcome Probe { get; set; } = OkProbe();
        public Func<ProxyConfig, ProbeOutcome>? OnProbe { get; set; }
        public Func<ProxyConfig?>? OnRead { get; set; }
        public Func<ProxyConfig?>? OnPeek { get; set; }
        public Func<ProcessQueryResult>? OnProcesses { get; set; }
        public Func<ChatGPTProcess, ProxyConfig, EnvironmentCheckResult>? OnEnv { get; set; }
        public Func<ChatGPTProcess, TerminationOutcome>? OnTerminate { get; set; }
        public Func<ChatGPTProcess, ActivationOutcome>? OnActivate { get; set; }
        public Func<ChatGPTProcess, ReopenOutcome>? OnReopen { get; set; }
        public Func<ChatGPTProcess, WindowObservationResult>? OnObserve { get; set; }
        public Func<ProxyConfig, LaunchOutcome>? OnLaunch { get; set; }
        public object? EnvironmentValues => null; // Raw environment never crosses the driver boundary.
        public int ProbeCalls, ProcessCalls, EnvCalls, ActivateCalls, ReopenCalls, TerminateCalls, LaunchCalls, AutoExitCalls, OpenWebCalls, BindCalls;
        public ProxyConfig? BoundProxy, LaunchProxy, LastProbeProxy;
        public List<int> Pauses { get; } = new();

        public bool IsChatGptInstalled() => Installed;
        public ProxyConfig? ReadSystemProxy() => OnRead?.Invoke() ?? Proxy;
        public ProxyConfig? PeekSystemProxy() => OnPeek?.Invoke() ?? Proxy;
        public void BindExpectedProxy(ProxyConfig proxy) { BindCalls++; BoundProxy = proxy; }
        public Task<ProbeOutcome> ProbeProxyAsync(ProxyConfig proxy) { ProbeCalls++; LastProbeProxy = proxy; return Task.FromResult(OnProbe?.Invoke(proxy) ?? Probe); }
        public Task<ProcessQueryResult> GetRunningProcessesAsync() { ProcessCalls++; return Task.FromResult(OnProcesses?.Invoke() ?? Running(Running.ToArray())); }
        public Task<EnvironmentCheckResult> CheckProxyEnvironmentAsync(ChatGPTProcess process, ProxyConfig proxy)
        {
            EnvCalls++;
            if (OnEnv is not null) return Task.FromResult(OnEnv(process, proxy));
            return Task.FromResult(Running.Contains(process) ? EnvironmentCheckResult.Matched : EnvironmentCheckResult.NotRunning);
        }
        public Task<TerminationOutcome> TerminateAsync(ChatGPTProcess process) { TerminateCalls++; return Task.FromResult(OnTerminate?.Invoke(process) ?? TerminationOutcome.Sent); }
        public Task<ActivationOutcome> ActivateAsync(ChatGPTProcess process) { ActivateCalls++; return Task.FromResult(OnActivate?.Invoke(process) ?? ActivationOutcome.Finished(true)); }
        public Task<ReopenOutcome> RequestReopenAsync(ChatGPTProcess process) { ReopenCalls++; return Task.FromResult(OnReopen?.Invoke(process) ?? ReopenOutcome.Requested); }
        public Task<WindowObservationResult> ObserveWindowAsync(ChatGPTProcess process) => Task.FromResult(OnObserve?.Invoke(process) ?? WindowObservationResult.Observed(Foreground));
        public Task<LaunchOutcome> LaunchChatGptAsync(ProxyConfig proxy)
        {
            LaunchCalls++; LaunchProxy = proxy;
            if (OnLaunch is not null) return Task.FromResult(OnLaunch(proxy));
            Running.Add(Fresh); return Task.FromResult(new LaunchOutcome(true, ""));
        }
        public Task PauseAsync(int milliseconds) { Pauses.Add(milliseconds); return Task.CompletedTask; }
        public void AutoExit() => AutoExitCalls++;
        public void OpenWeb(string url) => OpenWebCalls++;
    }

    private static void Check(bool condition, string? message = null)
    {
        if (!condition) throw new CheckFailedException(message ?? "assertion returned false");
    }

    private sealed class CheckFailedException(string message) : Exception(message);

    private static async Task WaitUntil(Func<bool> condition)
    {
        for (var i = 0; i < 500 && !condition(); i++) await Task.Delay(1);
        Check(condition(), "condition not reached before timeout");
    }

    private static async Task Run(string name, Action body)
    {
        try { body(); _passed++; Results.Add(new { name, ok = true }); Console.WriteLine($"PASS {name}"); }
        catch (Exception ex) { _failed++; Results.Add(new { name, ok = false, error = ex.Message }); Console.WriteLine($"FAIL {name}: {ex.Message}"); }
        await Task.CompletedTask;
    }

    private static async Task Run(string name, Func<Task> body)
    {
        try { await body(); _passed++; Results.Add(new { name, ok = true }); Console.WriteLine($"PASS {name}"); }
        catch (Exception ex) { _failed++; Results.Add(new { name, ok = false, error = ex.Message }); Console.WriteLine($"FAIL {name}: {ex.Message}"); }
    }
}
