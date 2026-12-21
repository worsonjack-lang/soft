using System.Net;
using System.Net.Http;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Security.Authentication;
using CodexLink.Core;

namespace CodexLink.Windows;

/// <summary>
/// Real bounded transport. One ephemeral HttpClient per request uses only the explicit
/// local proxy; redirects are not followed, cookies/cache/default credentials are disabled.
/// It never logs URLs, proxy credentials, response bodies or environment text.
/// </summary>
public sealed class WindowsConnectivityTransport : IConnectivityTransport
{
    public async Task<HttpProbeResult> RequestAsync(Uri url, ProxyConfig proxy, int timeoutSeconds, CancellationToken cancellationToken = default)
    {
        try
        {
            using var handler = new SocketsHttpHandler
            {
                Proxy = new WebProxy(new Uri(proxy.Url)) { BypassProxyOnLocal = false },
                UseProxy = true,
                AllowAutoRedirect = false,
                UseCookies = false,
                Credentials = null,
                DefaultProxyCredentials = null,
                ConnectTimeout = TimeSpan.FromSeconds(Math.Clamp(timeoutSeconds, 1, 15)),
            };
            using var client = new HttpClient(handler, disposeHandler: false)
            {
                Timeout = TimeSpan.FromSeconds(Math.Clamp(timeoutSeconds, 1, 30)),
            };
            using var request = new HttpRequestMessage(HttpMethod.Get, url);
            request.Headers.TryAddWithoutValidation("User-Agent", "CodexLink/1.2.3-windows connectivity-probe");
            request.Headers.TryAddWithoutValidation("Accept", "application/json");
            using var response = await client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, cancellationToken);
            return HttpProbeResult.Http((int)response.StatusCode);
        }
        catch (OperationCanceledException) when (!cancellationToken.IsCancellationRequested)
        {
            return HttpProbeResult.TimedOut;
        }
        catch (HttpRequestException ex)
        {
            if (ex.InnerException is AuthenticationException) return HttpProbeResult.TlsFailure;
            if (ex.InnerException is SocketException socket)
            {
                return socket.SocketErrorCode switch
                {
                    SocketError.NetworkDown or SocketError.NetworkUnreachable or SocketError.HostUnreachable or SocketError.HostNotFound => HttpProbeResult.NoInternet,
                    _ => HttpProbeResult.ConnectionLost,
                };
            }
            if (ex.HttpRequestError == HttpRequestError.SecureConnectionError) return HttpProbeResult.TlsFailure;
            if (ex.HttpRequestError is HttpRequestError.ConnectionError or HttpRequestError.NameResolutionError) return HttpProbeResult.ConnectionLost;
            return HttpProbeResult.OtherFailure("网络请求失败");
        }
        catch (Exception ex) when (ex is IOException or SocketException)
        {
            return HttpProbeResult.ConnectionLost;
        }
        catch (Exception)
        {
            return HttpProbeResult.OtherFailure("网络请求失败");
        }
    }

    public async Task<bool> ProxyPortReachableAsync(ProxyConfig proxy, double timeoutSeconds, CancellationToken cancellationToken = default)
    {
        using var timeout = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
        timeout.CancelAfter(TimeSpan.FromMilliseconds(Math.Max(50, timeoutSeconds * 1000)));
        try
        {
            using var tcp = new TcpClient();
            await tcp.ConnectAsync(proxy.Host, proxy.Port, timeout.Token);
            return tcp.Connected;
        }
        catch (Exception ex) when (ex is OperationCanceledException or SocketException or IOException)
        {
            return false;
        }
    }
}
