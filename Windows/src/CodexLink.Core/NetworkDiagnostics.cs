namespace CodexLink.Core;

public enum NetworkDiagnosisKind
{
    NotChecked, Reachable, SystemProxyClosed, ProxyPortUnreachable, ProxyAuthenticationRequired,
    GeneralInternetUnavailable, TargetPathOrServiceUnavailable, TargetHttpAbnormal, Indeterminate, StartedPendingLoad,
}

public sealed record NetworkDiagnosis(NetworkDiagnosisKind Kind, int? Status = null, string? Detail = null)
{
    public static readonly NetworkDiagnosis NotChecked = new(NetworkDiagnosisKind.NotChecked);
    public static readonly NetworkDiagnosis SystemProxyClosed = new(NetworkDiagnosisKind.SystemProxyClosed);
    public static readonly NetworkDiagnosis ProxyPortUnreachable = new(NetworkDiagnosisKind.ProxyPortUnreachable);
    public static readonly NetworkDiagnosis ProxyAuthenticationRequired = new(NetworkDiagnosisKind.ProxyAuthenticationRequired);
    public static readonly NetworkDiagnosis StartedPendingLoad = new(NetworkDiagnosisKind.StartedPendingLoad);
    public static NetworkDiagnosis Reachable(int status = 401) => new(NetworkDiagnosisKind.Reachable, status);
    public static NetworkDiagnosis GeneralUnavailable(string label) => new(NetworkDiagnosisKind.GeneralInternetUnavailable, Detail: label);
    public static NetworkDiagnosis TargetPathUnavailable(string label) => new(NetworkDiagnosisKind.TargetPathOrServiceUnavailable, Detail: label);
    public static NetworkDiagnosis TargetHttpAbnormal(int status) => new(NetworkDiagnosisKind.TargetHttpAbnormal, status);
    public static NetworkDiagnosis Indeterminate(string label) => new(NetworkDiagnosisKind.Indeterminate, Detail: label);
}

public sealed record ProbeOutcome(bool Ok, string Detail, NetworkDiagnosis Diagnosis);

public enum HttpProbeKind { Http, TimedOut, ConnectionLost, TlsFailure, NoInternet, OtherFailure }

public sealed record HttpProbeResult(HttpProbeKind Kind, int? Status = null, string? Message = null)
{
    public static HttpProbeResult Http(int status) => new(HttpProbeKind.Http, status, null);
    public static readonly HttpProbeResult TimedOut = new(HttpProbeKind.TimedOut);
    public static readonly HttpProbeResult ConnectionLost = new(HttpProbeKind.ConnectionLost);
    public static readonly HttpProbeResult TlsFailure = new(HttpProbeKind.TlsFailure);
    public static readonly HttpProbeResult NoInternet = new(HttpProbeKind.NoInternet);
    public static HttpProbeResult OtherFailure(string label) => new(HttpProbeKind.OtherFailure, null, label);
    public string FailureLabel => Kind switch
    {
        HttpProbeKind.Http => $"HTTP {Status}",
        HttpProbeKind.TimedOut => "连接或 TLS 握手超时",
        HttpProbeKind.ConnectionLost => "连接被中途断开（TLS 握手未完成）",
        HttpProbeKind.TlsFailure => "无法建立可信的 TLS 连接",
        HttpProbeKind.NoInternet => "系统当前没有可用网络",
        _ => Message ?? "网络请求失败",
    };
}

public interface IConnectivityTransport
{
    Task<HttpProbeResult> RequestAsync(Uri url, ProxyConfig proxy, int timeoutSeconds, CancellationToken cancellationToken = default);
    Task<bool> ProxyPortReachableAsync(ProxyConfig proxy, double timeoutSeconds, CancellationToken cancellationToken = default);
}

/// <summary>
/// Layered policy:
/// 1. Ask only the original anonymous endpoint first.
/// 2. Only HTTP 401 is positive and takes the fast path.
/// 3. On transport failure: re-read proxy, check proxy TCP port, re-read again, then one
///    independent 204 endpoint through that same proxy. Nothing here runs on success.
/// </summary>
public sealed class LayeredNetworkDiagnostics
{
    public static readonly Uri TargetUri = new("https://chatgpt.com/backend-api/codex/models");
    public static readonly Uri ExternalControlUri = new("https://www.gstatic.com/generate_204");
    private readonly IConnectivityTransport _transport;
    private readonly Uri _target;
    private readonly Uri _external;

    public LayeredNetworkDiagnostics(IConnectivityTransport transport, Uri? target = null, Uri? external = null)
    {
        _transport = transport;
        _target = target ?? TargetUri;
        _external = external ?? ExternalControlUri;
    }

    public async Task<ProbeOutcome> ProbeAsync(ProxyConfig proxy, Func<ProxyConfig?> currentProxy)
    {
        var primary = await _transport.RequestAsync(_target, proxy, 8);
        if (primary.Kind == HttpProbeKind.Http)
        {
            if (primary.Status == 401) return new ProbeOutcome(true, "HTTP 401，原匿名接口可达", NetworkDiagnosis.Reachable());
            if (primary.Status == 407) return new ProbeOutcome(false, "代理需要认证（HTTP 407）", NetworkDiagnosis.ProxyAuthenticationRequired);
            var code = primary.Status ?? 0;
            string kind;
            if (code is >= 300 and < 400) kind = "目标返回重定向；未跟随到登录页，不视为成功";
            else if (code is >= 200 and < 300) kind = $"匿名接口返回了非预期的 HTTP {code}，可能是拦截或门户页，不视为成功";
            else if (code is >= 500 and < 600) kind = $"目标服务返回 HTTP {code} 异常";
            else kind = $"目标返回 HTTP {code}，不是匿名接口预期的 401";
            return new ProbeOutcome(false, kind, NetworkDiagnosis.TargetHttpAbnormal(code));
        }

        var now = currentProxy();
        if (now is null) return new ProbeOutcome(false, "系统代理当前未开启", NetworkDiagnosis.SystemProxyClosed);
        if (now != proxy) return new ProbeOutcome(false, "探测期间系统代理已变更，结果作废", NetworkDiagnosis.Indeterminate("代理已变更"));

        var primaryLabel = primary.FailureLabel;
        var proxyOpen = await _transport.ProxyPortReachableAsync(proxy, 1.5);
        if (!proxyOpen)
            return new ProbeOutcome(false, $"{primaryLabel}；本机配置的 HTTP(S) 代理端口 TCP 不可达", NetworkDiagnosis.ProxyPortUnreachable);

        // The TCP probe yielded. Never send the control through a stale proxy.
        var beforeControl = currentProxy();
        if (beforeControl is null) return new ProbeOutcome(false, "系统代理当前未开启", NetworkDiagnosis.SystemProxyClosed);
        if (beforeControl != proxy) return new ProbeOutcome(false, "诊断期间系统代理已变更，未继续向旧代理发送对照请求", NetworkDiagnosis.Indeterminate("代理已变更"));

        var control = await _transport.RequestAsync(_external, proxy, 5);
        if (control.Kind == HttpProbeKind.Http && control.Status == 204)
            return new ProbeOutcome(false, $"{primaryLabel}；代理端口和独立外网检查正常，问题在目标链路或服务", NetworkDiagnosis.TargetPathUnavailable(primaryLabel));
        return new ProbeOutcome(false, $"{primaryLabel}；独立外网检查也失败（{control.FailureLabel}）", NetworkDiagnosis.GeneralUnavailable(control.FailureLabel));
    }
}
