using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using CodexLink.Core;
using Microsoft.Win32;

namespace CodexLink.Windows;

/// <summary>
/// Windows implementation boundary. Uses only ordinary same-user documented APIs:
/// HKCU Internet Settings, Toolhelp process identity, Win32 window metadata/activation,
/// graceful WM_CLOSE, and ProcessStartInfo environment injection. It never requests
/// administrator rights, debug privilege, remote memory reads or extra permissions.
/// </summary>
public sealed class WindowsLauncherDriver : ILauncherDriver
{
    private sealed record ProcessEntry(int Pid, int ParentPid, string Name);
    private sealed record ProcInfo(ProcReadStatus Status, string Path = "", string StartTime = "");
    private enum ProcReadStatus { Ok, Vanished, Failed }
    private sealed record WindowEntry(IntPtr Handle, PublicWindowDescriptor Descriptor, bool IsMinimized);

    private readonly object _gate = new();
    private readonly LayeredNetworkDiagnostics _diagnostics;
    private readonly Action _autoExit;
    private readonly Action<string> _openWeb;
    private readonly string _programFiles = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
    private readonly string? _explicitOverride = Environment.GetEnvironmentVariable("CODEXLINK_CHATGPT_EXE");
    private string? _cachedExecutable;
    private string? _registeredExecutable;
    private ProxyConfig? _expectedActionProxy;
    private ProxyConfig? _trackingLaunchProxy;
    private DateTime _trackingLaunchUntilUtc = DateTime.MinValue;
    private readonly Dictionary<string, ProxyConfig> _launchedWithProxy = new(StringComparer.Ordinal);
    private readonly int _selfPid = Environment.ProcessId;

    public WindowsLauncherDriver(Action autoExit, Action<string> openWeb, IConnectivityTransport? transport = null)
    {
        _autoExit = autoExit;
        _openWeb = openWeb;
        _diagnostics = new LayeredNetworkDiagnostics(transport ?? new WindowsConnectivityTransport());
    }

    private static string Identity(ChatGPTProcess p) => $"{p.Pid}:{p.StartTime}";

    // MARK: - Installation discovery (read-only)

    private string? ReadRegisteredExecutable()
    {
        try
        {
            foreach (var root in new[] { RegistryHive.CurrentUser, RegistryHive.LocalMachine })
            foreach (var view in new[] { RegistryView.Registry64, RegistryView.Registry32 })
            {
                using var baseKey = RegistryKey.OpenBaseKey(root, view);
                using var key = baseKey.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\App Paths\ChatGPT.exe");
                if (key?.GetValue(null) is string raw)
                {
                    var path = raw.Trim().Trim('"');
                    if (File.Exists(path)) return path;
                }
            }
        }
        catch (Exception ex) when (ex is UnauthorizedAccessException or System.Security.SecurityException or IOException) { }
        return null;
    }

    private static string QueryInstalledPackageExecutable()
    {
        const string script = """
$ErrorActionPreference = 'SilentlyContinue'
$p = Get-AppxPackage | Where-Object { $_.Name -eq 'OpenAI.Codex' -or $_.Name -like 'OpenAI.ChatGPT*' } | Sort-Object Version -Descending | Select-Object -First 1
if ($null -ne $p) {
  foreach ($rel in @('app\ChatGPT.exe','ChatGPT.exe')) {
    $c = Join-Path $p.InstallLocation $rel
    if (Test-Path -LiteralPath $c -PathType Leaf) { [Console]::Out.Write($c); break }
  }
}
""";
        try
        {
            var psi = new ProcessStartInfo
            {
                FileName = Path.Combine(Environment.SystemDirectory, "WindowsPowerShell", "v1.0", "powershell.exe"),
                UseShellExecute = false,
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                CreateNoWindow = true,
            };
            psi.ArgumentList.Add("-NoLogo");
            psi.ArgumentList.Add("-NoProfile");
            psi.ArgumentList.Add("-NonInteractive");
            psi.ArgumentList.Add("-Command");
            psi.ArgumentList.Add(script);
            using var p = Process.Start(psi);
            if (p is null) return "";
            var output = p.StandardOutput.ReadToEndAsync();
            _ = p.StandardError.ReadToEndAsync();
            if (!p.WaitForExit(9000))
            {
                try { p.Kill(entireProcessTree: true); } catch { }
                return "";
            }
            var path = output.GetAwaiter().GetResult().Trim();
            return path.Length > 0 && File.Exists(path) ? path : "";
        }
        catch (Exception) { return ""; }
    }

    private string? ResolveOfficialExecutable()
    {
        lock (_gate)
        {
            if (_cachedExecutable is not null && File.Exists(_cachedExecutable)) return _cachedExecutable;
            if (!string.IsNullOrWhiteSpace(_explicitOverride))
            {
                _cachedExecutable = File.Exists(_explicitOverride) ? Path.GetFullPath(_explicitOverride) : null;
                return _cachedExecutable;
            }
            _registeredExecutable = ReadRegisteredExecutable();
            var local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            var candidate = WindowsPathPolicy.RegisteredOrFallbackExe(_registeredExecutable, _programFiles, local);
            if (candidate is null)
            {
                candidate = QueryInstalledPackageExecutable();
                if (candidate.Length > 0) _registeredExecutable = candidate;
            }
            _cachedExecutable = candidate;
            return _cachedExecutable;
        }
    }

    public bool IsChatGptInstalled() => ResolveOfficialExecutable() is not null;

    // MARK: - Current-user manual proxy

    public ProxyConfig? ReadSystemProxy()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Internet Settings", writable: false);
            if (key is null) return null;
            // A PAC URL can override manual settings. We never evaluate scripts or guess
            // which proxy a PAC would select, so a PAC-configured profile is not injectable.
            if (key.GetValue("AutoConfigURL") is string pac && !string.IsNullOrWhiteSpace(pac)) return null;
            var enabled = key.GetValue("ProxyEnable") is int n && n != 0;
            var server = key.GetValue("ProxyServer") as string;
            return WindowsProxySettings.Parse(enabled, server);
        }
        catch (Exception ex) when (ex is UnauthorizedAccessException or System.Security.SecurityException or IOException) { return null; }
    }

    public ProxyConfig? PeekSystemProxy() => ReadSystemProxy();
    public void BindExpectedProxy(ProxyConfig proxy) => _expectedActionProxy = proxy;
    public Task<ProbeOutcome> ProbeProxyAsync(ProxyConfig proxy)
    {
        _expectedActionProxy = proxy;
        return _diagnostics.ProbeAsync(proxy, ReadSystemProxy);
    }

    // MARK: - Process identity

    private static ProcInfo ReadProcessInfo(uint pid)
    {
        var handle = Win32Native.OpenProcess(Win32Native.PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (handle == IntPtr.Zero)
        {
            var err = Marshal.GetLastWin32Error();
            return err == Win32Native.ERROR_INVALID_PARAMETER ? new ProcInfo(ProcReadStatus.Vanished) : new ProcInfo(ProcReadStatus.Failed);
        }
        try
        {
            var buffer = new StringBuilder(32768);
            uint length = (uint)buffer.Capacity;
            if (!Win32Native.QueryFullProcessImageName(handle, 0, buffer, ref length))
            {
                var err = Marshal.GetLastWin32Error();
                return err == Win32Native.ERROR_INVALID_PARAMETER ? new ProcInfo(ProcReadStatus.Vanished) : new ProcInfo(ProcReadStatus.Failed);
            }
            if (!Win32Native.GetProcessTimes(handle, out var creation, out _, out _, out _))
            {
                var err = Marshal.GetLastWin32Error();
                return err == Win32Native.ERROR_INVALID_PARAMETER ? new ProcInfo(ProcReadStatus.Vanished) : new ProcInfo(ProcReadStatus.Failed);
            }
            var start = creation.dwHighDateTime.ToString("X8", System.Globalization.CultureInfo.InvariantCulture) +
                        creation.dwLowDateTime.ToString("X8", System.Globalization.CultureInfo.InvariantCulture);
            return new ProcInfo(ProcReadStatus.Ok, buffer.ToString(), start);
        }
        finally { Win32Native.CloseHandle(handle); }
    }

    private static List<ProcessEntry>? SnapshotProcesses()
    {
        var snapshot = Win32Native.CreateToolhelp32Snapshot(Win32Native.TH32CS_SNAPPROCESS, 0);
        if (snapshot == new IntPtr(-1) || snapshot == IntPtr.Zero) return null;
        try
        {
            var entry = new Win32Native.PROCESSENTRY32W { dwSize = (uint)Marshal.SizeOf<Win32Native.PROCESSENTRY32W>() };
            if (!Win32Native.Process32First(snapshot, ref entry)) return null;
            var list = new List<ProcessEntry>();
            do
            {
                if (entry.th32ProcessID > 0 && !string.IsNullOrEmpty(entry.szExeFile))
                    list.Add(new ProcessEntry((int)entry.th32ProcessID, (int)entry.th32ParentProcessID, entry.szExeFile));
            } while (Win32Native.Process32Next(snapshot, ref entry));
            return list;
        }
        finally { Win32Native.CloseHandle(snapshot); }
    }

    private ProcessQueryResult RunningProcessesCore()
    {
        _ = ResolveOfficialExecutable();
        var entries = SnapshotProcesses();
        if (entries is null) return ProcessQueryResult.Failed(RuntimeCheckFailure.ProcessRegistryUnavailable);
        var byPid = new Dictionary<int, ProcessEntry>();
        foreach (var e in entries) byPid.TryAdd(e.Pid, e);
        var official = new List<(ProcessEntry Entry, ProcInfo Info)>();
        foreach (var entry in entries)
        {
            if (!entry.Name.Equals("ChatGPT.exe", StringComparison.OrdinalIgnoreCase)) continue;
            var info = ReadProcessInfo((uint)entry.Pid);
            if (info.Status == ProcReadStatus.Vanished) continue;
            if (info.Status == ProcReadStatus.Failed) return ProcessQueryResult.Failed(RuntimeCheckFailure.StartTimeQueryFailed);
            if (!WindowsPathPolicy.IsOfficialChatGptPath(info.Path, _programFiles, _registeredExecutable, _explicitOverride)) continue;
            official.Add((entry, info));
        }
        var officialPids = official.Select(x => x.Entry.Pid).ToHashSet();
        var roots = official.Where(x => !officialPids.Contains(x.Entry.ParentPid))
            .Select(x => new ChatGPTProcess(x.Entry.Pid, x.Info.StartTime))
            .OrderBy(p => p.Pid).ToList();
        lock (_gate)
        {
            if (_trackingLaunchProxy is not null && DateTime.UtcNow <= _trackingLaunchUntilUtc)
            {
                foreach (var process in roots) _launchedWithProxy[Identity(process)] = _trackingLaunchProxy;
            }
        }
        return ProcessQueryResult.Success(roots);
    }

    public Task<ProcessQueryResult> GetRunningProcessesAsync() => Task.Run(RunningProcessesCore);

    public async Task<EnvironmentCheckResult> CheckProxyEnvironmentAsync(ChatGPTProcess process, ProxyConfig proxy)
    {
        var inspected = await GetRunningProcessesAsync();
        if (!inspected.Ok) return EnvironmentCheckResult.Failed(inspected.Failure!.Value);
        if (!inspected.Processes.Contains(process)) return EnvironmentCheckResult.NotRunning;
        lock (_gate)
        {
            // .NET reads of another process's environment are not available without undocumented
            // PEB/ReadProcessMemory techniques. Only an instance launched with an explicit
            // environment by this driver in this run can be confirmed. Other instances are
            // reported as Unverifiable and require explicit user confirmation to restart.
            if (_launchedWithProxy.TryGetValue(Identity(process), out var bound) && bound == proxy)
                return EnvironmentCheckResult.Matched;
        }
        return EnvironmentCheckResult.Unverifiable;
    }

    // MARK: - Window metadata, activation and graceful termination

    private static int ForegroundPid()
    {
        var handle = Win32Native.GetForegroundWindow();
        if (handle == IntPtr.Zero) return 0;
        _ = Win32Native.GetWindowThreadProcessId(handle, out var pid);
        return checked((int)pid);
    }

    private static List<WindowEntry> WindowsForPid(int pid)
    {
        var found = new List<WindowEntry>();
        Win32Native.EnumWindows((hwnd, lParam) =>
        {
            _ = Win32Native.GetWindowThreadProcessId(hwnd, out var owner);
            if (owner != (uint)pid) return true;
            _ = Win32Native.GetWindowRect(hwnd, out var rect);
            var width = Math.Max(0, rect.Right - rect.Left);
            var height = Math.Max(0, rect.Bottom - rect.Top);
            var exStyle = Win32Native.GetWindowLongPtr(hwnd, Win32Native.GWL_EXSTYLE).ToInt64();
            var tool = (exStyle & Win32Native.WS_EX_TOOLWINDOW) != 0;
            var minimized = Win32Native.IsIconic(hwnd);
            var cloaked = 0;
            try
            {
                if (Win32Native.DwmGetWindowAttribute(hwnd, Win32Native.DWMWA_CLOAKED, out var value, sizeof(int)) != 0) cloaked = 0;
                else cloaked = value;
            }
            catch (DllNotFoundException) { cloaked = 0; }
            catch (EntryPointNotFoundException) { cloaked = 0; }
            found.Add(new WindowEntry(hwnd,
                new PublicWindowDescriptor(pid, width, height, Win32Native.IsWindowVisible(hwnd), minimized, cloaked != 0, tool),
                minimized));
            return true;
        }, IntPtr.Zero);
        return found;
    }

    private static WindowEntry? BestMainCandidate(IReadOnlyList<WindowEntry> windows, bool visibleOnly)
    {
        return windows.Where(w => !w.Descriptor.IsToolWindow &&
                                  w.Descriptor.Width >= WindowMetadataClassifier.MinimumMainWidth &&
                                  w.Descriptor.Height >= WindowMetadataClassifier.MinimumMainHeight &&
                                  (!visibleOnly || (w.Descriptor.IsVisible && !w.Descriptor.IsMinimized && !w.Descriptor.IsCloaked)))
            .OrderByDescending(w => (long)w.Descriptor.Width * w.Descriptor.Height).FirstOrDefault();
    }

    public async Task<ActivationOutcome> ActivateAsync(ChatGPTProcess process)
    {
        var inspected = await GetRunningProcessesAsync();
        if (_expectedActionProxy is null || ReadSystemProxy() != _expectedActionProxy) return ActivationOutcome.Finished(false);
        if (!inspected.Ok) return ActivationOutcome.Unavailable(inspected.Failure!.Value);
        if (!inspected.Processes.SequenceEqual(new[] { process })) return ActivationOutcome.Finished(false);
        var windowList = WindowsForPid(process.Pid);
        var targetActive = ForegroundPid() == process.Pid;
        var foreground = ForegroundPid();
        // Cooperative foreground rule: do not pull focus from an unrelated third app.
        if (!targetActive && foreground != _selfPid) return ActivationOutcome.Finished(false);
        var candidate = BestMainCandidate(windowList, visibleOnly: false);
        if (candidate is null) return ActivationOutcome.Finished(false);
        _ = Win32Native.ShowWindowAsync(candidate.Handle, candidate.IsMinimized || !candidate.Descriptor.IsVisible ? Win32Native.SW_RESTORE : Win32Native.SW_SHOW);
        _ = Win32Native.BringWindowToTop(candidate.Handle);
        var foregroundAccepted = Win32Native.SetForegroundWindow(candidate.Handle);
        return ActivationOutcome.Finished(foregroundAccepted);
    }

    public async Task<ReopenOutcome> RequestReopenAsync(ChatGPTProcess process)
    {
        var inspected = await GetRunningProcessesAsync();
        if (_expectedActionProxy is null || ReadSystemProxy() != _expectedActionProxy) return ReopenOutcome.SkippedProxyChanged;
        if (!inspected.Ok) return ReopenOutcome.Failed;
        if (!inspected.Processes.SequenceEqual(new[] { process })) return ReopenOutcome.SkippedNotRunning;
        var windows = WindowsForPid(process.Pid);
        var foreground = ForegroundPid();
        var snapshot = PublicWindowClassifier.Snapshot(foreground == process.Pid, windows.Select(w => w.Descriptor).ToList(), process.Pid, foreground == 0 ? null : foreground, _selfPid);
        if (snapshot.VisibleMainWindowCount > 0 || snapshot.Visibility == WindowVisibilityState.VisibleForeground) return ReopenOutcome.SkippedAlreadyVisible;
        if (foreground != process.Pid && foreground != _selfPid) return ReopenOutcome.SkippedUserSwitchedAway;
        var candidate = BestMainCandidate(windows, visibleOnly: false);
        if (candidate is null) return ReopenOutcome.Failed;
        _ = Win32Native.ShowWindowAsync(candidate.Handle, candidate.IsMinimized ? Win32Native.SW_RESTORE : Win32Native.SW_SHOW);
        _ = Win32Native.BringWindowToTop(candidate.Handle);
        _ = Win32Native.SetForegroundWindow(candidate.Handle);
        return ReopenOutcome.Requested;
    }

    public async Task<WindowObservationResult> ObserveWindowAsync(ChatGPTProcess process)
    {
        var inspected = await GetRunningProcessesAsync();
        if (!inspected.Ok) return WindowObservationResult.Failed(inspected.Failure!.Value);
        if (!inspected.Processes.SequenceEqual(new[] { process })) return WindowObservationResult.NotRunning;
        var windows = WindowsForPid(process.Pid);
        var foreground = ForegroundPid();
        var snapshot = PublicWindowClassifier.Snapshot(foreground == process.Pid, windows.Select(w => w.Descriptor).ToList(), process.Pid, foreground == 0 ? null : foreground, _selfPid);
        return WindowObservationResult.Observed(snapshot);
    }

    public async Task<TerminationOutcome> TerminateAsync(ChatGPTProcess process)
    {
        var inspected = await GetRunningProcessesAsync();
        if (_expectedActionProxy is null || ReadSystemProxy() != _expectedActionProxy) return TerminationOutcome.ProxyChanged;
        if (!inspected.Ok) return TerminationOutcome.Failed(inspected.Failure!.Value);
        if (!inspected.Processes.SequenceEqual(new[] { process })) return TerminationOutcome.NotRunning;
        try
        {
            using var live = Process.GetProcessById(process.Pid);
            live.Refresh();
            // Normal WM_CLOSE only. Never TerminateProcess/Kill/taskkill /F: if the app hides
            // to tray instead of exiting, the model times out and asks the user to quit it.
            var sent = live.CloseMainWindow();
            return sent ? TerminationOutcome.Sent : TerminationOutcome.Failed(RuntimeCheckFailure.SignalDeliveryFailed);
        }
        catch (ArgumentException) { return TerminationOutcome.NotRunning; }
        catch (Exception ex) when (ex is InvalidOperationException or Win32Exception)
        {
            return TerminationOutcome.Failed(RuntimeCheckFailure.SignalDeliveryFailed);
        }
    }

    // MARK: - Launch with per-process environment

    public async Task<LaunchOutcome> LaunchChatGptAsync(ProxyConfig proxy)
    {
        var exe = ResolveOfficialExecutable();
        if (exe is null) return new LaunchOutcome(false, "没有找到官方 ChatGPT for Windows 可执行文件");
        var inspected = await GetRunningProcessesAsync();
        if (ReadSystemProxy() != proxy) return new LaunchOutcome(false, "启动前系统代理已变化，已取消启动。");
        if (!inspected.Ok) return new LaunchOutcome(false, "无法确认 ChatGPT 是否在运行，已取消启动。");
        if (inspected.Processes.Count != 0) return new LaunchOutcome(false, "检测到 ChatGPT 已在运行，已取消重复启动。");
        try
        {
            var psi = new ProcessStartInfo
            {
                FileName = exe,
                WorkingDirectory = Path.GetDirectoryName(exe) ?? Environment.CurrentDirectory,
                UseShellExecute = false,
                CreateNoWindow = false,
            };
            foreach (var pair in WindowsProcessEnvironment.ForProxy(proxy)) psi.Environment[pair.Key] = pair.Value;
            lock (_gate)
            {
                _trackingLaunchProxy = proxy;
                _trackingLaunchUntilUtc = DateTime.UtcNow.AddSeconds(12);
            }
            using var started = Process.Start(psi);
            if (started is null)
            {
                lock (_gate) { _trackingLaunchProxy = null; }
                return new LaunchOutcome(false, "系统未能创建 ChatGPT 进程。");
            }
            return new LaunchOutcome(true, "");
        }
        catch (Exception ex) when (ex is Win32Exception or InvalidOperationException or IOException or UnauthorizedAccessException)
        {
            lock (_gate) { _trackingLaunchProxy = null; }
            return new LaunchOutcome(false, "系统未能完成启动请求，请稍后重试。");
        }
    }

    public Task PauseAsync(int milliseconds) => Task.Delay(Math.Max(0, milliseconds));

    public void AutoExit() => _autoExit();

    public void OpenWeb(string url)
    {
        try { Process.Start(new ProcessStartInfo(url) { UseShellExecute = true }); }
        catch (Exception ex) when (ex is Win32Exception or InvalidOperationException) { }
    }
}
