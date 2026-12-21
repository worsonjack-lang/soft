import AppKit
import SwiftUI
import Foundation
import SystemConfiguration
import Carbon

// MARK: - Pure model types

struct ProxyConfig: Equatable, Sendable {
    let url: String
    let host: String
    let port: Int
}

enum LaunchPhase: Equatable {
    case working, success, failure, cancelled
}

struct ChatGPTProcess: Equatable, Sendable {
    let pid: Int32
    /// Start time reported by `ps -o lstart=`. PID + start time identify one
    /// particular process instance, not a possibly reused PID.
    let startTime: String
}

struct LaunchOutcome: Equatable, Sendable {
    let ok: Bool
    let message: String
}

struct RestartApproval: Equatable, Sendable {
    let proxy: ProxyConfig
    let process: ChatGPTProcess
}

/// A failed inspection is deliberately its own state. It must never be collapsed into
/// "no process" or "environment mismatch", because either interpretation can cause a
/// wrong launch or termination decision.
enum RuntimeCheckFailure: Error, Equatable, Sendable {
    case processRegistryUnavailable
    case startTimeQueryFailed
    case startTimeQueryTimedOut
    case startTimeOutputInvalid
    case environmentQueryFailed
    case environmentQueryTimedOut
    case environmentOutputUnreadable
    case signalDeliveryFailed
    case activationUnavailable
    case windowMetadataUnavailable

    var safeLabel: String {
        switch self {
        case .processRegistryUnavailable: return "系统运行应用列表不可用"
        case .startTimeQueryFailed: return "无法读取进程启动时间"
        case .startTimeQueryTimedOut: return "读取进程启动时间超时"
        case .startTimeOutputInvalid: return "进程启动时间结果无效"
        case .environmentQueryFailed: return "无法读取进程的代理环境状态"
        case .environmentQueryTimedOut: return "读取进程的代理环境状态超时"
        case .environmentOutputUnreadable: return "代理环境状态结果不完整"
        case .signalDeliveryFailed: return "无法向已核验进程发送退出信号"
        case .activationUnavailable: return "无法执行窗口激活"
        case .windowMetadataUnavailable: return "无法读取系统窗口公开元数据"
        }
    }
}

enum ProcessQueryResult: Equatable, Sendable {
    case success([ChatGPTProcess])
    case failure(RuntimeCheckFailure)
}

enum EnvironmentCheckResult: Equatable, Sendable {
    case matched
    case mismatch
    case notRunning
    case failure(RuntimeCheckFailure)
}

enum TerminationOutcome: Equatable, Sendable {
    case sent
    case notRunning
    case proxyChanged
    case failure(RuntimeCheckFailure)
}

enum ActivationOutcome: Equatable, Sendable {
    case finished(Bool)
    case unavailable(RuntimeCheckFailure)
}

/// Result of the second-line, PID-targeted public reopen request. It is sent only after
/// native activation produced no visible main window and the user did not switch away.
enum ReopenOutcome: Equatable, Sendable {
    case requested
    case skippedAlreadyVisible
    case skippedUserSwitchedAway
    case skippedProxyChanged
    case skippedNotRunning
    case failed
}

private struct VerifiedRunningProcess {
    let process: ChatGPTProcess
    let proxy: ProxyConfig
}

private enum FlowDecision {
    case finished
    case recheck
}

private enum LaunchWatchResult {
    case matched(ChatGPTProcess)
    case stateChanged
    case exitedBeforeReady
    case timedOut
    case environmentMismatch
    case multipleProcesses
    case inspectionFailed(RuntimeCheckFailure)
}

// MARK: - System driver

/// All operating-system effects go through this boundary. Blocking helpers are async
/// and execute off the main actor. Raw environment text never crosses this boundary.
@MainActor
protocol LauncherDriver: AnyObject {
    func readSystemProxy() -> ProxyConfig?
    func probeProxy(_ proxy: ProxyConfig) async -> ProbeOutcome
    func runningProcesses() async -> ProcessQueryResult
    /// Must only return a typed in-memory result. Raw environment contents never leave the driver/model.
    func hasExpectedProxyEnvironment(for process: ChatGPTProcess, proxy: ProxyConfig) async -> EnvironmentCheckResult
    func terminate(_ process: ChatGPTProcess) async -> TerminationOutcome
    /// Activates an already-running, verified application only. It must never launch a new process.
    func activate(_ process: ChatGPTProcess) async -> ActivationOutcome
    /// Public `kAEReopenApplication` sent only to an exact verified live PID. Must never launch,
    /// prompt for automation consent, interact with UI or send when a main window is already visible.
    func requestReopen(_ process: ChatGPTProcess) async -> ReopenOutcome
    /// Public, permissionless metadata only: app hidden/active flags plus owner PID, layer,
    /// bounds, alpha and on-screen state. Never reads titles, contents or accessibility data.
    func windowVisibility(for process: ChatGPTProcess) async -> WindowObservationResult
    /// Intentionally starts a new instance with proxy environment, only when none is running.
    func launchChatGPT(proxy: ProxyConfig) async -> LaunchOutcome
    func pause(_ milliseconds: UInt64) async
    func autoExit()
    /// Requirement (not just an extension method) so `any LauncherDriver` dynamically
    /// dispatches to production. The extension below supplies a no-op for in-memory mocks.
    func bindExpectedProxy(_ proxy: ProxyConfig)
    /// Same live system proxy observation as `readSystemProxy`, used for additional
    /// post-await safety gates. Defaults to `readSystemProxy`; the deterministic mock
    /// implements it without incrementing its legacy scripted-observation counter.
    func peekSystemProxy() -> ProxyConfig?
}

extension LauncherDriver {
    /// Optional hook for production drivers that can re-check the proxy binding immediately
    /// before a side effect. In-memory test drivers need not implement it; the model still
    /// performs its own final proxy and identity gates after every suspension point.
    func bindExpectedProxy(_ proxy: ProxyConfig) {}
    func peekSystemProxy() -> ProxyConfig? { readSystemProxy() }
    /// Old deterministic drivers have no window server; default to the successful visible
    /// state so the preserved 1.2.2 regression scenarios retain their original meaning.
    func windowVisibility(for process: ChatGPTProcess) async -> WindowObservationResult { .observed(.foreground) }
    func requestReopen(_ process: ChatGPTProcess) async -> ReopenOutcome { .failed }
}

@MainActor
final class SystemLauncherDriver: LauncherDriver {
    nonisolated static let appPath = "/Applications/ChatGPT.app"
    nonisolated static let appExecutable = "/Applications/ChatGPT.app/Contents/MacOS/ChatGPT"
    nonisolated static let mainBundleIdentifier = "com.openai.codex"
    nonisolated private static let expectedExecutablePath = URL(fileURLWithPath: appExecutable)
        .resolvingSymlinksInPath().standardizedFileURL.path

    private let diagnostics = LayeredNetworkDiagnostics(transport: URLSessionConnectivityTransport())
    private var expectedActionProxy: ProxyConfig?

    /// Fixed public CoreServices send flags. Kept as a value so tests can assert all four
    /// safety flags without sending any real event.
    static let reopenSendOptions: NSAppleEventDescriptor.SendOptions = NSAppleEventDescriptor.SendOptions([
        .noReply, .neverInteract, .dontRecord,
        NSAppleEventDescriptor.SendOptions(rawValue: UInt(kAEDoNotPromptForUserConsent))
    ])

    /// First-line activation is intentionally cooperative: never pull focus from an unrelated
    /// app the user moved to while Codex Link was probing the network. Only our own helper,
    /// the verified target itself, or a target already reported active may be asked to activate.
    nonisolated static func activationRespectsUser(
        targetPID: Int32, targetIsActive: Bool, frontmostPID: Int32?, selfPID: Int32 = getpid()
    ) -> Bool {
        if targetIsActive || frontmostPID == targetPID || frontmostPID == selfPID { return true }
        return false
    }

    func bindExpectedProxy(_ proxy: ProxyConfig) {
        expectedActionProxy = proxy
    }

    /// Pure system-state read, safe from a detached helper immediately before a launch.
    nonisolated static func readSystemProxySnapshot() -> ProxyConfig? {
        guard let proxy = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { return nil }
        func integer(_ key: String) -> Int? {
            if let n = proxy[key] as? NSNumber { return n.intValue }
            if let s = proxy[key] as? String { return Int(s) }
            return nil
        }
        func usable(_ enabled: String, _ host: String, _ port: String) -> ProxyConfig? {
            guard integer(enabled) == 1,
                  let h = proxy[host] as? String, !h.isEmpty,
                  let p = integer(port), (1...65535).contains(p) else { return nil }
            let formattedHost = h.contains(":") && !h.hasPrefix("[") ? "[\(h)]" : h
            return ProxyConfig(url: "http://\(formattedHost):\(p)", host: h, port: p)
        }
        return usable("HTTPSEnable", "HTTPSProxy", "HTTPSPort")
            ?? usable("HTTPEnable", "HTTPProxy", "HTTPPort")
    }

    func readSystemProxy() -> ProxyConfig? { Self.readSystemProxySnapshot() }

    func peekSystemProxy() -> ProxyConfig? { readSystemProxy() }

    func probeProxy(_ proxy: ProxyConfig) async -> ProbeOutcome {
        expectedActionProxy = proxy
        return await diagnostics.probe(proxy: proxy, currentProxy: { [weak self] in self?.readSystemProxy() })
    }

    /// Runs one bounded helper process away from the main actor. No command line, environment,
    /// stdout or stderr is ever logged by this wrapper or by Shell.
    private static func helper(
        _ executable: String,
        _ arguments: [String],
        timeout: TimeInterval,
        outputLimit: Int = 1 << 20
    ) async -> Shell.Result {
        await Task.detached(priority: .userInitiated) {
            Shell.execute(executable, arguments, timeout: timeout, outputLimit: outputLimit)
        }.value
    }

    private static func startTime(pid: Int32) async -> Result<String, RuntimeCheckFailure> {
        let result = await helper("/bin/ps", ["-o", "lstart=", "-p", "\(pid)"], timeout: 2, outputLimit: 8_192)
        guard result.termination == .exited else {
            return .failure(result.timedOut ? .startTimeQueryTimedOut : .startTimeQueryFailed)
        }
        guard result.status == 0, !result.anyTruncated else { return .failure(.startTimeQueryFailed) }
        let text = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.count < 256, !text.contains("\n") else { return .failure(.startTimeOutputInvalid) }
        return .success(text)
    }

    /// Discover the main process from the system registry, not pgrep. Every candidate that
    /// claims the target bundle identity needs a trustworthy start-time read. Failure of that
    /// read poisons the whole query instead of silently returning an empty process list.
    func runningProcesses() async -> ProcessQueryResult {
        let expected = Self.expectedExecutablePath
        let apps = NSWorkspace.shared.runningApplications
        var candidates: [Int32] = []
        for app in apps {
            guard !app.isTerminated, app.bundleIdentifier == Self.mainBundleIdentifier else { continue }
            let pid = app.processIdentifier
            guard pid > 0,
                  let exe = app.executableURL?.resolvingSymlinksInPath().standardizedFileURL.path,
                  exe == expected else {
                return .failure(.processRegistryUnavailable)
            }
            candidates.append(pid)
        }
        candidates = Array(Set(candidates)).sorted()
        var found: [ChatGPTProcess] = []
        for pid in candidates {
            switch await Self.startTime(pid: pid) {
            case .success(let started): found.append(ChatGPTProcess(pid: pid, startTime: started))
            case .failure(let failure): return .failure(failure)
            }
        }
        return .success(found.sorted { $0.pid < $1.pid })
    }

    /// Read the real environment for an exact live identity, compare it in memory and return
    /// only a typed result. Raw environment text is never stored in model state, UI or logs.
    func hasExpectedProxyEnvironment(for process: ChatGPTProcess, proxy: ProxyConfig) async -> EnvironmentCheckResult {
        switch await runningProcesses() {
        case .failure(let failure): return .failure(failure)
        case .success(let current):
            guard current.contains(process) else { return .notRunning }
        }
        let result = await Self.helper("/bin/ps", ["eww", "-p", "\(process.pid)"], timeout: 2, outputLimit: 4 << 20)
        guard result.termination == .exited else {
            return .failure(result.timedOut ? .environmentQueryTimedOut : .environmentQueryFailed)
        }
        guard result.status == 0, !result.anyTruncated else { return .failure(.environmentOutputUnreadable) }
        let tokens = Set(result.output.split(whereSeparator: { $0.isWhitespace }).map(String.init))
        let matches = tokens.contains("NODE_USE_ENV_PROXY=1")
            && tokens.contains("HTTPS_PROXY=\(proxy.url)")
            && tokens.contains("HTTP_PROXY=\(proxy.url)")
            && tokens.contains("NO_PROXY=localhost,127.0.0.1,::1")
        // Guard against PID reuse during the environment read as well.
        switch await runningProcesses() {
        case .failure(let failure): return .failure(failure)
        case .success(let after):
            guard after.contains(process) else { return .notRunning }
            return matches ? .matched : .mismatch
        }
    }

    /// Revalidate typed identity immediately before graceful termination. Ambiguous inspection
    /// never sends a signal.
    func terminate(_ process: ChatGPTProcess) async -> TerminationOutcome {
        let inspected = await runningProcesses()
        // Final synchronous gates after the last suspension point, immediately before kill().
        guard let expected = expectedActionProxy, readSystemProxy() == expected else { return .proxyChanged }
        switch inspected {
        case .failure(let failure): return .failure(failure)
        case .success(let current):
            guard current == [process] else { return .notRunning }
        }
        if Darwin.kill(process.pid, SIGTERM) == 0 { return .sent }
        return errno == ESRCH ? .notRunning : .failure(.signalDeliveryFailed)
    }

    /// Activate only the exact, still-running instance. This API cannot spawn a replacement.
    func activate(_ process: ChatGPTProcess) async -> ActivationOutcome {
        let inspected = await runningProcesses()
        // Final synchronous gates after the last suspension point, immediately before activate().
        guard let expected = expectedActionProxy, readSystemProxy() == expected else { return .finished(false) }
        switch inspected {
        case .failure(let failure): return .unavailable(failure)
        case .success(let current):
            guard current == [process] else { return .finished(false) }
        }
        guard let app = NSRunningApplication(processIdentifier: process.pid),
              !app.isTerminated,
              app.bundleIdentifier == Self.mainBundleIdentifier,
              let exe = app.executableURL?.resolvingSymlinksInPath().standardizedFileURL.path,
              exe == Self.expectedExecutablePath else { return .finished(false) }
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        guard Self.activationRespectsUser(
            targetPID: process.pid, targetIsActive: app.isActive, frontmostPID: frontmostPID
        ) else { return .finished(false) }
        // NSRunningApplication.activate never launches a process. A hidden app is asked to
        // unhide, but unhide()'s Bool is only whether that request was accepted; real AppKit
        // observation shows it can return false and the following activation still foregrounds
        // the window. Therefore never exit early on unhide()==false; judge only actual metadata
        // after this conditional activate.
        if app.isHidden { _ = app.unhide() }
        return .finished(app.activate(options: [.activateAllWindows]))
    }

    /// Second-line recovery only. This is the public, PID-targeted CoreServices reopen event:
    /// no launch-services open, no new instance, no reply, no interaction, no recent-items
    /// recording and no consent prompt. We never call AEDeterminePermissionToAutomateTarget.
    /// Every safety condition is synchronously rechecked after the final await and immediately
    /// before sendEvent: bound proxy unchanged, exact unique identity alive, no visible main
    /// window (so an existing main is never poked), and user has not moved to a third app.
    func requestReopen(_ process: ChatGPTProcess) async -> ReopenOutcome {
        let inspected = await runningProcesses()
        guard let expected = expectedActionProxy, readSystemProxy() == expected else { return .skippedProxyChanged }
        switch inspected {
        case .failure: return .failed
        case .success(let current):
            guard current == [process] else { return .skippedNotRunning }
        }
        guard let app = NSRunningApplication(processIdentifier: process.pid),
              !app.isTerminated,
              app.bundleIdentifier == Self.mainBundleIdentifier,
              let exe = app.executableURL?.resolvingSymlinksInPath().standardizedFileURL.path,
              exe == Self.expectedExecutablePath else { return .skippedNotRunning }
        guard let descriptors = CoreGraphicsWindowReader.descriptors(ownerPID: process.pid) else { return .failed }
        let snapshot = WindowMetadataClassifier.snapshot(
            appIsHidden: app.isHidden,
            appIsActive: app.isActive,
            windows: descriptors,
            ownerPID: process.pid,
            frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier
        )
        // Reopen is only a fallback for "alive, but no visible main window". If a main window
        // appeared during our earlier checks, do not send a redundant reopen event.
        if snapshot.visibleMainWindowCount > 0 || snapshot.visibility == .visibleForeground {
            return .skippedAlreadyVisible
        }
        // If neither the target nor Codex Link is frontmost, the user moved to another app.
        if !snapshot.appIsActive && !snapshot.frontmostIsCodexLink { return .skippedUserSwitchedAway }

        let target = NSAppleEventDescriptor(processIdentifier: process.pid)
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kCoreEventClass),
            eventID: AEEventID(kAEReopenApplication),
            targetDescriptor: target,
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        do {
            _ = try event.sendEvent(options: Self.reopenSendOptions, timeout: 0.4)
            return .requested
        } catch {
            return .failed
        }
    }

    /// Reads public window metadata after revalidating the exact live process identity.
    /// It never calls activate/unhide/open, never reads kCGWindowName or contents, and uses
    /// no screen recording, accessibility, automation or input-monitoring permission.
    func windowVisibility(for process: ChatGPTProcess) async -> WindowObservationResult {
        let inspected = await runningProcesses()
        switch inspected {
        case .failure(let failure): return .failure(failure)
        case .success(let current):
            guard current == [process] else { return .notRunning }
        }
        guard let app = NSRunningApplication(processIdentifier: process.pid),
              !app.isTerminated,
              app.bundleIdentifier == Self.mainBundleIdentifier,
              let exe = app.executableURL?.resolvingSymlinksInPath().standardizedFileURL.path,
              exe == Self.expectedExecutablePath else { return .failure(.windowMetadataUnavailable) }
        guard let descriptors = CoreGraphicsWindowReader.descriptors(ownerPID: process.pid) else {
            return .failure(.windowMetadataUnavailable)
        }
        return .observed(WindowMetadataClassifier.snapshot(
            appIsHidden: app.isHidden,
            appIsActive: app.isActive,
            windows: descriptors,
            ownerPID: process.pid,
            frontmostPID: NSWorkspace.shared.frontmostApplication?.processIdentifier
        ))
    }

    /// Explicit new-instance launch with minimal proxy settings. Refuses on failed inspection
    /// and when any main process exists. The helper is timed and cleaned as a process group.
    func launchChatGPT(proxy: ProxyConfig) async -> LaunchOutcome {
        expectedActionProxy = proxy
        let inspected = await runningProcesses()
        // Final synchronous gate after the last suspension point before requesting `open`.
        guard readSystemProxy() == proxy, NSWorkspace.shared.runningApplications.allSatisfy({ app in
            app.isTerminated || app.bundleIdentifier != Self.mainBundleIdentifier
        }) else {
            return LaunchOutcome(ok: false, message: "启动前系统代理或进程状态已变化，已取消启动。")
        }
        switch inspected {
        case .failure(let failure):
            return LaunchOutcome(ok: false, message: "无法确认 ChatGPT 是否在运行（\(failure.safeLabel)），已取消启动。")
        case .success(let processes):
            guard processes.isEmpty else {
                return LaunchOutcome(ok: false, message: "检测到 ChatGPT 已在运行，已取消重复启动。")
            }
        }
        let openArguments = [
            "-n", "-a", Self.appPath,
            "--env", "NODE_USE_ENV_PROXY=1",
            "--env", "HTTPS_PROXY=\(proxy.url)",
            "--env", "HTTP_PROXY=\(proxy.url)",
            "--env", "NO_PROXY=localhost,127.0.0.1,::1"
        ]
        // Re-check both proxy and unique absence inside the helper task immediately before
        // posix_spawn. No approval or earlier observation is trusted across this hop.
        let outcome = await Task.detached(priority: .userInitiated) { () -> LaunchOutcome in
            let noMainProcess = NSWorkspace.shared.runningApplications.allSatisfy { app in
                app.isTerminated || app.bundleIdentifier != Self.mainBundleIdentifier
            }
            guard Self.readSystemProxySnapshot() == proxy, noMainProcess else {
                return LaunchOutcome(ok: false, message: "启动前系统代理或进程状态已变化，已取消启动。")
            }
            let result = Shell.execute("/usr/bin/open", openArguments, timeout: 15, outputLimit: 64 << 10)
            if result.termination == .timedOut {
                return LaunchOutcome(ok: false, message: "启动命令超时，已终止并清理本次启动子进程。")
            }
            if result.termination != .exited || result.status != 0 {
                return LaunchOutcome(ok: false, message: "系统未能完成启动请求，请稍后重试。")
            }
            return LaunchOutcome(ok: true, message: "")
        }.value
        return outcome
    }

    func pause(_ milliseconds: UInt64) async {
        try? await Task.sleep(nanoseconds: milliseconds * 1_000_000)
    }

    func autoExit() {
        NSApp.terminate(nil)
    }
}

// MARK: - Launcher state machine

@MainActor
final class LauncherModel: ObservableObject {
    @Published var phase: LaunchPhase = .working
    @Published var headline: String = "正在检查启动环境"
    @Published var detail: String = "读取 macOS 当前系统代理…"
    @Published var proxyLabel: String = "检测中…"
    @Published var progress: Double = 0.12
    @Published var isWorking: Bool = true
    @Published var showRestartConfirmation: Bool = false
    @Published var confirmationMessage: String = ""
    /// Published for observability/tests; existing visual style and text cards are unchanged.
    @Published private(set) var diagnosis: NetworkDiagnosis = .notChecked
    /// Non-nil only while automatic waking could not be confirmed. Existing failure styling
    /// and window geometry stay unchanged; the bottom actions become the two manual choices.
    @Published private(set) var wakeRecoveryReason: WakeRecoveryReason?
    @Published private(set) var manualActionInProgress = false

    private let driver: any LauncherDriver
    private var operationInProgress = false
    private var confirmationContinuation: CheckedContinuation<Bool, Never>?
    private var pendingRestart: RestartApproval?
    private var verifiedRunning: VerifiedRunningProcess?
    private var recoveryTarget: VerifiedRunningProcess?
    private var launchAttempts = 0
    private var successPresentationGeneration = 0

    private let maxStateIterations = 10
    private let maxLaunchAttempts = 2
    private let launchWaitMilliseconds = 8_000
    private let launchPollMilliseconds = 200
    private let terminateWaitPolls = 15
    private let maxAutomaticWakeRequests = 2
    private let wakeSettleMilliseconds: UInt64 = 700
    private let reusedSuccessDwellMilliseconds: UInt64 = 700
    private let newLaunchSuccessDwellMilliseconds: UInt64 = 1_300

    var showsWakeRecoveryActions: Bool { wakeRecoveryReason != nil }

    init(driver: (any LauncherDriver)? = nil) {
        self.driver = driver ?? SystemLauncherDriver()
    }

    private func pause(_ milliseconds: UInt64) async {
        await driver.pause(milliseconds)
    }

    private func fail(_ title: String, _ message: String, diagnosis newDiagnosis: NetworkDiagnosis? = nil) {
        verifiedRunning = nil
        recoveryTarget = nil
        wakeRecoveryReason = nil
        successPresentationGeneration += 1
        phase = .failure
        headline = title
        detail = message
        progress = 1
        isWorking = false
        if let newDiagnosis { diagnosis = newDiagnosis }
    }

    private func failProcessInspection(_ failure: RuntimeCheckFailure, operation: String) {
        fail(
            "无法确认 ChatGPT 运行状态，未执行操作",
            "\(operation)时系统检查失败（\(failure.safeLabel)）。\n检查失败不等于 ChatGPT 未运行，也不等于代理环境不匹配；为避免误启动或误杀，本次没有启动、退出或激活任何进程。\n请稍后重新连接。",
            diagnosis: .indeterminate(failure.safeLabel)
        )
    }

    private func failSystemProxyClosed() async {
        proxyLabel = "已关闭"
        switch await driver.runningProcesses() {
        case .failure(let failure):
            fail(
                "系统代理已关闭，进程状态未确认",
                "系统代理当前未开启；同时进程检查失败（\(failure.safeLabel)）。\n没有启动、退出或激活任何进程，不能断言 ChatGPT 是否仍在运行。\n请先在代理软件中启用“系统代理”，然后再点「重新连接」。",
                diagnosis: .systemProxyClosed
            )
        case .success(let running):
            if !running.isEmpty {
                fail(
                    "系统代理已关闭",
                    "系统代理已关闭，旧的探测结果已作废。\n没有关闭或重启正在运行的 ChatGPT，当前会话未被中断。\n请重新启用系统代理，然后再点「重新连接」。",
                    diagnosis: .systemProxyClosed
                )
            } else {
                fail(
                    "系统代理已关闭",
                    "系统代理已关闭，旧的探测结果已作废，未启动 ChatGPT。\n请先在代理软件中启用“系统代理”，然后再点「重新连接」。\n如果只开启了 SOCKS 或 TUN，Codex Link 无法代为设置普通代理。",
                    diagnosis: .systemProxyClosed
                )
            }
        }
    }

    private func askRestartConfirmation(proxy: ProxyConfig, process: ChatGPTProcess, probe: ProbeOutcome) async -> Bool {
        pendingRestart = RestartApproval(proxy: proxy, process: process)
        confirmationMessage = "当前 ChatGPT（PID \(process.pid)）正在使用旧代理，或没有带上代理参数。\n新的系统代理 \(proxy.url) 已探测可用，但重启会结束当前正在运行的会话。"
        phase = .working
        isWorking = true
        headline = "需要重启 ChatGPT"
        detail = "\(probe.detail)。在你确认之前，不会关闭或打断当前会话。"
        progress = 0.56
        showRestartConfirmation = true
        return await withCheckedContinuation { continuation in
            confirmationContinuation = continuation
        }
    }

    func answerRestartConfirmation(_ approved: Bool) {
        guard showRestartConfirmation else { return }
        showRestartConfirmation = false
        let continuation = confirmationContinuation
        confirmationContinuation = nil
        continuation?.resume(returning: approved)
    }

    /// Success-screen action. Like every manual action it is single-flight, revalidates the
    /// original identity/proxy/environment, and then verifies real foreground visibility.
    func openChatGPT() {
        guard wakeRecoveryReason == nil, let verified = verifiedRunning, !manualActionInProgress else { return }
        manualActionInProgress = true
        // Invalidate any automatic success-dwell exit already in flight.
        successPresentationGeneration += 1
        Task { [weak self] in
            await self?.performManualShow(target: verified)
        }
    }

    /// Recovery button. A double click cannot send a second window request while one manual
    /// action is in flight. Each new explicit click performs one fresh bounded request.
    func retryShowWindow() {
        guard wakeRecoveryReason != nil, let target = recoveryTarget, !manualActionInProgress else { return }
        manualActionInProgress = true
        successPresentationGeneration += 1
        Task { [weak self] in
            await self?.performManualShow(target: target)
        }
    }

    /// Recovery button: close Codex Link only. It never quits/terminates/restarts ChatGPT.
    /// Read-only identity/proxy checks are refreshed first, but their outcome never traps the
    /// user inside this helper or turns this into a process-control action.
    func exitDirectly() {
        guard wakeRecoveryReason != nil, !manualActionInProgress else { return }
        manualActionInProgress = true
        successPresentationGeneration += 1
        isWorking = true
        headline = "正在退出 Codex Link"
        detail = "仅关闭本助手；不会退出、重启或激活 ChatGPT。"
        let target = recoveryTarget
        Task { [weak self] in
            guard let self else { return }
            if let target, self.driver.readSystemProxy() == target.proxy {
                // Identity/proxy recheck is optional and read-only. Exiting this helper never
                // needs the target's environment and never acts on the target process.
                _ = await self.driver.runningProcesses()
                _ = self.driver.peekSystemProxy()
            } else {
                _ = self.driver.readSystemProxy()
            }
            self.driver.autoExit()
        }
    }

    func openWeb() {
        if let url = URL(string: "https://chatgpt.com/codex") {
            NSWorkspace.shared.open(url)
        }
    }

    private func recoveryReason(for state: WindowVisibilityState) -> WakeRecoveryReason? {
        switch state {
        case .visibleForeground: return nil
        case .visibleBackground: return .userSwitchedAway
        case .hidden: return .hidden
        case .minimizedOrOffscreen: return .minimizedOrOffscreen
        case .noWindow: return .noMainWindow
        }
    }

    private func presentWakeRecovery(
        _ reason: WakeRecoveryReason,
        process: ChatGPTProcess,
        proxy: ProxyConfig,
        snapshot: WindowSnapshot? = nil,
        failure: RuntimeCheckFailure? = nil,
        manualMessage: String? = nil
    ) {
        verifiedRunning = nil
        recoveryTarget = VerifiedRunningProcess(process: process, proxy: proxy)
        wakeRecoveryReason = reason
        successPresentationGeneration += 1
        phase = .failure
        progress = 1
        isWorking = false
        manualActionInProgress = false
        headline = reason.headline
        let phenomenon = manualMessage ?? reason.explanation(snapshot: snapshot, failure: failure)
        detail = (phenomenon.hasSuffix("。") ? phenomenon : phenomenon + "。") + reason.guidance
    }

    private func finishWakeSuccess(
        process: ChatGPTProcess,
        proxy: ProxyConfig,
        reused: Bool,
        manual: Bool,
        probe: ProbeOutcome?
    ) async {
        phase = .success
        progress = 1
        isWorking = false
        successPresentationGeneration += 1
        let presentationGeneration = successPresentationGeneration
        verifiedRunning = VerifiedRunningProcess(process: process, proxy: proxy)
        recoveryTarget = nil
        wakeRecoveryReason = nil
        if reused {
            if let probe {
                diagnosis = probe.diagnosis
                detail = "代理探测通过，主窗口已在前台显示。\n若仍等待加载，请以 ChatGPT 界面为准。"
            } else {
                detail = "已重新核验代理与原窗口，主窗口已在前台显示。"
            }
            headline = "ChatGPT 已在运行"
        } else {
            diagnosis = .startedPendingLoad
            headline = "已启动，等待模型加载"
            detail = "已用当前代理启动 ChatGPT，主窗口已在前台显示。\n请以界面出现模型名为加载完成。"
        }
        let dwell = reused ? reusedSuccessDwellMilliseconds : newLaunchSuccessDwellMilliseconds
        await pause(dwell)
        // A manual action started during the automatic dwell invalidates this presentation
        // even if that manual action fails quickly and resets manualActionInProgress to false.
        // Only the still-current success presentation may auto-exit; an explicit manual success
        // owns its own exit call.
        if manual {
            driver.autoExit()
        } else if presentationGeneration == successPresentationGeneration,
                  !manualActionInProgress,
                  wakeRecoveryReason == nil,
                  phase == .success {
            driver.autoExit()
        }
    }

    private func wakeExisting(_ process: ChatGPTProcess, proxy: ProxyConfig, probe: ProbeOutcome, reused: Bool) async -> FlowDecision {
        verifiedRunning = nil
        recoveryTarget = nil
        wakeRecoveryReason = nil
        guard driver.readSystemProxy() == proxy else { return .recheck }
        let beforeResult = await driver.runningProcesses()
        guard driver.peekSystemProxy() == proxy else { return .recheck }
        let before: [ChatGPTProcess]
        switch beforeResult {
        case .failure(let failure): failProcessInspection(failure, operation: "唤醒前复核进程"); return .finished
        case .success(let value): before = value
        }
        guard before == [process] else { return .recheck }
        let envBefore = await driver.hasExpectedProxyEnvironment(for: process, proxy: proxy)
        guard driver.peekSystemProxy() == proxy else { return .recheck }
        if case .failure(let failure) = envBefore { failProcessInspection(failure, operation: "唤醒前核对代理环境"); return .finished }
        guard envBefore == .matched else { return .recheck }

        for requestNumber in 1...maxAutomaticWakeRequests {
            // Retries are bounded and fully revalidated. The initial request was just verified.
            if requestNumber > 1 {
                guard driver.readSystemProxy() == proxy else { return .recheck }
                let retryProcess = await driver.runningProcesses()
                guard driver.peekSystemProxy() == proxy else { return .recheck }
                switch retryProcess {
                case .failure(let failure): failProcessInspection(failure, operation: "重新显示前复核进程"); return .finished
                case .success(let current): guard current == [process] else { return .recheck }
                }
                let retryEnvironment = await driver.hasExpectedProxyEnvironment(for: process, proxy: proxy)
                guard driver.peekSystemProxy() == proxy else { return .recheck }
                if case .failure(let failure) = retryEnvironment { failProcessInspection(failure, operation: "重新显示前核对代理环境"); return .finished }
                guard retryEnvironment == .matched else { return .recheck }
            }

            progress = reused ? 0.80 : 0.90
            driver.bindExpectedProxy(proxy)
            if requestNumber == 1 {
                headline = "正在唤醒 ChatGPT"
                detail = "代理与进程核验通过，正在请求原实例显示窗口…"
                let activation = await driver.activate(process)
                guard driver.peekSystemProxy() == proxy else { return .recheck }
                switch activation {
                case .unavailable(let failure):
                    failProcessInspection(failure, operation: "激活窗口前复核")
                    return .finished
                case .finished(true), .finished(false):
                    // Return values only acknowledge that a request was sent/allowed. Even false
                    // can coincide with real visibility; always inspect public metadata below.
                    break
                }
            } else {
                // First activate produced no visible main window and the user did not switch
                // to a third app. Use the public PID-targeted reopen event exactly once.
                headline = "正在请原实例重新显示窗口"
                detail = "首次请求后仍未见主窗口，正在请原实例重新显示窗口…"
                let reopened = await driver.requestReopen(process)
                guard driver.peekSystemProxy() == proxy else { return .recheck }
                switch reopened {
                case .requested, .skippedAlreadyVisible:
                    break
                case .skippedUserSwitchedAway:
                    presentWakeRecovery(.userSwitchedAway, process: process, proxy: proxy)
                    return .finished
                case .skippedProxyChanged:
                    return .recheck
                case .skippedNotRunning:
                    return .recheck
                case .failed:
                    presentWakeRecovery(.reopenFailed, process: process, proxy: proxy)
                    return .finished
                }
            }
            await pause(wakeSettleMilliseconds)

            // Async activation and settling can hide exit, replacement, proxy switch or failed reads.
            guard driver.readSystemProxy() == proxy else { return .recheck }
            let afterResult = await driver.runningProcesses()
            guard driver.peekSystemProxy() == proxy else { return .recheck }
            let after: [ChatGPTProcess]
            switch afterResult {
            case .failure(let failure): failProcessInspection(failure, operation: "唤醒后复核进程"); return .finished
            case .success(let value): after = value
            }
            guard after == [process] else { return .recheck }
            let envAfter = await driver.hasExpectedProxyEnvironment(for: process, proxy: proxy)
            guard driver.peekSystemProxy() == proxy else { return .recheck }
            if case .failure(let failure) = envAfter { failProcessInspection(failure, operation: "唤醒后核对代理环境"); return .finished }
            guard envAfter == .matched else { return .recheck }

            // Never infer success from activate()/reopen return values. Observe public metadata
            // as the final state evidence; production also rechecks exact process identity.
            let observation = await driver.windowVisibility(for: process)
            guard driver.peekSystemProxy() == proxy else { return .recheck }
            switch observation {
            case .notRunning:
                return .recheck
            case .failure(let failure):
                presentWakeRecovery(.metadataUnavailable, process: process, proxy: proxy, failure: failure)
                return .finished
            case .observed(let snapshot):
                if let reason = recoveryReason(for: snapshot.visibility) {
                    // If neither target nor this helper owns the foreground, the user has moved
                    // to another app. Stop immediately; never pull focus back automatically.
                    if !snapshot.appIsActive && !snapshot.frontmostIsCodexLink {
                        presentWakeRecovery(.userSwitchedAway, process: process, proxy: proxy, snapshot: snapshot)
                        return .finished
                    }
                    if requestNumber >= maxAutomaticWakeRequests || reason == .userSwitchedAway {
                        presentWakeRecovery(reason, process: process, proxy: proxy, snapshot: snapshot)
                        return .finished
                    }
                    // Alive, no visible main window, no third-app switch: the single allowed
                    // second line is a PID-targeted reopen, never a second activate or open.
                    continue
                }
                await finishWakeSuccess(process: process, proxy: proxy, reused: reused, manual: false, probe: probe)
                return .finished
            }
        }
        // The bounded loop always returns from either request; this is an unreachable safeguard.
        presentWakeRecovery(.reopenFailed, process: process, proxy: proxy)
        return .finished
    }

    /// One explicit manual reveal request. All automatic retry state was cleared before this
    /// is called; this method performs exactly one native request and never reschedules itself.
    private func performManualShow(target: VerifiedRunningProcess) async {
        let process = target.process
        let proxy = target.proxy
        func reject(_ message: String, reason: WakeRecoveryReason = .verificationChanged, snapshot: WindowSnapshot? = nil, failure: RuntimeCheckFailure? = nil) {
            presentWakeRecovery(reason, process: process, proxy: proxy, snapshot: snapshot, failure: failure, manualMessage: message)
        }

        guard driver.readSystemProxy() == proxy else {
            reject("重新核验未通过：系统代理已关闭或切换")
            return
        }
        let beforeResult = await driver.runningProcesses()
        guard driver.peekSystemProxy() == proxy else { reject("重新核验未通过：系统代理已关闭或切换"); return }
        switch beforeResult {
        case .failure(let failure):
            reject("暂时无法确认原 ChatGPT 进程状态", failure: failure); return
        case .success(let before):
            guard before == [process] else { reject("原 ChatGPT 进程已退出或已变化"); return }
        }
        let envBefore = await driver.hasExpectedProxyEnvironment(for: process, proxy: proxy)
        guard driver.peekSystemProxy() == proxy else { reject("重新核验未通过：系统代理已关闭或切换"); return }
        switch envBefore {
        case .failure(let failure): reject("暂时无法核对原进程的代理环境", failure: failure); return
        case .matched: break
        case .mismatch, .notRunning: reject("原进程的代理环境已变化或进程已退出"); return
        }

        phase = .working
        isWorking = true
        progress = 0.90
        headline = "正在重新显示 ChatGPT 窗口"
        detail = "代理与原进程核验通过，正在请求原窗口重新显示…"
        driver.bindExpectedProxy(proxy)
        let activation = await driver.activate(process)
        guard driver.peekSystemProxy() == proxy else { reject("请求期间系统代理已关闭或切换"); return }
        switch activation {
        case .unavailable(let failure):
            reject("暂时无法执行窗口显示请求", failure: failure); return
        case .finished(false):
            // Do not infer failure from the Bool alone; inspect actual public metadata below.
            break
        case .finished(true): break
        }
        await pause(wakeSettleMilliseconds)

        guard driver.peekSystemProxy() == proxy else { reject("等待期间系统代理已关闭或切换"); return }
        let afterResult = await driver.runningProcesses()
        guard driver.peekSystemProxy() == proxy else { reject("等待期间系统代理已关闭或切换"); return }
        switch afterResult {
        case .failure(let failure): reject("暂时无法确认原 ChatGPT 进程状态", failure: failure); return
        case .success(let after): guard after == [process] else { reject("原 ChatGPT 进程已退出或已变化"); return }
        }
        let envAfter = await driver.hasExpectedProxyEnvironment(for: process, proxy: proxy)
        guard driver.peekSystemProxy() == proxy else { reject("等待期间系统代理已关闭或切换"); return }
        switch envAfter {
        case .failure(let failure): reject("暂时无法核对原进程的代理环境", failure: failure); return
        case .matched: break
        case .mismatch, .notRunning: reject("原进程的代理环境已变化或进程已退出"); return
        }
        let observation = await driver.windowVisibility(for: process)
        guard driver.peekSystemProxy() == proxy else { reject("核验窗口期间系统代理已关闭或切换"); return }
        switch observation {
        case .notRunning:
            reject("核验时原 ChatGPT 进程已退出")
        case .failure(let failure):
            reject("暂时无法确认 ChatGPT 主窗口状态", reason: .metadataUnavailable, failure: failure)
        case .observed(let snapshot):
            if let reason = recoveryReason(for: snapshot.visibility) {
                if !snapshot.appIsActive && !snapshot.frontmostIsCodexLink {
                    reject("前台已不是 ChatGPT，已停止自动唤醒", reason: .userSwitchedAway, snapshot: snapshot)
                    return
                }
                if reason == .userSwitchedAway {
                    reject("前台已不是 ChatGPT，已停止自动唤醒", reason: reason, snapshot: snapshot)
                    return
                }
                // The first window observation suspended. Before the second-line reopen,
                // explicitly re-read the exact process and proxy environment and re-check the
                // proxy after every await. A previously matched result is never carried across
                // this observation into requestReopen.
                guard driver.peekSystemProxy() == proxy else { reject("系统代理已关闭或切换"); return }
                let reopenBeforeResult = await driver.runningProcesses()
                guard driver.peekSystemProxy() == proxy else { reject("重新核验：系统代理已关闭或切换"); return }
                switch reopenBeforeResult {
                case .failure(let failure): reject("暂时无法确认原 ChatGPT 进程状态", failure: failure); return
                case .success(let current):
                    guard current == [process] else { reject("原 ChatGPT 进程已退出或已变化"); return }
                }
                let reopenBeforeEnvironment = await driver.hasExpectedProxyEnvironment(for: process, proxy: proxy)
                guard driver.peekSystemProxy() == proxy else { reject("重新核验：系统代理已关闭或切换"); return }
                switch reopenBeforeEnvironment {
                case .failure(let failure): reject("暂时无法核对原进程的代理环境", failure: failure); return
                case .matched: break
                case .mismatch, .notRunning: reject("原进程的代理环境已变化，未请求重新显示"); return
                }
                // Still alive, environment still matches, no visible main window, and the user
                // has not switched to a third app. One explicit manual click may now use the
                // PID-targeted reopen fallback; the driver repeats final synchronous gates.
                headline = "正在请原实例重新显示窗口"
                detail = "首次请求后仍未见主窗口，正在请原实例重新显示窗口…"
                driver.bindExpectedProxy(proxy)
                let reopened = await driver.requestReopen(process)
                guard driver.peekSystemProxy() == proxy else { reject("请求期间系统代理已关闭或切换"); return }
                switch reopened {
                case .requested, .skippedAlreadyVisible: break
                case .skippedUserSwitchedAway:
                    reject("前台已不是 ChatGPT，未发送重新显示请求", reason: .userSwitchedAway); return
                case .skippedProxyChanged:
                    reject("发送前系统代理已关闭或切换"); return
                case .skippedNotRunning:
                    reject("发送前原 ChatGPT 进程已退出或已变化"); return
                case .failed:
                    reject("系统未能请原窗口重新显示", reason: .reopenFailed); return
                }
                await pause(wakeSettleMilliseconds)
                guard driver.peekSystemProxy() == proxy else { reject("等待期间系统代理已关闭或切换"); return }
                let againResult = await driver.runningProcesses()
                guard driver.peekSystemProxy() == proxy else { reject("等待期间系统代理已关闭或切换"); return }
                switch againResult {
                case .failure(let failure): reject("暂时无法确认原 ChatGPT 进程状态", failure: failure); return
                case .success(let again): guard again == [process] else { reject("原 ChatGPT 进程已退出或已变化"); return }
                }
                let envAgain = await driver.hasExpectedProxyEnvironment(for: process, proxy: proxy)
                guard driver.peekSystemProxy() == proxy else { reject("等待期间系统代理已关闭或切换"); return }
                switch envAgain {
                case .failure(let failure): reject("暂时无法核对原进程的代理环境", failure: failure); return
                case .matched: break
                case .mismatch, .notRunning: reject("原进程的代理环境已变化或进程已退出"); return
                }
                let finalObservation = await driver.windowVisibility(for: process)
                guard driver.peekSystemProxy() == proxy else { reject("核验窗口期间系统代理已关闭或切换"); return }
                switch finalObservation {
                case .notRunning:
                    reject("核验时原 ChatGPT 进程已退出")
                case .failure(let failure):
                    reject("暂时无法确认 ChatGPT 主窗口状态", reason: .metadataUnavailable, failure: failure)
                case .observed(let finalSnapshot):
                    if let finalReason = recoveryReason(for: finalSnapshot.visibility) {
                        let effective = (!finalSnapshot.appIsActive && !finalSnapshot.frontmostIsCodexLink)
                            ? WakeRecoveryReason.userSwitchedAway : finalReason
                        let message: String
                        if effective == .userSwitchedAway {
                            message = "前台已不是 ChatGPT，已停止自动唤醒"
                        } else if finalSnapshot.ignoredSmallWindowCount > 0 && finalSnapshot.mainWindowCount == 0 {
                            message = "仍只发现小浮窗，未确认主窗口"
                        } else {
                            message = "仍未能确认主窗口已显示在前台"
                        }
                        reject(message, reason: effective, snapshot: finalSnapshot)
                    } else {
                        await finishWakeSuccess(process: process, proxy: proxy, reused: true, manual: true, probe: nil)
                    }
                }
            } else {
                await finishWakeSuccess(process: process, proxy: proxy, reused: true, manual: true, probe: nil)
            }
        }
    }

    private func awaitLaunchedProcess(proxy: ProxyConfig) async -> LaunchWatchResult {
        let maxPolls = max(1, launchWaitMilliseconds / launchPollMilliseconds + 1)
        var sawProcess = false
        for poll in 0..<maxPolls {
            if driver.readSystemProxy() != proxy { return .stateChanged }
            let processResult = await driver.runningProcesses()
            guard driver.peekSystemProxy() == proxy else { return .stateChanged }
            let processes: [ChatGPTProcess]
            switch processResult {
            case .failure(let failure): return .inspectionFailed(failure)
            case .success(let value): processes = value
            }
            if processes.count > 1 { return .multipleProcesses }
            if let process = processes.first {
                sawProcess = true
                let environment = await driver.hasExpectedProxyEnvironment(for: process, proxy: proxy)
                guard driver.peekSystemProxy() == proxy else { return .stateChanged }
                switch environment {
                case .failure(let failure): return .inspectionFailed(failure)
                case .matched: return .matched(process)
                case .mismatch, .notRunning: break
                }
            } else if sawProcess {
                return .exitedBeforeReady
            }
            if poll < maxPolls - 1 { await pause(UInt64(launchPollMilliseconds)) }
        }
        if driver.readSystemProxy() != proxy { return .stateChanged }
        let finalResult = await driver.runningProcesses()
        guard driver.peekSystemProxy() == proxy else { return .stateChanged }
        let finalProcesses: [ChatGPTProcess]
        switch finalResult {
        case .failure(let failure): return .inspectionFailed(failure)
        case .success(let value): finalProcesses = value
        }
        if finalProcesses.count > 1 { return .multipleProcesses }
        if let process = finalProcesses.first {
            let environment = await driver.hasExpectedProxyEnvironment(for: process, proxy: proxy)
            guard driver.peekSystemProxy() == proxy else { return .stateChanged }
            switch environment {
            case .failure(let failure): return .inspectionFailed(failure)
            case .matched: return .matched(process)
            case .mismatch, .notRunning: return .environmentMismatch
            }
        }
        return sawProcess ? .exitedBeforeReady : .timedOut
    }

    private func launchAndWake(proxy: ProxyConfig, probe: ProbeOutcome) async -> FlowDecision {
        verifiedRunning = nil
        guard driver.readSystemProxy() == proxy else { return .recheck }
        let existingResult = await driver.runningProcesses()
        // The process query suspends. Proxy may have closed/switched by the time it returns.
        guard driver.peekSystemProxy() == proxy else { return .recheck }
        let existing: [ChatGPTProcess]
        switch existingResult {
        case .failure(let failure): failProcessInspection(failure, operation: "启动前确认无现有进程"); return .finished
        case .success(let value): existing = value
        }
        guard existing.isEmpty else { return .recheck }
        guard launchAttempts < maxLaunchAttempts else {
            fail("启动未稳定，已停止重试", "本次连接已尝试启动 \(launchAttempts) 次，ChatGPT 进程未能保持就绪。\n为避免反复拉起进程，已停止自动重试；没有关闭或重启其他正在运行的进程。请稍后再点「重新连接」。")
            return .finished
        }
        launchAttempts += 1
        progress = 0.74
        headline = "正在启动 ChatGPT"
        detail = "代理核验通过，ChatGPT 未运行；正在启动新实例…"
        driver.bindExpectedProxy(proxy)
        let launch = await driver.launchChatGPT(proxy: proxy)
        guard driver.peekSystemProxy() == proxy else { return .recheck }
        guard launch.ok else {
            fail("启动 ChatGPT 失败", "系统返回错误：\(launch.message)")
            return .finished
        }

        switch await awaitLaunchedProcess(proxy: proxy) {
        case .matched(let process):
            return await wakeExisting(process, proxy: proxy, probe: probe, reused: false)
        case .stateChanged, .exitedBeforeReady, .environmentMismatch:
            return .recheck
        case .multipleProcesses:
            fail("检测到多个 ChatGPT 主进程", "启动后出现多个符合条件的主进程，为避免操作错对象，没有唤醒、关闭或重启任何进程。\n请手动只保留一个 ChatGPT 后重试。")
            return .finished
        case .timedOut:
            fail("启动超时，未唤醒 ChatGPT", "已等待约 \(launchWaitMilliseconds / 1000) 秒，仍未检测到符合 bundle ID、可执行文件路径、PID 与启动时间要求的主进程。\n没有显示成功，也没有切换到旧进程；请稍后重新连接。")
            return .finished
        case .inspectionFailed(let failure):
            failProcessInspection(failure, operation: "启动后核对进程")
            return .finished
        }
    }

    private func restartConfirmed(process: ChatGPTProcess, proxy: ProxyConfig, probe: ProbeOutcome) async -> FlowDecision {
        verifiedRunning = nil
        guard driver.readSystemProxy() == proxy else { return .recheck }
        let beforeResult = await driver.runningProcesses()
        guard driver.peekSystemProxy() == proxy else { return .recheck }
        let before: [ChatGPTProcess]
        switch beforeResult {
        case .failure(let failure): failProcessInspection(failure, operation: "退出前复核进程"); return .finished
        case .success(let value): before = value
        }
        guard before == [process] else { return .recheck }

        progress = 0.64
        headline = "正在重启 ChatGPT"
        detail = "代理与进程身份复核一致，正在正常退出旧会话…"
        driver.bindExpectedProxy(proxy)
        let termination = await driver.terminate(process)
        // A proxy change observed during the final identity read invalidates the approval
        // before any signal is sent. No launch may happen from this stale branch.
        guard driver.peekSystemProxy() == proxy else { return .recheck }
        switch termination {
        case .sent: break
        case .notRunning, .proxyChanged: return .recheck
        case .failure(let failure): failProcessInspection(failure, operation: "发送退出信号前复核"); return .finished
        }

        var exited = false
        for _ in 0..<terminateWaitPolls {
            await pause(1000)
            guard driver.peekSystemProxy() == proxy else { return .recheck }
            let runningResult = await driver.runningProcesses()
            guard driver.peekSystemProxy() == proxy else { return .recheck }
            let running: [ChatGPTProcess]
            switch runningResult {
            case .failure(let failure): failProcessInspection(failure, operation: "等待旧进程退出时检查进程"); return .finished
            case .success(let value): running = value
            }
            if !running.contains(process) { exited = true; break }
        }
        guard exited else {
            fail("ChatGPT 没有按时退出", "已等待约 \(terminateWaitPolls) 秒。没有再发送强制信号；请手动按 ⌘Q 退出 ChatGPT，然后再点「重新连接」。")
            return .finished
        }
        await pause(500)

        // Before launching: old process gone, no replacement, proxy unchanged.
        guard driver.readSystemProxy() == proxy else { return .recheck }
        let nowResult = await driver.runningProcesses()
        guard driver.peekSystemProxy() == proxy else { return .recheck }
        let now: [ChatGPTProcess]
        switch nowResult {
        case .failure(let failure): failProcessInspection(failure, operation: "确认旧进程退出后状态"); return .finished
        case .success(let value): now = value
        }
        guard now.isEmpty else { return .recheck }
        return await launchAndWake(proxy: proxy, probe: probe)
    }

    func connect() async {
        guard !operationInProgress, !manualActionInProgress else { return }
        operationInProgress = true
        defer { operationInProgress = false }

        verifiedRunning = nil
        recoveryTarget = nil
        wakeRecoveryReason = nil
        manualActionInProgress = false
        launchAttempts = 0
        isWorking = true
        phase = .working
        headline = "正在检查启动环境"
        detail = "读取 macOS 当前系统代理…"
        progress = 0.12
        showRestartConfirmation = false
        pendingRestart = nil
        diagnosis = .notChecked

        guard FileManager.default.fileExists(atPath: SystemLauncherDriver.appExecutable) else {
            proxyLabel = "未安装"
            fail("没有找到 ChatGPT", "请确认 ChatGPT 桌面端安装在「应用程序」文件夹中。")
            return
        }

        var approvedRestart: RestartApproval?
        var iterations = 0

        while iterations < maxStateIterations {
            iterations += 1
            isWorking = true
            phase = .working
            verifiedRunning = nil

            guard let proxy = driver.readSystemProxy() else {
                approvedRestart = nil
                pendingRestart = nil
                await failSystemProxyClosed()
                return
            }
            if let approval = approvedRestart, approval.proxy != proxy {
                approvedRestart = nil
                pendingRestart = nil
            }
            proxyLabel = proxy.url
            await pause(180)
            guard driver.readSystemProxy() == proxy else {
                approvedRestart = nil
                pendingRestart = nil
                continue
            }

            progress = 0.30
            headline = "正在探测当前代理"
            detail = "检查当前系统代理 \(proxy.url) 到 ChatGPT 的 HTTPS 链路…"
            let probe = await driver.probeProxy(proxy)

            // The probe is async: always re-read proxy before judging either outcome.
            guard let proxyAfterProbe = driver.readSystemProxy() else {
                approvedRestart = nil
                pendingRestart = nil
                await failSystemProxyClosed()
                return
            }
            guard proxyAfterProbe == proxy else {
                approvedRestart = nil
                pendingRestart = nil
                proxyLabel = proxyAfterProbe.url
                progress = 0.24
                headline = "代理已切换，重新探测"
                detail = "系统代理已从 \(proxy.url) 切换为 \(proxyAfterProbe.url)，刚才的探测结果已作废，正在按新代理重新检查…"
                await pause(180)
                continue
            }

            let processesResult = await driver.runningProcesses()
            // Process inspection suspends independently of the probe. Re-observe proxy before
            // using even a failure result; a stale failure must not decide the new state.
            guard driver.peekSystemProxy() == proxy else {
                approvedRestart = nil
                pendingRestart = nil
                continue
            }
            let processes: [ChatGPTProcess]
            switch processesResult {
            case .failure(let failure): failProcessInspection(failure, operation: "探测后检查 ChatGPT 进程"); return
            case .success(let value): processes = value
            }
            guard probe.ok else {
                approvedRestart = nil
                pendingRestart = nil
                if processes.isEmpty {
                    fail("当前代理暂不可用，ChatGPT 未启动", "\(probe.detail)。\n请检查代理软件是否已连接、节点是否可用，然后再点「重新连接」。", diagnosis: probe.diagnosis)
                } else {
                    fail("当前代理暂不可用，已保留 ChatGPT", "\(probe.detail)。\n没有关闭或重启正在运行的 ChatGPT，当前会话未被中断。\n请检查新代理是否就绪，然后再点「重新连接」。", diagnosis: probe.diagnosis)
                }
                return
            }

            progress = 0.50
            if processes.count > 1 {
                approvedRestart = nil
                pendingRestart = nil
                fail("检测到多个 ChatGPT 主进程", "识别到多个符合 bundle ID 与可执行文件路径的主进程，无法确定应当操作哪一个。\n为安全起见没有唤醒、关闭或重启任何进程，请手动只保留一个 ChatGPT 后重试。")
                return
            }

            if let process = processes.first {
                let environment = await driver.hasExpectedProxyEnvironment(for: process, proxy: proxy)
                guard driver.peekSystemProxy() == proxy else {
                    approvedRestart = nil
                    pendingRestart = nil
                    continue
                }
                if case .failure(let failure) = environment {
                    failProcessInspection(failure, operation: "探测后核对代理环境")
                    return
                }
                if environment == .matched {
                    approvedRestart = nil
                    pendingRestart = nil
                    progress = reusedProgressStart()
                    headline = "代理探测通过"
                    detail = "ChatGPT（PID \(process.pid)）已经使用当前系统代理，正在复核并切换到现有窗口…"
                    let decision = await wakeExisting(process, proxy: proxy, probe: probe, reused: true)
                    if decision == .finished { return }
                    continue
                }
                if environment == .notRunning {
                    approvedRestart = nil
                    pendingRestart = nil
                    continue
                }

                guard driver.readSystemProxy() == proxy else {
                    approvedRestart = nil
                    pendingRestart = nil
                    continue
                }
                let currentResult = await driver.runningProcesses()
                guard driver.peekSystemProxy() == proxy else {
                    approvedRestart = nil
                    pendingRestart = nil
                    continue
                }
                let current: [ChatGPTProcess]
                switch currentResult {
                case .failure(let failure): failProcessInspection(failure, operation: "确认重启确认框绑定对象"); return
                case .success(let value): current = value
                }
                guard current == [process] else {
                    approvedRestart = nil
                    pendingRestart = nil
                    continue
                }
                let currentSnapshot = RestartApproval(proxy: proxy, process: process)
                if approvedRestart == currentSnapshot {
                    approvedRestart = nil
                    pendingRestart = nil
                    let decision = await restartConfirmed(process: process, proxy: proxy, probe: probe)
                    if decision == .finished { return }
                    continue
                }

                approvedRestart = nil
                let approved = await askRestartConfirmation(proxy: proxy, process: process, probe: probe)
                guard approved else {
                    approvedRestart = nil
                    pendingRestart = nil
                    verifiedRunning = nil
                    phase = .cancelled
                    isWorking = false
                    progress = 1
                    headline = "已取消，ChatGPT 保持不变"
                    detail = "没有关闭或重启当前会话。\n新代理 \(proxy.url) 已探测可用，需要时再点「重新连接」。"
                    return
                }
                approvedRestart = currentSnapshot
                pendingRestart = nil
                continue
            }

            approvedRestart = nil
            pendingRestart = nil
            let decision = await launchAndWake(proxy: proxy, probe: probe)
            if decision == .finished { return }
        }

        fail("状态持续变化，已停止操作", "操作期间系统代理或 ChatGPT 状态多次变化，已达到安全重试上限。\n没有继续重试，也没有显示成功；当前进程未被额外中断，请稍后重新连接。")
    }

    private func reusedProgressStart() -> Double { 0.66 }
}
