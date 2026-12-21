import Foundation
import Darwin

/// User-facing network categories. A reachable original anonymous endpoint is only
/// the 401 response from that endpoint; redirects, login pages and generic 2xx are not success.
enum NetworkDiagnosis: Equatable, Sendable {
    case notChecked
    case reachable(status: Int)
    case systemProxyClosed
    case proxyPortUnreachable
    case proxyAuthenticationRequired
    case generalInternetUnavailable(String)
    case targetPathOrServiceUnavailable(String)
    case targetHTTPAbnormal(status: Int)
    case indeterminate(String)
    case startedPendingLoad
}

struct ProbeOutcome: Equatable, Sendable {
    let ok: Bool
    let detail: String
    let diagnosis: NetworkDiagnosis

    init(ok: Bool, detail: String, diagnosis: NetworkDiagnosis? = nil) {
        self.ok = ok
        self.detail = detail
        self.diagnosis = diagnosis ?? (ok ? .reachable(status: 401) : .indeterminate(detail))
    }
}

enum HTTPProbeResult: Equatable, Sendable {
    case http(status: Int)
    case timedOut
    case connectionLost
    case tlsFailure
    case noInternet
    case otherFailure(String)

    var failureLabel: String {
        switch self {
        case .http(let status): return "HTTP \(status)"
        case .timedOut: return "连接或 TLS 握手超时"
        case .connectionLost: return "连接被中途断开（TLS 握手未完成）"
        case .tlsFailure: return "无法建立可信的 TLS 连接"
        case .noInternet: return "系统当前没有可用网络"
        case .otherFailure(let label): return label
        }
    }
}

/// Injectable boundary for bounded diagnostics. Tests use a scripted transport and never
/// touch the network. Production uses one ephemeral session per probe with the same proxy.
@MainActor
protocol ConnectivityTransport: AnyObject {
    func request(_ url: URL, proxy: ProxyConfig, timeout: TimeInterval) async -> HTTPProbeResult
    func proxyPortReachable(_ proxy: ProxyConfig, timeout: TimeInterval) async -> Bool
}

/// The only real transport. It never logs URLs, proxy credentials or response bodies.
@MainActor
final class URLSessionConnectivityTransport: ConnectivityTransport {
    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            // Hand the original 3xx response back to the caller. Do not fetch a login page.
            completionHandler(nil)
        }
    }

    func request(_ url: URL, proxy: ProxyConfig, timeout: TimeInterval) async -> HTTPProbeResult {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [
            "HTTPEnable": 1,
            "HTTPProxy": proxy.host,
            "HTTPPort": proxy.port,
            "HTTPSEnable": 1,
            "HTTPSProxy": proxy.host,
            "HTTPSPort": proxy.port
        ]
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout + 2
        configuration.waitsForConnectivity = false
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        let delegate = NoRedirectDelegate()
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue("CodexLink/1.2.3 connectivity-probe", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (_, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return .otherFailure("代理返回了无法识别的响应")
            }
            return .http(status: http.statusCode)
        } catch {
            guard let urlError = error as? URLError else {
                return .otherFailure("网络请求失败")
            }
            switch urlError.code {
            case .timedOut: return .timedOut
            case .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed:
                return .connectionLost
            case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
                 .serverCertificateHasUnknownRoot, .serverCertificateNotYetValid, .clientCertificateRejected:
                return .tlsFailure
            case .notConnectedToInternet: return .noInternet
            case .cancelled: return .otherFailure("探测被取消")
            default: return .otherFailure("网络请求失败")
            }
        }
    }

    func proxyPortReachable(_ proxy: ProxyConfig, timeout: TimeInterval) async -> Bool {
        let host = proxy.host
        let port = proxy.port
        return await Task.detached(priority: .utility) {
            SocketReachability.canConnect(host: host, port: port, timeout: timeout)
        }.value
    }
}

/// Pure TCP reachability used only after a failed HTTPS probe. It sends no payload.
enum SocketReachability {
    static func canConnect(host: String, port: Int, timeout: TimeInterval) -> Bool {
        guard (1...65535).contains(port) else { return false }
        var hints = addrinfo()
        hints.ai_socktype = SOCK_STREAM
        hints.ai_protocol = IPPROTO_TCP
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &list) == 0, let first = list else { return false }
        defer { freeaddrinfo(first) }
        let milliseconds = max(50, Int(timeout * 1000))
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let info = cursor {
            let fd = socket(info.pointee.ai_family, info.pointee.ai_socktype, info.pointee.ai_protocol)
            if fd >= 0 {
                let originalFlags = fcntl(fd, F_GETFL, 0)
                _ = fcntl(fd, F_SETFL, originalFlags | O_NONBLOCK)
                let code = Darwin.connect(fd, info.pointee.ai_addr, info.pointee.ai_addrlen)
                if code == 0 {
                    close(fd)
                    return true
                }
                if errno == EINPROGRESS {
                    var event = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    if poll(&event, 1, Int32(milliseconds)) > 0 {
                        var socketError: Int32 = 0
                        var length = socklen_t(MemoryLayout<Int32>.size)
                        _ = getsockopt(fd, SOL_SOCKET, SO_ERROR, &socketError, &length)
                        if socketError == 0 {
                            close(fd)
                            return true
                        }
                    }
                }
                close(fd)
            }
            cursor = info.pointee.ai_next
        }
        return false
    }
}

/// Layered policy:
/// 1. Always ask only the original anonymous API first.
/// 2. Only a 401 is a positive result, returned immediately with no diagnostic traffic.
/// 3. On transport failure, recheck proxy state, probe the configured proxy port, then one
///    independent 204 endpoint through that same proxy. Nothing here runs on success fast path.
@MainActor
final class LayeredNetworkDiagnostics {
    nonisolated static let targetURL = URL(string: "https://chatgpt.com/backend-api/codex/models")!
    nonisolated static let externalControlURL = URL(string: "https://www.gstatic.com/generate_204")!

    private let transport: any ConnectivityTransport
    private let targetURL: URL
    private let externalURL: URL

    init(
        transport: any ConnectivityTransport,
        targetURL: URL = LayeredNetworkDiagnostics.targetURL,
        externalURL: URL = LayeredNetworkDiagnostics.externalControlURL
    ) {
        self.transport = transport
        self.targetURL = targetURL
        self.externalURL = externalURL
    }

    func probe(proxy: ProxyConfig, currentProxy: () -> ProxyConfig?) async -> ProbeOutcome {
        let primary = await transport.request(targetURL, proxy: proxy, timeout: 8)
        switch primary {
        case .http(401):
            return ProbeOutcome(ok: true, detail: "HTTP 401，原匿名接口可达", diagnosis: .reachable(status: 401))
        case .http(407):
            return ProbeOutcome(ok: false, detail: "代理需要认证（HTTP 407）", diagnosis: .proxyAuthenticationRequired)
        case .http(let status):
            let kind: String
            if (300..<400).contains(status) {
                kind = "目标返回重定向；未跟随到登录页，不视为成功"
            } else if (200..<300).contains(status) {
                kind = "匿名接口返回了非预期的 HTTP \(status)，可能是拦截或门户页，不视为成功"
            } else if (500..<600).contains(status) {
                kind = "目标服务返回 HTTP \(status) 异常"
            } else {
                kind = "目标返回 HTTP \(status)，不是匿名接口预期的 401"
            }
            return ProbeOutcome(ok: false, detail: kind, diagnosis: .targetHTTPAbnormal(status: status))
        case .timedOut, .connectionLost, .tlsFailure, .noInternet, .otherFailure:
            break
        }

        guard let now = currentProxy() else {
            return ProbeOutcome(ok: false, detail: "系统代理当前未开启", diagnosis: .systemProxyClosed)
        }
        guard now == proxy else {
            return ProbeOutcome(ok: false, detail: "探测期间系统代理已变更，结果作废", diagnosis: .indeterminate("代理已变更"))
        }

        let primaryLabel = primary.failureLabel
        let proxyOpen = await transport.proxyPortReachable(proxy, timeout: 1.5)
        guard proxyOpen else {
            return ProbeOutcome(
                ok: false,
                detail: "\(primaryLabel)；本机配置的 HTTP(S) 代理端口 TCP 不可达",
                diagnosis: .proxyPortUnreachable
            )
        }

        // The TCP probe yielded to other tasks. Never send the control request to a stale
        // proxy if the system setting was closed or switched in the meantime.
        guard let beforeControl = currentProxy() else {
            return ProbeOutcome(ok: false, detail: "系统代理当前未开启", diagnosis: .systemProxyClosed)
        }
        guard beforeControl == proxy else {
            return ProbeOutcome(ok: false, detail: "诊断期间系统代理已变更，未继续向旧代理发送对照请求", diagnosis: .indeterminate("代理已变更"))
        }

        let control = await transport.request(externalURL, proxy: proxy, timeout: 5)
        if case .http(204) = control {
            return ProbeOutcome(
                ok: false,
                detail: "\(primaryLabel)；代理端口和独立外网检查正常，问题在目标链路或服务",
                diagnosis: .targetPathOrServiceUnavailable(primaryLabel)
            )
        }
        return ProbeOutcome(
            ok: false,
            detail: "\(primaryLabel)；独立外网检查也失败（\(control.failureLabel)）",
            diagnosis: .generalInternetUnavailable(control.failureLabel)
        )
    }
}
