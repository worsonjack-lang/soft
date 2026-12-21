import Foundation
import SwiftUI
import Darwin
import Carbon

// Isolated in-memory launcher driver. It never invokes NSWorkspace, pgrep, kill, open,
// URLSession or NSApp. Synthetic environment strings exist only inside this mock and are
// used solely for equality checks; the real launcher driver returns only a Bool.
@MainActor
final class MockLauncherDriver: LauncherDriver {
    struct Running {
        let info: ChatGPTProcess
        var environment: String
    }

    var proxy: ProxyConfig?
    var processes: [Running] = []
    var probeOutcomes: [String: ProbeOutcome] = [:]
    var readProxyCalls = 0
    var probeCalls: [ProxyConfig] = []
    var environmentCheckCount = 0
    var terminateCalls: [ChatGPTProcess] = []
    var activateCalls: [ChatGPTProcess] = []
    var launchCalls: [ProxyConfig] = []
    var autoExitCount = 0
    var pauseCount = 0
    var events: [String] = []
    var nextPID: Int32 = 9001
    var processQueryCount = 0
    var processResultOverride: ProcessQueryResult?
    var environmentResultOverride: EnvironmentCheckResult?
    var terminateOutcomeOverride: TerminationOutcome?
    var launchOutcomeOverride: LaunchOutcome?
    var boundProxies: [ProxyConfig] = []
    /// Optional real, bounded helper process awaited from this async driver method. Used
    /// only to check MainActor responsiveness; it never invokes the launcher.
    var slowProcessQueryAt: Int?
    var slowProcessQuerySeconds: Double = 0.25
    var slowHelperTermination: Shell.Termination?
    var windowState: WindowObservationResult = .observed(.foreground)
    var windowAfterActivate: WindowObservationResult?
    var windowObservationCount = 0
    var unhideCalls: [ChatGPTProcess] = []
    /// Reproduces real AppKit observation: unhide() may return false while activate still works.
    var unhideReturnValue = false
    var activationResultOverride: ActivationOutcome?
    var pauseDurations: [UInt64] = []
    /// Test-only real suspension for the automatic success-dwell pause after a window
    /// observation. Lets a manual action start while the old auto-exit is still in flight.
    var dwellSuspensionNanoseconds: UInt64?
    var reopenCalls: [ChatGPTProcess] = []
    var reopenOutcomeOverride: ReopenOutcome?
    var windowAfterReopen: WindowObservationResult?

    // Race injection points. Tests may mutate simulated state "while" an operation is pending.
    var onProbe: ((MockLauncherDriver, ProxyConfig) -> Void)?
    var onLaunch: ((MockLauncherDriver, ChatGPTProcess) -> Void)?
    var onActivate: ((MockLauncherDriver, ChatGPTProcess) -> Void)?
    var onTerminate: ((MockLauncherDriver, ChatGPTProcess) -> Void)?
    var onEnvironmentCheck: ((MockLauncherDriver, Int) -> Void)?
    var onReadProxy: ((MockLauncherDriver, Int) -> Void)?
    var onPause: ((MockLauncherDriver, Int) -> Void)?
    var onProcessQuery: ((MockLauncherDriver, Int) -> Void)?
    var onWindowObservation: ((MockLauncherDriver, Int) -> Void)?
    var onReopen: ((MockLauncherDriver, ChatGPTProcess, Int) -> Void)?

    var openChatGPTCount: Int { activateCalls.count }

    init(proxy: ProxyConfig?, processes: [Running] = [], probeOutcomes: [String: ProbeOutcome] = [:]) {
        self.proxy = proxy
        self.processes = processes
        self.probeOutcomes = probeOutcomes
    }

    static func expectedEnvironment(for proxy: ProxyConfig) -> String {
        "PATH=/usr/bin NODE_USE_ENV_PROXY=1 HTTPS_PROXY=\(proxy.url) HTTP_PROXY=\(proxy.url) NO_PROXY=localhost,127.0.0.1,::1 HOME=/Users/simulator"
    }

    func running(_ info: ChatGPTProcess, environment: String) -> Running {
        Running(info: info, environment: environment)
    }

    func expected(_ info: ChatGPTProcess, proxy: ProxyConfig) -> Running {
        Running(info: info, environment: Self.expectedEnvironment(for: proxy))
    }

    func wrong(_ info: ChatGPTProcess) -> Running {
        Running(info: info, environment: "HTTPS_PROXY=http://127.0.0.1:9999 (simulated old proxy)")
    }

    func readSystemProxy() -> ProxyConfig? {
        readProxyCalls += 1
        onReadProxy?(self, readProxyCalls)
        events.append("readProxy:\(proxy?.url ?? "closed")")
        return proxy
    }

    /// Silent observation for newly added post-await guards. Legacy tests inject proxy
    /// changes at the original scripted `readSystemProxy` observations only.
    func peekSystemProxy() -> ProxyConfig? { proxy }

    func bindExpectedProxy(_ proxy: ProxyConfig) {
        boundProxies.append(proxy)
    }

    func probeProxy(_ proxy: ProxyConfig) async -> ProbeOutcome {
        probeCalls.append(proxy)
        events.append("probe:\(proxy.url)")
        onProbe?(self, proxy)
        if let configured = probeOutcomes[proxy.url] { return configured }
        return ProbeOutcome(ok: true, detail: "HTTP 401，模拟链路可达")
    }

    func runningProcesses() async -> ProcessQueryResult {
        processQueryCount += 1
        onProcessQuery?(self, processQueryCount)
        if processQueryCount == slowProcessQueryAt {
            let seconds = String(format: "%.3f", slowProcessQuerySeconds)
            let result = await Task.detached(priority: .userInitiated) {
                Shell.execute("/bin/sleep", [seconds], timeout: 2)
            }.value
            slowHelperTermination = result.termination
        }
        if let configured = processResultOverride { return configured }
        return .success(processes.map(\.info).sorted { $0.pid < $1.pid })
    }

    func hasExpectedProxyEnvironment(for process: ChatGPTProcess, proxy: ProxyConfig) async -> EnvironmentCheckResult {
        environmentCheckCount += 1
        onEnvironmentCheck?(self, environmentCheckCount)
        if let configured = environmentResultOverride { return configured }
        guard let entry = processes.first(where: { $0.info == process }) else { return .notRunning }
        return entry.environment == Self.expectedEnvironment(for: proxy) ? .matched : .mismatch
    }

    func terminate(_ process: ChatGPTProcess) async -> TerminationOutcome {
        terminateCalls.append(process)
        events.append("terminate:\(process.pid):\(process.startTime)")
        if let configured = terminateOutcomeOverride { return configured }
        processes.removeAll { $0.info == process }
        onTerminate?(self, process)
        return .sent
    }

    func activate(_ process: ChatGPTProcess) async -> ActivationOutcome {
        activateCalls.append(process)
        events.append("activateAttempt:\(process.pid):\(process.startTime)")
        // Like NSRunningApplication.activate: an exited/replaced target is not resurrected.
        guard processes.contains(where: { $0.info == process }) else { return .finished(false) }
        // Real AppKit observation: unhide() may report false while the following activate()
        // still succeeds. The mock therefore records the native request but never short-circuits.
        if case .observed(let snapshot) = windowState, snapshot.appIsHidden {
            unhideCalls.append(process)
            _ = unhideReturnValue
            events.append("unhideRequest:\(process.pid):\(process.startTime)")
        }
        onActivate?(self, process)
        let outcome = activationResultOverride ?? .finished(true)
        if outcome == .finished(true), let next = windowAfterActivate { windowState = next }
        return outcome
    }

    func windowVisibility(for process: ChatGPTProcess) async -> WindowObservationResult {
        windowObservationCount += 1
        events.append("observeWindows:\(process.pid):\(windowObservationCount)")
        onWindowObservation?(self, windowObservationCount)
        guard processes.contains(where: { $0.info == process }) else { return .notRunning }
        return windowState
    }

    func requestReopen(_ process: ChatGPTProcess) async -> ReopenOutcome {
        reopenCalls.append(process)
        events.append("reopenRequest:\(process.pid):\(reopenCalls.count)")
        onReopen?(self, process, reopenCalls.count)
        guard processes.contains(where: { $0.info == process }) else { return .skippedNotRunning }
        if let configured = reopenOutcomeOverride { return configured }
        if let next = windowAfterReopen { windowState = next }
        return .requested
    }

    func launchChatGPT(proxy: ProxyConfig) async -> LaunchOutcome {
        launchCalls.append(proxy)
        events.append("launch:\(proxy.url)")
        nextPID += 1
        let info = ChatGPTProcess(pid: nextPID, startTime: "sim-new-start-\(nextPID)")
        processes = [expected(info, proxy: proxy)]
        onLaunch?(self, info)
        return launchOutcomeOverride ?? LaunchOutcome(ok: true, message: "")
    }

    func pause(_ milliseconds: UInt64) async {
        pauseCount += 1
        pauseDurations.append(milliseconds)
        onPause?(self, pauseCount)
        if milliseconds == 700, windowObservationCount > 0, let delay = dwellSuspensionNanoseconds {
            dwellSuspensionNanoseconds = nil
            try? await Task.sleep(nanoseconds: delay)
        }
        // No wall-clock delay: simulations are deterministic and isolated.
    }

    func autoExit() {
        autoExitCount += 1
        events.append("autoExit")
    }
}

/// Scripted network boundary. No URLSession, sockets, DNS or packets are created here.
@MainActor
final class ScriptedConnectivityTransport: ConnectivityTransport {
    var queued: [HTTPProbeResult] = []
    var portReachable = true
    var requests: [URL] = []
    var portProbeCount = 0
    var onPortProbe: (() -> Void)?

    func request(_ url: URL, proxy: ProxyConfig, timeout: TimeInterval) async -> HTTPProbeResult {
        requests.append(url)
        return queued.isEmpty ? .otherFailure("script exhausted") : queued.removeFirst()
    }

    func proxyPortReachable(_ proxy: ProxyConfig, timeout: TimeInterval) async -> Bool {
        portProbeCount += 1
        onPortProbe?()
        return portReachable
    }
}

@MainActor
final class HeartbeatCounter {
    var value = 0
}

@main
struct CodexLinkTests {
    static var passed = 0
    static var failed = 0
    static var reports: [[String: Any]] = []
    static var currentFailures: [String] = []

    static let proxyA = ProxyConfig(url: "http://127.0.0.1:7890", host: "127.0.0.1", port: 7890)
    static let proxyB = ProxyConfig(url: "http://127.0.0.1:7897", host: "127.0.0.1", port: 7897)

    static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        if condition() {
            print("    ✓ \(message)")
        } else {
            currentFailures.append(message)
            print("    ✗ \(message)")
        }
    }

    @MainActor
    static func waitForConfirmation(_ model: LauncherModel) async -> Bool {
        for _ in 0..<5000 {
            if model.showRestartConfirmation { return true }
            try? await Task.sleep(nanoseconds: 500_000)
        }
        return model.showRestartConfirmation
    }

    @MainActor
    static func waitUntil(_ predicate: @escaping @MainActor () -> Bool) async -> Bool {
        for _ in 0..<5000 {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 200_000)
        }
        return predicate()
    }

    static func run(_ name: String, _ body: () async -> Void) async {
        print("\n▶ \(name)")
        currentFailures = []
        await body()
        let ok = currentFailures.isEmpty
        if ok { passed += 1 } else { failed += 1 }
        reports.append(["name": name, "passed": ok, "failures": currentFailures])
        print(ok ? "  PASS" : "  FAIL")
    }

    @MainActor
    static func main() async {
        // ===================== Original six groups, retained and adapted =====================
        await run("T0 基准：确认期间状态不变，第二次核验后仅重启一次") {
            let p1 = ChatGPTProcess(pid: 4101, startTime: "Sat Dec 19 17:00:00 2026")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyWrong(info: p1)])
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            let prompt = await waitForConfirmation(model)
            check(prompt, "首次显示重启确认")
            check(model.confirmationMessage.contains("PID 4101") && model.confirmationMessage.contains(proxyA.url), "确认内容绑定当前 PID 与代理")
            check(d.terminateCalls.isEmpty && d.launchCalls.isEmpty, "确认前没有任何退出信号或启动动作")
            model.answerRestartConfirmation(true)
            await task.value
            check(model.phase == .success, "最终状态为已启动")
            check(d.terminateCalls == [p1], "只向经过复核的旧进程发送一次退出信号")
            check(d.launchCalls == [proxyA], "只用复核后的当前代理启动")
            check(d.events.filter { $0 == "probe:\(proxyA.url)" }.count >= 2, "确认后重新探测了代理")
            check(d.activateCalls.count == 1 && d.activateCalls.first?.pid == 9002, "只唤醒新启动并复核的进程")
            check(d.autoExitCount == 1, "成功后正常交接退出")
        }

        await run("T1 确认期间切换代理端口 7890→7897：旧确认作废，重新探测并再次询问") {
            let p1 = ChatGPTProcess(pid: 4201, startTime: "Sat Dec 19 17:01:00 2026")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyWrong(info: p1)])
            d.probeOutcomes[proxyB.url] = ProbeOutcome(ok: true, detail: "HTTP 401，模拟新代理可达")
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            let first = await waitForConfirmation(model)
            check(first, "第一轮确认显示")
            d.proxy = proxyB
            model.answerRestartConfirmation(true)
            let second = await waitForConfirmation(model)
            check(second, "旧确认被识别为过期，重新询问")
            check(d.terminateCalls.isEmpty, "仅凭旧确认：旧 ChatGPT 没有收到退出信号")
            check(d.launchCalls.isEmpty, "仅凭旧确认：没有用旧代理 7890 启动")
            check(model.proxyLabel == proxyB.url, "界面与第二轮确认已更新为新端口 7897")
            check(model.confirmationMessage.contains(proxyB.url) && model.confirmationMessage.contains("PID 4201"), "第二轮确认绑定新代理与同一 PID")
            check(d.probeCalls.map(\.url) == [proxyA.url, proxyB.url], "首次探测旧代理后，重读并探测了新代理")
            model.answerRestartConfirmation(true)
            await task.value
            check(model.phase == .success, "第二轮确认后才完成启动")
            check(d.terminateCalls == [p1], "旧进程仅在绑定新代理的新确认通过后才退出")
            check(d.launchCalls == [proxyB], "只使用新代理 7897 启动，从未用旧代理 7890 启动")
            check(!d.launchCalls.contains(proxyA), "launch 历史中不存在旧代理")
        }

        await run("T1b 切换后的新代理恰好与现有进程匹配：只切到前台") {
            let p1 = ChatGPTProcess(pid: 4251, startTime: "Sat Dec 19 17:01:30 2026")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p1, proxy: proxyB)])
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            let first = await waitForConfirmation(model)
            check(first, "旧系统代理 7890 下显示确认")
            d.proxy = proxyB
            model.answerRestartConfirmation(true)
            await task.value
            check(model.phase == .success, "完成后进入成功交接状态")
            check(d.terminateCalls.isEmpty, "发现进程已适配新代理，不发送退出信号")
            check(d.launchCalls.isEmpty, "不重启、不启动新进程")
            check(d.activateCalls == [p1], "只激活验证过的现有进程")
        }

        await run("T2 确认期间 ChatGPT 被重开且新进程已适配：旧确认作废，只切到前台") {
            let old = ChatGPTProcess(pid: 4301, startTime: "Sat Dec 19 17:02:00 2026")
            let reopened = ChatGPTProcess(pid: 4399, startTime: "Sat Dec 19 17:03:00 2026")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyWrong(info: old)])
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            let first = await waitForConfirmation(model)
            check(first, "针对旧进程 P1 的确认显示")
            d.processes = [d.expected(reopened, proxy: proxyA)]
            model.answerRestartConfirmation(true)
            await task.value
            check(model.phase == .success, "根据重新读取的当前进程完成交接")
            check(d.terminateCalls.isEmpty, "已消失的旧进程与当前新进程都没有收到退出信号")
            check(d.launchCalls.isEmpty, "当前新进程已正确，不需要用任何代理重新启动")
            check(d.activateCalls == [reopened], "只将当前已验证 ChatGPT 切到前台")
            check(d.probeCalls.count >= 2, "确认后重新探测，而非沿用旧结果")
            check(d.events.last == "autoExit", "完成后正常交接退出")
        }

        await run("T2b ChatGPT 被重开但 PID 数值复用、启动时间不同：仍判为新进程并重新询问") {
            let old = ChatGPTProcess(pid: 4401, startTime: "Sat Dec 19 17:04:00 2026")
            let reused = ChatGPTProcess(pid: 4401, startTime: "Sat Dec 19 17:05:00 2026")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyWrong(info: old)])
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            let first = await waitForConfirmation(model)
            check(first, "针对旧进程的确认显示")
            d.processes = [d.wrong(reused)]
            model.answerRestartConfirmation(true)
            let second = await waitForConfirmation(model)
            check(second, "PID 相同但启动时间不同，旧确认作废并重新询问")
            check(d.terminateCalls.isEmpty && d.launchCalls.isEmpty && d.activateCalls.isEmpty, "重新询问期间没有信号、启动或唤醒")
            model.answerRestartConfirmation(false)
            await task.value
            check(model.phase == .cancelled, "取消后保持原状")
            check(d.terminateCalls.isEmpty && d.launchCalls.isEmpty && d.activateCalls.isEmpty, "取消后新进程未被退出、也没有旧代理启动")
            check(d.processes.map(\.info) == [reused], "当前新 ChatGPT 仍在运行")
        }

        await run("T3 确认期间代理失效：不重启、不启动，保留 ChatGPT") {
            let p1 = ChatGPTProcess(pid: 4501, startTime: "Sat Dec 19 17:06:00 2026")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyWrong(info: p1)])
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            let first = await waitForConfirmation(model)
            check(first, "首次探测成功并显示确认")
            d.probeOutcomes[proxyA.url] = ProbeOutcome(ok: false, detail: "连接被中途断开，模拟 TLS 握手中断")
            model.answerRestartConfirmation(true)
            await task.value
            check(model.phase == .failure, "重新探测失败后进入错误提示")
            check(model.headline.contains("已保留 ChatGPT"), "界面明确说明现有 ChatGPT 被保留")
            check(model.detail.contains("没有关闭或重启"), "详细文案承诺未中断会话")
            check(d.terminateCalls.isEmpty, "未向 ChatGPT 发送退出信号")
            check(d.launchCalls.isEmpty, "未用失效代理启动")
            check(d.processes.map(\.info) == [p1], "原 ChatGPT 进程完好")
            check(d.activateCalls.isEmpty && d.autoExitCount == 0, "失败后停留等待重试，不激活不自动退出")
            check(d.probeCalls.count == 2, "确认前后各探测一次；第二次失败阻止了重启")
        }

        // ===================== New 1.2.1 async-probe ordering tests =====================
        await run("T4 异步探测返回失败时端口已切换：失败结果与旧确认一并作废，改测新端口并重新询问") {
            let p1 = ChatGPTProcess(pid: 5101, startTime: "Sat Dec 19 20:00:00 2026")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyWrong(info: p1)])
            d.onProbe = { driver, probed in
                // Only the re-probe after the first approval switches port and fails.
                if probed == proxyA && driver.probeCalls.count == 2 {
                    driver.proxy = proxyB
                    driver.probeOutcomes[proxyA.url] = ProbeOutcome(ok: false, detail: "旧端口 7890 模拟失败")
                }
            }
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            let first = await waitForConfirmation(model)
            check(first && model.confirmationMessage.contains(proxyA.url), "确认针对旧代理 7890")
            model.answerRestartConfirmation(true)
            let second = await waitForConfirmation(model)
            check(second, "失败结果未被当成最终失败；新代理重新询问")
            check(d.probeCalls.map(\.url) == [proxyA.url, proxyA.url, proxyB.url], "审批后先重测旧端口的失败结果被作废，随后改测 7897")
            check(model.confirmationMessage.contains(proxyB.url) && !model.confirmationMessage.contains(proxyA.url), "第二次确认只绑定新代理 7897")
            check(model.headline == "需要重启 ChatGPT", "没有误报旧端口失败")
            check(d.terminateCalls.isEmpty && d.launchCalls.isEmpty && d.activateCalls.isEmpty, "旧确认和旧失败均未导致信号、启动或唤醒")
            model.answerRestartConfirmation(false)
            await task.value
            check(model.phase == .cancelled, "取消新确认后保持原状")
            check(d.terminateCalls.isEmpty && d.launchCalls.isEmpty, "到结束都没有按旧代理采取动作")
        }

        await run("T4b 异步探测返回成功时端口已切换：成功结果也作废，不沿用旧确认") {
            let p1 = ChatGPTProcess(pid: 5201, startTime: "Sat Dec 19 20:01:00 2026")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyWrong(info: p1)])
            d.onProbe = { driver, probed in
                if probed == proxyA && driver.probeCalls.count == 1 {
                    driver.proxy = proxyB
                }
            }
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            let prompt = await waitForConfirmation(model)
            check(prompt && model.confirmationMessage.contains(proxyB.url), "旧探测成功未触发旧端口动作，新代理重新探测并询问")
            check(d.probeCalls.map(\.url) == [proxyA.url, proxyB.url], "重新读取到 7897 后只把新探测结果用于决策")
            check(model.proxyLabel == proxyB.url, "界面显示当前新代理")
            check(d.terminateCalls.isEmpty && d.launchCalls.isEmpty && d.activateCalls.isEmpty, "旧成功结果没有造成退出、启动或唤醒")
            model.answerRestartConfirmation(false)
            await task.value
            check(model.phase == .cancelled, "取消后不作任何修改")
        }

        await run("T5 异步探测返回前系统代理关闭：明确提示关闭，旧确认与结果均不执行") {
            let p1 = ChatGPTProcess(pid: 5301, startTime: "Sat Dec 19 20:02:00 2026")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyWrong(info: p1)])
            d.onProbe = { driver, probed in
                if probed == proxyA && driver.probeCalls.count == 2 { driver.proxy = nil }
            }
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            let first = await waitForConfirmation(model)
            check(first, "关闭前已获得旧确认")
            model.answerRestartConfirmation(true)
            await task.value
            check(model.phase == .failure && model.headline == "系统代理已关闭", "明确显示系统代理已关闭")
            check(model.proxyLabel == "已关闭", "代理标签不再显示旧端口")
            check(model.detail.contains("旧的探测结果已作废") && model.detail.contains("没有关闭或重启"), "说明旧结果作废且 ChatGPT 被保留")
            check(d.probeCalls.count == 2, "旧探测即使成功，也在读取到关闭后立即作废")
            check(d.terminateCalls.isEmpty && d.launchCalls.isEmpty && d.activateCalls.isEmpty && d.autoExitCount == 0, "无信号、无启动、无唤醒、无误报成功")
            check(d.processes.map(\.info) == [p1], "现有 ChatGPT 完好")
        }

        // ===================== New-launch path and race coverage =====================
        await run("T6 新启动：启动前、唤醒前、成功前均核对，只启动一次并唤醒同一新进程") {
            let d = MockLauncherDriver(proxy: proxyA)
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            await task.value
            check(model.phase == .success, "新实例校验通过后显示成功")
            check(d.launchCalls == [proxyA], "只带当前代理参数启动一次")
            check(d.terminateCalls.isEmpty, "新启动路径不发送退出信号")
            check(d.activateCalls.count == 1 && d.activateCalls.first == d.processes.first?.info, "只唤醒已核对的新进程身份")
            check(d.environmentCheckCount >= 3, "探测后、唤醒前、显示成功前均进行身份与环境匹配")
            let launchIndex = d.events.firstIndex(of: "launch:\(proxyA.url)")!
            let activateIndex = d.events.firstIndex(where: { $0.hasPrefix("activateAttempt:") })!
            check(d.events[..<launchIndex].filter { $0.hasPrefix("activateAttempt:") }.isEmpty, "启动前没有唤醒动作")
            check(activateIndex > launchIndex && d.autoExitCount == 1, "先启动并验证，再唤醒，最后交接")
        }

        await run("T6b 新启动等待期间代理切到 7897：不唤醒旧参数进程、不报成功，重新探测后询问") {
            let d = MockLauncherDriver(proxy: proxyA)
            d.onLaunch = { driver, _ in driver.proxy = proxyB }
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            let prompt = await waitForConfirmation(model)
            check(prompt && model.confirmationMessage.contains(proxyB.url), "发现代理已切换，针对当前进程重新询问")
            check(d.launchCalls == [proxyA], "切换前只以当时有效的 7890 发起过一次启动")
            check(d.activateCalls.isEmpty, "7890 启动的进程未被唤醒")
            check(model.phase != .success && d.autoExitCount == 0, "未显示成功、未交接")
            check(d.probeCalls.map(\.url) == [proxyA.url, proxyB.url], "确认新代理前已重新探测 7897")
            model.answerRestartConfirmation(false)
            await task.value
            check(model.phase == .cancelled && d.terminateCalls.isEmpty && d.launchCalls == [proxyA], "取消后不退出、不再启动")
        }

        await run("T6c 新启动得到的主进程环境不匹配：不唤醒、不报成功，只询问当前进程") {
            let replacement = ChatGPTProcess(pid: 6199, startTime: "Sat Dec 19 20:03:00 2026")
            let d = MockLauncherDriver(proxy: proxyA)
            d.onLaunch = { driver, created in
                // The expected launched process is gone; a different wrong-environment instance is present.
                check(created.pid != replacement.pid, "模拟替换为不同身份")
                driver.processes = [driver.wrong(replacement)]
            }
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            let prompt = await waitForConfirmation(model)
            check(prompt && model.confirmationMessage.contains("PID 6199"), "确认绑定当前实际存在的新身份，不是已消失的启动目标")
            check(d.activateCalls.isEmpty, "环境不匹配或已被替换的进程从未被唤醒")
            check(d.launchCalls == [proxyA] && d.terminateCalls.isEmpty, "未追加启动，未退出任何进程")
            model.answerRestartConfirmation(false)
            await task.value
            check(model.phase == .cancelled && d.autoExitCount == 0, "未误报成功")
        }

        // ===================== Reuse / restart post-wake race coverage =====================
        await run("T7 复用进程：唤醒后、显示成功前代理切换，不显示成功并按新代理重新判断") {
            let p1 = ChatGPTProcess(pid: 7101, startTime: "Sat Dec 19 20:04:00 2026")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p1, proxy: proxyA)])
            d.onActivate = { driver, _ in driver.proxy = proxyB }
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            let prompt = await waitForConfirmation(model)
            check(prompt && model.confirmationMessage.contains(proxyB.url) && model.confirmationMessage.contains("PID 7101"), "唤醒后切端口被发现，旧进程按新端口重新询问")
            check(d.activateCalls == [p1], "只对当时已通过唤醒前核验的现有进程调用过激活")
            check(d.terminateCalls.isEmpty && d.launchCalls.isEmpty, "未发送退出信号，也未用任何代理启动新进程")
            check(d.autoExitCount == 0 && model.phase != .success, "中途切换后未误报成功")
            model.answerRestartConfirmation(false)
            await task.value
            check(model.phase == .cancelled, "取消后保持现有 ChatGPT")
        }

        await run("T7b 复用进程：唤醒前代理已切换，不调用激活，改测新端口后重新询问") {
            let p1 = ChatGPTProcess(pid: 7151, startTime: "Sat Dec 19 20:04:30 2026")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p1, proxy: proxyA)])
            d.onEnvironmentCheck = { driver, count in
                if count == 1 { driver.proxy = proxyB }
            }
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            let prompt = await waitForConfirmation(model)
            check(prompt && model.confirmationMessage.contains(proxyB.url), "初始环境判断后立即重读发现切换，并重新询问 7897")
            check(d.activateCalls.isEmpty, "唤醒前核对失败，没有调用激活")
            check(d.terminateCalls.isEmpty && d.launchCalls.isEmpty && d.autoExitCount == 0, "无退出、无启动、无误报成功")
            model.answerRestartConfirmation(false)
            await task.value
            check(model.phase == .cancelled, "取消后原进程保持")
        }

        await run("T7c 复用进程：唤醒时目标已退出，只允许带当前代理的新启动，不把旧目标当成功") {
            let p1 = ChatGPTProcess(pid: 7201, startTime: "Sat Dec 19 20:05:00 2026")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p1, proxy: proxyA)])
            d.onActivate = { driver, _ in driver.processes.removeAll { $0.info == p1 } }
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            await task.value
            // First activation attempt targets old identity, but NSRunningApplication cannot spawn.
            // Re-evaluation then performs an intentional env-bearing launch; success belongs only to that new PID.
            check(d.activateCalls.first == p1, "旧目标仅收到过 activate 尝试，不会因此被重新拉起")
            check(d.launchCalls == [proxyA], "随后走明确的新启动路径，只带当前代理")
            let finalInfo = d.processes.first?.info
            check(finalInfo != nil && finalInfo != p1, "最终进程是新 PID")
            check(d.activateCalls.last == finalInfo && d.autoExitCount == 1 && model.phase == .success, "只有新进程的三阶段核验通过后才显示成功")
        }

        await run("T8 启动后进程反复在唤醒阶段退出：不报成功、不退出任何进程，重试有上限") {
            let d = MockLauncherDriver(proxy: proxyA)
            d.onActivate = { driver, process in
                driver.processes.removeAll { $0.info == process }
            }
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            await task.value
            check(model.phase == .failure && model.headline == "启动未稳定，已停止重试", "有界失败，没有误报成功")
            check(d.launchCalls == [proxyA, proxyA], "最多主动启动两次，不再无限重试")
            check(d.activateCalls.count == 2, "只尝试唤醒实际出现过且一度通过校验的两次新进程")
            check(d.terminateCalls.isEmpty && d.autoExitCount == 0, "没有退出信号，失败不计为成功交接")
        }

        await run("T9 重启确认后退出期间代理切换到 7897：不按旧代理启动，改按当前代理重新走新启动") {
            let p1 = ChatGPTProcess(pid: 8101, startTime: "Sat Dec 19 20:06:00 2026")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyWrong(info: p1)])
            d.onTerminate = { driver, _ in driver.proxy = proxyB }
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            let first = await waitForConfirmation(model)
            check(first, "先获得绑定 7890 与 PID 8101 的确认")
            model.answerRestartConfirmation(true)
            await task.value
            check(d.terminateCalls == [p1], "只按有效确认退出了旧进程一次")
            check(d.launchCalls == [proxyB], "退出后发现代理变化，只按新代理 7897 启动")
            check(!d.launchCalls.contains(proxyA), "从未在退出后拿旧代理 7890 启动")
            check(d.activateCalls.count == 1 && d.activateCalls.first == d.processes.first?.info && model.phase == .success, "只唤醒按新代理启动并核验的进程")
        }

        await run("T10 异步探测期间切到的新代理也不可用：旧结果不冒充新失败，最终说明当前端口问题") {
            let p1 = ChatGPTProcess(pid: 8201, startTime: "Sat Dec 19 20:07:00 2026")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyWrong(info: p1)])
            d.probeOutcomes[proxyB.url] = ProbeOutcome(ok: false, detail: "模拟新端口 7897 TLS 握手失败")
            d.onProbe = { driver, probed in
                if probed == proxyA && driver.probeCalls.count == 1 { driver.proxy = proxyB }
            }
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            await task.value
            check(model.phase == .failure, "最终失败")
            check(d.probeCalls.map(\.url) == [proxyA.url, proxyB.url], "旧成功结果作废并实际探测了当前新端口")
            check(model.detail.contains("模拟新端口 7897 TLS 握手失败"), "提示来自当前新端口的探测，而不是旧端口结果")
            check(model.headline.contains("已保留 ChatGPT"), "明确保留现有进程")
            check(d.terminateCalls.isEmpty && d.launchCalls.isEmpty && d.activateCalls.isEmpty, "无退出、无启动、无唤醒")
        }

        // ===================== Approved A, observed B, returned to A =====================
        await run("T11 已确认 A 后下一轮首读为 B、pause 期间变回 A：旧确认失效，必须再次询问；取消后零终止") {
            let p1 = ChatGPTProcess(pid: 9101, startTime: "Sat Dec 19 20:10:00 2026")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyWrong(info: p1)])
            d.onReadProxy = { driver, count in
                // Iteration 2, first proxy observation after approval: A→B.
                if count == 5 { driver.proxy = proxyB }
            }
            d.onPause = { driver, count in
                // During pause(180) after that observation, B→A again.
                if count == 2 { driver.proxy = proxyA }
            }
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            let first = await waitForConfirmation(model)
            check(first && model.confirmationMessage.contains(proxyA.url), "第一轮确认绑定 A=7890")
            model.answerRestartConfirmation(true)
            let second = await waitForConfirmation(model)
            check(second, "A→B→A 后必须出现第二轮确认")
            check(d.events.contains("readProxy:\(proxyB.url)"), "模拟确实在确认后的首读观察到 B=7897")
            check(model.confirmationMessage.contains(proxyA.url) && model.confirmationMessage.contains("PID 9101"), "第二轮确认重新绑定当前 A 与同一 PID")
            check(d.terminateCalls.isEmpty, "旧确认不得驱动 terminate；第二次询问前零终止")
            check(d.launchCalls.isEmpty && d.activateCalls.isEmpty, "没有启动或唤醒动作")
            check(model.phase == .working && model.showRestartConfirmation, "仍在等待第二次用户决定，未提前成功")
            model.answerRestartConfirmation(false)
            await task.value
            check(model.phase == .cancelled, "第二次确认选择取消")
            check(d.terminateCalls.isEmpty, "取消后零终止")
            check(d.launchCalls.isEmpty && d.activateCalls.isEmpty && d.autoExitCount == 0, "取消后零启动、零唤醒、零成功交接")
            check(d.processes.map(\.info) == [p1], "原 ChatGPT 保持运行")
        }

        await run("T11b 已确认 A 后首读仍为 A、pause 后探测前复读为 B，再回 A：同样清除旧确认；取消后零终止") {
            let p1 = ChatGPTProcess(pid: 9151, startTime: "Sat Dec 19 20:11:00 2026")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyWrong(info: p1)])
            d.onPause = { driver, count in
                // Iteration 2 pause(180): A→B, so the pre-probe re-read sees B.
                if count == 2 { driver.proxy = proxyB }
            }
            d.onReadProxy = { driver, count in
                // By the following loop's first observation it has flipped back to A.
                if count == 7 { driver.proxy = proxyA }
            }
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            let first = await waitForConfirmation(model)
            check(first && model.confirmationMessage.contains(proxyA.url), "第一轮确认绑定 A=7890")
            model.answerRestartConfirmation(true)
            let second = await waitForConfirmation(model)
            check(second, "探测前复读不一致已清除旧确认，回到 A 后必须重新询问")
            check(d.events.contains("readProxy:\(proxyB.url)"), "暂停后的探测前复读确实观察到 B=7897")
            check(model.confirmationMessage.contains(proxyA.url) && model.confirmationMessage.contains("PID 9151"), "第二轮确认仍绑定当前实际 A 与 PID")
            check(d.terminateCalls.isEmpty, "没有把旧批准沿用到回摆后的 A；第二次询问前零终止")
            check(d.launchCalls.isEmpty && d.activateCalls.isEmpty && d.autoExitCount == 0, "无启动、无唤醒、无误报成功")
            model.answerRestartConfirmation(false)
            await task.value
            check(model.phase == .cancelled, "第二次确认取消")
            check(d.terminateCalls.isEmpty, "取消后终态仍为零终止")
            check(d.processes.map(\.info) == [p1], "现有 ChatGPT 保持运行")
        }

        await run("T12 重启确认后旧进程退出期间出现替换进程：不向新身份发信号、不按旧批准启动，重新询问") {
            let p1 = ChatGPTProcess(pid: 9201, startTime: "Sat Dec 19 20:12:00 2026")
            let p2 = ChatGPTProcess(pid: 9299, startTime: "Sat Dec 19 20:12:05 2026")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyWrong(info: p1)])
            d.onTerminate = { driver, terminated in
                check(terminated == p1, "终止调用只针对已批准并复核的旧身份 P1")
                driver.processes = [driver.wrong(p2)]
            }
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            let first = await waitForConfirmation(model)
            check(first && model.confirmationMessage.contains("PID 9201"), "首轮确认绑定 P1")
            model.answerRestartConfirmation(true)
            let second = await waitForConfirmation(model)
            check(second && model.confirmationMessage.contains("PID 9299"), "退出后发现替换进程 P2，按新身份重新询问")
            check(d.terminateCalls == [p1], "新进程 P2 没有收到退出信号，P1 只退出一次")
            check(d.launchCalls.isEmpty, "进程集合非空时没有按旧参数启动")
            check(d.activateCalls.isEmpty && d.autoExitCount == 0 && model.phase != .success, "没有唤醒或误报成功")
            model.answerRestartConfirmation(false)
            await task.value
            check(model.phase == .cancelled && d.terminateCalls == [p1], "取消后仍没有额外信号")
            check(d.processes.map(\.info) == [p2] && d.launchCalls.isEmpty, "替换进程保持运行，未用任何代理启动")
        }

        // ===================== 1.2.2 Shell: concurrent pipes, bounds, cleanup =====================

        await run("S1 大输出且 stdout/stderr 同时写入：并发排空，两个管道都完整，不发生先等待后读死锁") {
            let script = #"( /usr/bin/yes O | /usr/bin/head -c 300000 ) & ( /usr/bin/yes E | /usr/bin/head -c 300000 >&2 ) & wait"#
            let started = ProcessInfo.processInfo.systemUptime
            let r = Shell.execute("/bin/sh", ["-c", script], timeout: 5, outputLimit: 1 << 20)
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            check(r.termination == .exited && r.status == 0, "正常退出0，非超时/清理/不完整")
            check(r.output.utf8.count == 600_000, "stdout 300KB 与 stderr 300KB 全部捕获")
            check(!r.stdoutTruncated && !r.stderrTruncated, "未截断")
            check(r.output.hasPrefix("O\nO\n") && r.output.contains("O\nE\n"), "两路内容均存在且保持各自顺序")
            check(elapsed < 3, "双路大输出未被 64KB 管道缓冲阻塞")
        }

        await run("S2 超大双路输出超过保存上限：丢弃超额但继续排空，显式 truncated 且进程正常退出") {
            let script = #"( /usr/bin/yes S | /usr/bin/head -c 180000 ) & ( /usr/bin/yes T | /usr/bin/head -c 180000 >&2 ) & wait"#
            let r = Shell.execute("/bin/sh", ["-c", script], timeout: 5, outputLimit: 1024)
            check(r.termination == .exited && r.status == 0, "排空超额数据后仍正常退出，不是超时")
            check(r.stdoutTruncated && r.stderrTruncated && r.anyTruncated, "两路都明确标记截断")
            check(r.output.utf8.count == 2048, "实际保存量被每路上限约束")
        }

        await run("S3 普通超时与非零退出分开：保留已到输出，超时绝不作为成功；启动失败显式区分") {
            let started = ProcessInfo.processInfo.systemUptime
            let timed = Shell.execute("/bin/sh", ["-c", "echo started; /bin/sleep 2"], timeout: 0.2)
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            check(timed.termination == .timedOut && timed.status == -2 && timed.output.contains("started"), "超时有独立状态并保留已捕获前缀")
            check(elapsed < 1.2, "超时在边界内返回")
            let failed = Shell.execute("/bin/sh", ["-c", "echo detail >&2; exit 7"], timeout: 2)
            check(failed.termination == .exited && failed.status == 7 && failed.output.contains("detail"), "非零退出保留真实退出码与stderr")
            let missing = Shell.execute("/private/tmp/codexlink-no-such-helper-\(UUID().uuidString)", [], timeout: 1)
            check(missing.termination == .launchFailed && missing.status == -1, "不存在的可执行文件是launchFailed")
        }

        await run("S4 超时清理：组长先退出仍 SIGKILL 私有进程组，忽略 TERM 的孙进程不能继续写文件") {
            let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("codexlink-shell-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: sandbox) }
            let marker = sandbox.appendingPathComponent("alive")
            let script = #"(trap '' TERM; /bin/sleep 0.8; echo alive > "$1") & wait"#
            let started = ProcessInfo.processInfo.systemUptime
            let r = Shell.execute("/bin/sh", ["-c", script, "synthetic", sandbox.path], timeout: 0.2)
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            check(r.termination == .timedOut && r.status == -2, "整体结果超时，即使leader已被TERM结束")
            check(elapsed < 1.2, "TERM宽限后有界升级并返回")
            try? await Task.sleep(nanoseconds: 900_000_000)
            check(!FileManager.default.fileExists(atPath: marker.path), "忽略TERM的组内孙进程已被清理，未在后台继续")
        }

        await run("S5 后台子进程继承写端而leader立即exit0：有界清理残留组并标descendantsCleaned，不伪装普通成功") {
            let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("codexlink-drain-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: sandbox) }
            let marker = sandbox.appendingPathComponent("late")
            let script = #"( /bin/sleep 0.4; echo late > "$1" ) & exit 0"#
            let started = ProcessInfo.processInfo.systemUptime
            let r = Shell.execute("/bin/sh", ["-c", script, "synthetic", sandbox.path], timeout: 3)
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            check(r.termination == .descendantsCleaned && r.status == 0, "保留leader真实exit0，但清理状态独立可见")
            check(elapsed < 0.9, "未被继承写端的2倍级后台寿命拖住")
            try? await Task.sleep(nanoseconds: 500_000_000)
            check(!FileManager.default.fileExists(atPath: marker.path), "清理后无残留后台写入")
        }

        await run("S6 逃出私有进程组的写端持有者：读线程有界停止并报outputIncomplete，不误报完整成功") {
            let python = "/usr/bin/python3"
            let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("codexlink-escape-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: sandbox) }
            let marker = sandbox.appendingPathComponent("escaped")
            let code = "import os,time,sys\npid=os.fork()\nif pid==0:\n try:\n  os.setsid()\n  open(sys.argv[1],'w').write('escaped')\n  time.sleep(1.2)\n  os._exit(0)\n except BaseException as e:\n  open(sys.argv[1],'w').write(type(e).__name__)\n  os._exit(2)\nos._exit(0)\n"
            let started = ProcessInfo.processInfo.systemUptime
            let r = Shell.execute(python, ["-c", code, marker.path], timeout: 3)
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            let escaped = (try? String(contentsOf: marker, encoding: .utf8)) ?? ""
            check(escaped == "escaped", "合成子进程确实setsid成功并持有继承的管道写端")
            check(r.termination == .outputIncomplete && r.status == -4, "无法安全清理已escape的写端时显式不完整，不报exited成功（实际 \(r.termination), status \(r.status), elapsed \(elapsed)）")
            check(elapsed < 1.1, "读端轮询停止有界，没有等待逃逸进程1.2秒自然退出")
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            check(ProcessInfo.processInfo.systemUptime - started >= 1.2, "测试等待合成短命子进程自行结束，无测试残留")
        }

        // ===================== 1.2.2 Typed process inspection safety =====================

        await run("P1 进程检查失败/超时不是空列表：原生01后的检查异常终止，零启动零终止零激活零成功退出") {
            let d = MockLauncherDriver(proxy: proxyA)
            d.processResultOverride = .failure(.startTimeQueryTimedOut)
            let model = LauncherModel(driver: d)
            await model.connect()
            check(model.phase == .failure && model.headline.contains("无法确认"), "明确失败于进程检查")
            check(model.headline.contains("未执行操作") && model.detail.contains("不等于") && model.detail.contains("没有启动、退出或激活"), "说明失败不等于未运行/不匹配且不执行操作")
            check(model.diagnosis == .indeterminate("读取进程启动时间超时"), "诊断保留检查超时类别")
            check(d.launchCalls.isEmpty && d.terminateCalls.isEmpty && d.activateCalls.isEmpty && d.autoExitCount == 0, "没有任何猜状态后的副作用")
        }

        await run("P2 环境核对失败/超时不得当mismatch：不弹重启确认，不激活不终止不启动") {
            let p = ChatGPTProcess(pid: 7101, startTime: "synthetic-start-A")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            d.environmentResultOverride = .failure(.environmentQueryTimedOut)
            let model = LauncherModel(driver: d)
            await model.connect()
            check(model.phase == .failure && model.headline.contains("无法确认"), "失败停在检查阶段")
            check(model.detail.contains("代理环境不匹配") && model.detail.contains("没有启动、退出或激活"), "明确不能推断为mismatch")
            check(!model.showRestartConfirmation && d.probeCalls.count == 1, "未进入重启确认或反复重试")
            check(d.terminateCalls.isEmpty && d.activateCalls.isEmpty && d.launchCalls.isEmpty && d.autoExitCount == 0, "零副作用")
        }

        await run("P3 启动后轮询读取启动时间超时：不把新进程当已退出持续重拉，不激活不报成功") {
            let d = MockLauncherDriver(proxy: proxyA)
            d.onProcessQuery = { driver, count in
                if count == 3 { driver.processResultOverride = .failure(.startTimeQueryTimedOut) }
            }
            let model = LauncherModel(driver: d)
            await model.connect()
            check(d.launchCalls == [proxyA], "仅此前通过空列表核验的一次启动")
            check(model.phase == .failure && model.headline.contains("无法确认"), "轮询检查失败直接安全停止")
            check(d.activateCalls.isEmpty && d.terminateCalls.isEmpty && d.autoExitCount == 0, "未误报就绪，未进一步操作")
        }

        await run("P4 重启等待退出时检查失败：不推断已退出、不用旧批准启动，也不追加信号") {
            let p1 = ChatGPTProcess(pid: 7201, startTime: "synthetic-start-B")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyWrong(info: p1)])
            d.onTerminate = { driver, _ in driver.processResultOverride = .failure(.startTimeQueryTimedOut) }
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            let prompt = await waitForConfirmation(model)
            check(prompt, "先获得有效确认")
            model.answerRestartConfirmation(true)
            await task.value
            check(d.terminateCalls == [p1], "只向批准且复核的旧身份发送过一次正常退出信号")
            check(d.launchCalls.isEmpty && d.activateCalls.isEmpty && d.autoExitCount == 0, "等待期间检查失败后绝不启动/唤醒/成功退出")
            check(model.phase == .failure && model.detail.contains("不等于") , "保留未知状态说明")
        }

        await run("P5 唤醒前环境复核超时：不调用activate不成功退出；真实driver错误类型也能被安全拒绝") {
            let p = ChatGPTProcess(pid: 7301, startTime: "synthetic-start-C")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            d.onEnvironmentCheck = { driver, count in
                if count == 2 { driver.environmentResultOverride = .failure(.environmentQueryTimedOut) }
            }
            let model = LauncherModel(driver: d)
            await model.connect()
            check(d.environmentCheckCount == 2, "第一轮connect匹配，wake前第二次检查超时")
            check(d.activateCalls.isEmpty && d.autoExitCount == 0 && model.phase == .failure, "不把未知环境当成可唤醒/成功")
        }

        await run("P6 已核验后正常退出信号返回失败：不继续等待假退出，不启动不成功") {
            let p1 = ChatGPTProcess(pid: 7401, startTime: "synthetic-start-D")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyWrong(info: p1)])
            d.terminateOutcomeOverride = .failure(.signalDeliveryFailed)
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            let prompt = await waitForConfirmation(model)
            check(prompt, "先获得确认")
            model.answerRestartConfirmation(true)
            await task.value
            check(d.terminateCalls == [p1] && d.launchCalls.isEmpty && d.activateCalls.isEmpty && d.autoExitCount == 0, "信号错误后无后续危险动作")
            check(model.phase == .failure && model.detail.contains("无法向已核验进程发送退出信号"), "清楚报告信号失败")
            check(d.processes.map(\.info) == [p1], "模拟中旧进程从未退出，未误判或重拉")
        }

        // ===================== 1.2.2 Async responsiveness and race boundaries =====================

        await run("A1 MainActor响应性：异步进程检查等待真实有界子进程时，心跳持续运行；随后正常成功自动退出") {
            let d = MockLauncherDriver(proxy: proxyA)
            d.slowProcessQueryAt = 1
            d.slowProcessQuerySeconds = 0.30
            let model = LauncherModel(driver: d)
            let heartbeat = HeartbeatCounter()
            let ticker = Task { @MainActor in
                while !Task.isCancelled {
                    heartbeat.value += 1
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
            }
            let task = Task { await model.connect() }
            await task.value
            ticker.cancel()
            check(d.slowHelperTermination == .exited, "使用真实/bin/sleep的等待完成并清理")
            check(heartbeat.value >= 5, "等待约0.3s期间MainActor心跳推进，未阻塞UI线程")
            check(model.phase == .success && d.autoExitCount == 1, "之后正常自动退出语义保留")
            check(d.boundProxies.first == proxyA && d.boundProxies.count >= 2, "通过协议要求动态派发绑定代理，启动与唤醒前均有绑定")
        }

        await run("A2 唤醒前第二次异步检查中关闭代理：不激活、不成功、不自动退出") {
            let p = ChatGPTProcess(pid: 7501, startTime: "synthetic-start-E")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            d.onEnvironmentCheck = { driver, count in if count == 2 { driver.proxy = nil } }
            let model = LauncherModel(driver: d)
            await model.connect()
            check(d.activateCalls.isEmpty && d.autoExitCount == 0 && model.phase == .failure, "await返回后关闭代理使旧结果作废，未激活")
        }

        await run("A3 第三次异步环境读取中关闭代理：激活已发生也不能宣告成功或自动退出") {
            let p = ChatGPTProcess(pid: 7601, startTime: "synthetic-start-F")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            d.onEnvironmentCheck = { driver, count in if count == 3 { driver.proxy = nil } }
            let model = LauncherModel(driver: d)
            await model.connect()
            check(d.activateCalls == [p], "此前代理与身份核验通过时允许了一次activate")
            check(model.phase == .failure && d.autoExitCount == 0 && model.phase != .success, "最后await返回后代理已关，不显示成功不自动退出")
            check(model.diagnosis == .systemProxyClosed, "最终明确归因为系统代理关闭")
        }

        await run("A4 启动前异步进程复核期间关闭代理：await返回后立即放弃，不调用launchChatGPT") {
            let d = MockLauncherDriver(proxy: proxyA)
            d.onProcessQuery = { driver, count in if count == 2 { driver.proxy = nil } }
            let model = LauncherModel(driver: d)
            await model.connect()
            check(d.launchCalls.isEmpty && d.activateCalls.isEmpty && d.autoExitCount == 0, "核查空列表也不能越过最新代理状态启动")
            check(model.phase == .failure && model.diagnosis == .systemProxyClosed, "退出于代理关闭而非误启动")
        }

        await run("A5 批准重启后的最后一次异步进程复核中关闭代理：不调用terminate、不启动旧批准") {
            let p1 = ChatGPTProcess(pid: 7701, startTime: "synthetic-start-G")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyWrong(info: p1)])
            d.onProcessQuery = { driver, count in if count == 5 { driver.proxy = nil } }
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            let prompt = await waitForConfirmation(model)
            check(prompt, "先获得绑定A与旧进程的确认")
            model.answerRestartConfirmation(true)
            await task.value
            check(d.terminateCalls.isEmpty && d.launchCalls.isEmpty && d.activateCalls.isEmpty && d.autoExitCount == 0, "最后一次复核await返回后关代理，不发送信号或启动")
            check(model.phase == .failure && model.diagnosis == .systemProxyClosed, "最终为代理关闭")
        }

        await run("A6 批准后观察到.notRunning：旧批准被清除，同一PID之后回来也必须重新确认") {
            let p1 = ChatGPTProcess(pid: 7801, startTime: "synthetic-start-H")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyWrong(info: p1)])
            d.onEnvironmentCheck = { driver, count in
                if count == 2 { driver.environmentResultOverride = .notRunning }
                if count == 3 { driver.environmentResultOverride = nil }
            }
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            let first = await waitForConfirmation(model)
            check(first, "第一轮确认")
            model.answerRestartConfirmation(true)
            let second = await waitForConfirmation(model)
            check(second && model.confirmationMessage.contains("PID 7801"), "观察.notRunning清除批准，之后重新询问同一身份")
            check(d.terminateCalls.isEmpty && d.launchCalls.isEmpty && d.activateCalls.isEmpty, "新确认前零终止零启动")
            model.answerRestartConfirmation(false)
            await task.value
            check(model.phase == .cancelled && d.terminateCalls.isEmpty, "第二轮取消，旧批准绝不复用")
        }

        await run("A7 批准后异步进程集合变为另一身份：旧批准清除，只为新PID重新确认") {
            let p1 = ChatGPTProcess(pid: 7901, startTime: "synthetic-start-I")
            let p2 = ChatGPTProcess(pid: 7999, startTime: "synthetic-start-J")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyWrong(info: p1)])
            d.onProcessQuery = { driver, count in
                if count == 4 { driver.processes = [driver.wrong(p2)] }
            }
            let model = LauncherModel(driver: d)
            let task = Task { await model.connect() }
            let first = await waitForConfirmation(model)
            check(first && model.confirmationMessage.contains("PID 7901"), "第一轮绑定旧PID")
            model.answerRestartConfirmation(true)
            let second = await waitForConfirmation(model)
            check(second && model.confirmationMessage.contains("PID 7999") && !model.confirmationMessage.contains("PID 7901"), "第二轮仅绑定新PID7999")
            check(d.terminateCalls.isEmpty && d.launchCalls.isEmpty && d.activateCalls.isEmpty && d.autoExitCount == 0, "不向新身份发旧批准的信号")
            model.answerRestartConfirmation(false)
            await task.value
            check(model.phase == .cancelled && d.terminateCalls.isEmpty, "取消后零终止")
        }

        await run("A8 异步检查同时遇到代理关闭与检查失败：先按最新代理判为关闭，不采用过时失败诊断") {
            let d = MockLauncherDriver(proxy: proxyA)
            d.onProcessQuery = { driver, count in
                if count == 1 {
                    driver.proxy = nil
                    driver.processResultOverride = .failure(.startTimeQueryTimedOut)
                }
            }
            let model = LauncherModel(driver: d)
            await model.connect()
            check(d.launchCalls.isEmpty && d.terminateCalls.isEmpty && d.activateCalls.isEmpty && d.autoExitCount == 0, "无错误操作")
            check(model.diagnosis == .systemProxyClosed && model.headline.contains("系统代理已关闭，进程状态未确认"), "最终为代理关闭且不冒称进程不存在")
            check(model.detail.contains("没有启动、退出或激活"), "未知状态说明保留")
        }

        // ===================== 1.2.2 Layered diagnostics (scripted transport only) =====================

        await run("N1 成功快路径：仅原匿名接口返回401即通过，不做端口探测、不发独立外网对照请求") {
            let t = ScriptedConnectivityTransport()
            t.queued = [.http(status: 401)]
            let engine = LayeredNetworkDiagnostics(transport: t)
            let out = await engine.probe(proxy: proxyA, currentProxy: { proxyA })
            check(out.ok && out.diagnosis == .reachable(status: 401), "401是唯一成功类别")
            check(t.requests == [LayeredNetworkDiagnostics.targetURL], "只请求了原匿名models接口一次")
            check(t.portProbeCount == 0, "成功路径零诊断操作")
        }

        await run("N2 非401 HTTP一律不冒充成功：重定向、登录/门户200、204、403、500都保留为异常响应") {
            for status in [302, 200, 204, 403, 500] {
                let t = ScriptedConnectivityTransport()
                t.queued = [.http(status: status)]
                let engine = LayeredNetworkDiagnostics(transport: t)
                let out = await engine.probe(proxy: proxyA, currentProxy: { proxyA })
                check(!out.ok && out.diagnosis == .targetHTTPAbnormal(status: status), "HTTP \(status)不通过")
                check(t.requests == [LayeredNetworkDiagnostics.targetURL] && t.portProbeCount == 0, "HTTP \(status)已响应，不追加外网请求")
            }
            let t302 = ScriptedConnectivityTransport(); t302.queued = [.http(status: 302)]
            let r302 = await LayeredNetworkDiagnostics(transport: t302).probe(proxy: proxyA, currentProxy: { proxyA })
            check(r302.detail.contains("重定向") && r302.detail.contains("不视为成功"), "302不跟随到登录页")
            let t200 = ScriptedConnectivityTransport(); t200.queued = [.http(status: 200)]
            let r200 = await LayeredNetworkDiagnostics(transport: t200).probe(proxy: proxyA, currentProxy: { proxyA })
            check(r200.detail.contains("门户页") && r200.detail.contains("不视为成功"), "200/204可能是登录门户，不当成功")
        }

        await run("N3 代理407单独归类：代理需要认证，不误报目标服务故障或成功") {
            let t = ScriptedConnectivityTransport(); t.queued = [.http(status: 407)]
            let out = await LayeredNetworkDiagnostics(transport: t).probe(proxy: proxyA, currentProxy: { proxyA })
            check(!out.ok && out.diagnosis == .proxyAuthenticationRequired, "HTTP407为代理认证问题")
            check(t.requests.count == 1 && t.portProbeCount == 0, "未继续外网诊断")
        }

        await run("N4 失败后才诊断：目标超时且代理端口TCP不可达 -> proxyPortUnreachable；不请求独立外网") {
            let t = ScriptedConnectivityTransport(); t.queued = [.timedOut]; t.portReachable = false
            let out = await LayeredNetworkDiagnostics(transport: t).probe(proxy: proxyA, currentProxy: { proxyA })
            check(!out.ok && out.diagnosis == .proxyPortUnreachable, "端口不可达独立分类")
            check(t.requests == [LayeredNetworkDiagnostics.targetURL] && t.portProbeCount == 1, "只有原请求与一次无载荷端口探测")
        }

        await run("N5 目标超时、代理端口可达、同一代理做独立外网204成功 -> targetPathOrServiceUnavailable") {
            let t = ScriptedConnectivityTransport(); t.queued = [.timedOut, .http(status: 204)]
            let out = await LayeredNetworkDiagnostics(transport: t).probe(proxy: proxyA, currentProxy: { proxyA })
            check(!out.ok && out.diagnosis == .targetPathOrServiceUnavailable("连接或 TLS 握手超时"), "独立可达而目标失败归目标链路或服务")
            check(t.requests == [LayeredNetworkDiagnostics.targetURL, LayeredNetworkDiagnostics.externalControlURL], "仅失败后新增一次gstatic204对照")
            check(t.portProbeCount == 1, "端口探测有界且只执行一次")
        }

        await run("N6 独立外网对照也失败或返回非204 -> generalInternetUnavailable，区分于目标链路") {
            let t1 = ScriptedConnectivityTransport(); t1.queued = [.tlsFailure, .timedOut]
            let out1 = await LayeredNetworkDiagnostics(transport: t1).probe(proxy: proxyA, currentProxy: { proxyA })
            check(out1.diagnosis == .generalInternetUnavailable("连接或 TLS 握手超时"), "对照超时归一般外网问题")
            let t2 = ScriptedConnectivityTransport(); t2.queued = [.connectionLost, .http(status: 200)]
            let out2 = await LayeredNetworkDiagnostics(transport: t2).probe(proxy: proxyA, currentProxy: { proxyA })
            check(out2.diagnosis == .generalInternetUnavailable("HTTP 200"), "对照200不是预期204也归一般外网问题")
            check(t1.requests.count == 2 && t2.requests.count == 2, "每分支最多一个原请求加一个对照请求")
        }

        await run("N7 系统代理未开/探测中关闭：归systemProxyClosed；不发独立外网或端口探测") {
            let t = ScriptedConnectivityTransport(); t.queued = [.timedOut, .http(status: 204)]
            let out = await LayeredNetworkDiagnostics(transport: t).probe(proxy: proxyA, currentProxy: { proxyA })
            check(!out.ok && out.diagnosis == .targetPathOrServiceUnavailable("连接或 TLS 握手超时"), "基准：代理仍开时才会继续诊断")
            let t2 = ScriptedConnectivityTransport(); t2.queued = [.timedOut]
            let out2 = await LayeredNetworkDiagnostics(transport: t2).probe(proxy: proxyA, currentProxy: { nil })
            check(!out2.ok && out2.diagnosis == .systemProxyClosed, "主请求返回时代理已关闭")
            check(t2.requests == [LayeredNetworkDiagnostics.targetURL] && t2.portProbeCount == 0, "关闭后无后续网络副作用")
        }

        await run("N8 端口探测await返回后代理已切换：不向旧代理发独立对照；关闭同理") {
            let t = ScriptedConnectivityTransport(); t.queued = [.timedOut, .http(status: 204)]
            var current = proxyA
            t.onPortProbe = { current = proxyB }
            let out = await LayeredNetworkDiagnostics(transport: t).probe(proxy: proxyA, currentProxy: { current })
            check(out.diagnosis == .indeterminate("代理已变更"), "端口探测后复核发现A→B，结果作废")
            check(t.portProbeCount == 1 && t.requests == [LayeredNetworkDiagnostics.targetURL], "只到原请求+端口探测，未把对照请求发给旧代理A")
            let t2 = ScriptedConnectivityTransport(); t2.queued = [.timedOut, .http(status: 204)]
            var live: ProxyConfig? = proxyA
            t2.onPortProbe = { live = nil }
            let out2 = await LayeredNetworkDiagnostics(transport: t2).probe(proxy: proxyA, currentProxy: { live })
            check(out2.diagnosis == .systemProxyClosed, "端口探测后关闭也不继续旧代理对照")
            check(t2.requests.count == 1, "未发旧代理对照请求")
        }

        await run("N9 模型诊断保留且已启动只算待加载：可达不等于模型加载完成，真实成功后仍自动退出") {
            let p = ChatGPTProcess(pid: 8001, startTime: "synthetic-start-K")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyWrong(info: p)])
            d.probeOutcomes[proxyA.url] = ProbeOutcome(ok: false, detail: "模拟目标链路TLS失败", diagnosis: .targetPathOrServiceUnavailable("模拟TLS失败"))
            let failed = LauncherModel(driver: d)
            await failed.connect()
            check(failed.phase == .failure && failed.diagnosis == .targetPathOrServiceUnavailable("模拟TLS失败"), "失败诊断原样归类")
            check(failed.headline.contains("已保留 ChatGPT") && d.terminateCalls.isEmpty && d.launchCalls.isEmpty, "保留会话不误操作")

            let d2 = MockLauncherDriver(proxy: proxyA)
            let launched = LauncherModel(driver: d2)
            await launched.connect()
            check(launched.phase == .success && launched.headline == "已启动，等待模型加载", "原有启动成功文案保留")
            check(launched.diagnosis == .startedPendingLoad, "网络401可达且进程已核验启动后归为待加载，不宣称模型就绪")
            check(d2.autoExitCount == 1, "已有成功自动退出保留")
        }

        // ===================== 1.2.3 public window evidence and recovery actions =====================

        await run("W1 实测形状分类：两个332×261小浮窗加一个1470×862主窗，只有大主窗算前台成功证据") {
            let pid: Int32 = 4242
            let windows = [
                PublicWindowDescriptor(ownerPID: pid, layer: 0, width: 332, height: 261, alpha: 1, isOnScreen: true),
                PublicWindowDescriptor(ownerPID: pid, layer: 0, width: 332, height: 261, alpha: 1, isOnScreen: true),
                PublicWindowDescriptor(ownerPID: pid, layer: 0, width: 1470, height: 862, alpha: 1, isOnScreen: true)
            ]
            let snapshot = WindowMetadataClassifier.snapshot(
                appIsHidden: false, appIsActive: true, windows: windows,
                ownerPID: pid, frontmostPID: pid, selfPID: 999
            )
            check(snapshot.mainWindowCount == 1 && snapshot.visibleMainWindowCount == 1, "只计一个合格主窗口")
            check(snapshot.ignoredSmallWindowCount == 2, "两个实测小浮窗被排除")
            check(snapshot.visibility == .visibleForeground, "有且仅有可见主窗且应用前台才报前台可见")
        }

        await run("W2 仅两个332×261小浮窗：不算主窗口成功；状态机自动失败后仅一次reopen并保留人工处理") {
            let pid: Int32 = 4243
            let windows = [
                PublicWindowDescriptor(ownerPID: pid, layer: 0, width: 332, height: 261, alpha: 1, isOnScreen: true),
                PublicWindowDescriptor(ownerPID: pid, layer: 0, width: 332, height: 261, alpha: 1, isOnScreen: true)
            ]
            let snapshot = WindowMetadataClassifier.snapshot(
                appIsHidden: false, appIsActive: true, windows: windows,
                ownerPID: pid, frontmostPID: pid, selfPID: 999
            )
            check(snapshot.mainWindowCount == 0 && snapshot.visibleMainWindowCount == 0, "没有合格主窗口")
            check(snapshot.ignoredSmallWindowCount == 2 && snapshot.visibility == .noWindow, "小浮窗全被排除，不能报成功")

            let p = ChatGPTProcess(pid: 8101, startTime: "synthetic-123-start-A")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            d.windowState = .observed(snapshot)
            let model = LauncherModel(driver: d)
            await model.connect()
            check(model.phase == .failure && model.wakeRecoveryReason == .noMainWindow, "只有小浮窗时转人工恢复，不成功")
            check(d.activateCalls == [p] && d.reopenCalls == [p], "先一次activate，再一次仅原实例reopen；不循环")
            check(d.launchCalls.isEmpty && d.terminateCalls.isEmpty && d.autoExitCount == 0, "没有新启动/重启/终止，也没有自动退出")
            check(d.processes.map(\.info) == [p], "原进程保持同一身份")
            check(model.detail.contains("小浮窗") && model.detail.contains("Dock 中的 ChatGPT"), "提示小浮窗不算主窗并引导点Dock")
            check(!model.detail.contains("layer 0") && !model.detail.contains("PID"), "用户提示不暴露层级/PID技术词")
            check(model.detail.count <= 72, "恢复说明足够短，可容纳原卡片三行内（实际\(model.detail.count)字符）")
            check(model.showsWakeRecoveryActions && model.manualActionInProgress == false, "保留两种人工按钮且当前可点")
        }

        await run("W3 首次激活前的第三应用保护与公开reopen固定安全选项") {
            check(SystemLauncherDriver.activationRespectsUser(targetPID: 10, targetIsActive: true, frontmostPID: 99, selfPID: 20), "目标已在前台可继续核实")
            check(SystemLauncherDriver.activationRespectsUser(targetPID: 10, targetIsActive: false, frontmostPID: 20, selfPID: 20), "本助手仍在前台可首次激活")
            check(SystemLauncherDriver.activationRespectsUser(targetPID: 10, targetIsActive: false, frontmostPID: 10, selfPID: 20), "目标自己前台可激活")
            check(!SystemLauncherDriver.activationRespectsUser(targetPID: 10, targetIsActive: false, frontmostPID: 99, selfPID: 20), "探测等待期间用户切到第三应用则跳过首次激活")
            let options = SystemLauncherDriver.reopenSendOptions
            let raw = options.rawValue
            check(options.contains(.noReply) && options.contains(.neverInteract) && options.contains(.dontRecord), "固定保留不回复/不交互/不记入最近项目")
            check(raw & NSAppleEventDescriptor.SendOptions(rawValue: UInt(kAEDoNotPromptForUserConsent)).rawValue != 0, "固定保留不提示授权标志")
            for reason in WakeRecoveryReason.allCases {
                let text = reason.explanation() + reason.guidance
                check(text.count <= 72, "\(reason) 的恢复文案约三行内（\(text.count)字符）")
                check(!text.contains("PID") && !text.contains("layer") && !text.contains("activateAllWindows") && !text.contains("裸 open"), "\(reason) 文案不含内部技术词")
            }
            let smallText = WakeRecoveryReason.noMainWindow.explanation(
                snapshot: WindowSnapshot(appIsHidden: false, appIsActive: true, mainWindowCount: 0,
                                         visibleMainWindowCount: 0, ignoredSmallWindowCount: 2, frontmostIsCodexLink: false)
            )
            check(smallText.contains("只发现小浮窗") && !smallText.contains("PID"), "用户只看到易懂的小浮窗现象")
        }

        await run("W4 隐藏且原生unhide返回false仍继续activate，以事后真实可见为准成功，复用提示约700ms") {
            let p = ChatGPTProcess(pid: 8201, startTime: "synthetic-123-start-B")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            d.windowState = .observed(.hidden)
            d.windowAfterActivate = .observed(.foreground)
            d.unhideReturnValue = false
            let model = LauncherModel(driver: d)
            await model.connect()
            check(d.unhideCalls == [p] && d.activateCalls == [p], "先请求原生unhide再activate，未因false提前退出")
            check(d.reopenCalls.isEmpty, "首次激活后已确认前景主窗，不发送reopen")
            check(model.phase == .success && model.wakeRecoveryReason == nil && d.autoExitCount == 1, "实际可见后成功并自动退出")
            check(d.windowObservationCount == 1, "成功来自事后窗口元数据证据")
            check(Array(d.pauseDurations.suffix(2)) == [700, 700], "复用成功核实后约700ms提示，同时保留700ms观察等待")
            check(d.terminateCalls.isEmpty && d.launchCalls.isEmpty, "无重启无新启动")
        }

        await run("W5 最小化：首次activate未显示，第二次不重复activate而是仅向原实例reopen，可见后成功") {
            let p = ChatGPTProcess(pid: 8301, startTime: "synthetic-123-start-C")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            d.windowState = .observed(.minimized)
            d.windowAfterReopen = .observed(.foreground)
            let model = LauncherModel(driver: d)
            await model.connect()
            check(d.activateCalls == [p] && d.reopenCalls == [p], "首次activate一次，第二线reopen一次")
            check(d.events.filter { $0.hasPrefix("activateAttempt:") }.count == 1, "绝不重复activate")
            check(d.events.filter { $0.hasPrefix("reopenRequest:") }.count == 1, "reopen不连发")
            check(model.phase == .success && d.autoExitCount == 1 && d.launchCalls.isEmpty && d.terminateCalls.isEmpty, "公开元数据确认后成功，无重启无新实例")
            check(Array(d.pauseDurations.suffix(3)) == [700, 700, 700], "两次观察等待各700ms，成功提示复用约700ms")
        }

        await run("W6 窗口已关闭但进程仍活着：首次activate无效后用原实例reopen恢复，成功提示约700ms") {
            let p = ChatGPTProcess(pid: 8401, startTime: "synthetic-123-start-D")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            d.windowState = .observed(.noWindow)
            d.windowAfterReopen = .observed(.foreground)
            let model = LauncherModel(driver: d)
            await model.connect()
            check(d.activateCalls == [p] && d.reopenCalls == [p], "原实例首次activate后仅一次reopen")
            check(d.launchCalls.isEmpty && d.processes.map(\.info) == [p], "没有启动第二个实例或自动重启")
            check(model.phase == .success && d.autoExitCount == 1 && Array(d.pauseDurations.suffix(3)) == [700, 700, 700], "可见后成功，复用提示约700ms")
        }

        await run("W7 唤醒始终无法确认：最多一次activate加一次reopen，随后停留提示不清空，不循环抢焦点") {
            let p = ChatGPTProcess(pid: 8501, startTime: "synthetic-123-start-E")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            d.windowState = .observed(.hidden)
            let model = LauncherModel(driver: d)
            await model.connect()
            check(d.activateCalls == [p] && d.reopenCalls == [p] && d.windowObservationCount == 2, "上限正好两次不同层请求、两次观察")
            check(model.phase == .failure && model.wakeRecoveryReason == .hidden && d.autoExitCount == 0, "无法确认即停留人工态")
            check(d.launchCalls.isEmpty && d.terminateCalls.isEmpty && d.processes.map(\.info) == [p], "无重启无第二实例无终止")
            check(d.pauseDurations.filter { $0 == 700 }.count == 2 && d.pauseDurations.filter { $0 == 1300 }.isEmpty, "失败不进入成功提示dwell")
            try? await Task.sleep(nanoseconds: 30_000_000)
            check(d.activateCalls.count == 1 && d.reopenCalls.count == 1, "返回人工态后没有后台自动重试")
        }

        await run("W8 reopen被系统拒绝或发送失败：不再发送，明确失败提示并保留人工操作") {
            let p = ChatGPTProcess(pid: 8601, startTime: "synthetic-123-start-F")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            d.windowState = .observed(.minimized)
            d.reopenOutcomeOverride = .failed
            let model = LauncherModel(driver: d)
            await model.connect()
            check(d.activateCalls == [p] && d.reopenCalls == [p] && d.windowObservationCount == 1, "失败后不重发不继续观察循环")
            check(model.phase == .failure && model.wakeRecoveryReason == .reopenFailed && d.autoExitCount == 0, "明确系统未能请求重新显示")
            check(model.detail.contains("系统未能请 ChatGPT 原窗口重新显示") && model.detail.contains("Dock 中的 ChatGPT"), "有易懂失败说明、Dock引导及人工按钮语义")
            check(model.detail.count <= 72, "失败说明保持简短")
            check(d.launchCalls.isEmpty && d.terminateCalls.isEmpty, "不裸open不重启")
        }

        await run("W9 首次激活后用户切到其他应用：窗口可见也不再抢回，不发送reopen") {
            let p = ChatGPTProcess(pid: 8701, startTime: "synthetic-123-start-G")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            d.onActivate = { driver, _ in driver.windowState = .observed(.backgroundVisible) }
            let model = LauncherModel(driver: d)
            await model.connect()
            check(d.activateCalls == [p] && d.reopenCalls.isEmpty, "检测到主动切走后绝不再reopen")
            check(model.phase == .failure && model.wakeRecoveryReason == .userSwitchedAway && d.autoExitCount == 0, "不报成功不自动退出，转人工")
            check(model.detail.contains("前台已不是 ChatGPT") && model.detail.contains("已停止自动唤醒"), "中性说明前台已变，不臆测用户意图")
            check(!model.detail.contains("主动切") && !model.detail.contains("你已"), "不把切换写成对用户动机的猜测")
            check(model.detail.count <= 72, "前台切换提示简短")
            check(d.launchCalls.isEmpty && d.terminateCalls.isEmpty, "零重启零新实例")
        }

        await run("W10 等待隐藏唤醒时前台已变第三应用：不把reopen作为第二次尝试抢回") {
            let p = ChatGPTProcess(pid: 8801, startTime: "synthetic-123-start-H")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            let thirdOwnedHidden = WindowSnapshot(
                appIsHidden: true, appIsActive: false, mainWindowCount: 1, visibleMainWindowCount: 0,
                ignoredSmallWindowCount: 0, frontmostIsCodexLink: false
            )
            d.windowState = .observed(thirdOwnedHidden)
            let model = LauncherModel(driver: d)
            await model.connect()
            check(d.activateCalls == [p] && d.reopenCalls.isEmpty, "观察到第三应用后不进行第二次请求")
            check(model.phase == .failure && model.wakeRecoveryReason == .userSwitchedAway && d.autoExitCount == 0, "停下等待人工决定")
        }

        await run("W11 reopen等待期间用户切走：即使开始显现也不报前台成功，不重发") {
            let p = ChatGPTProcess(pid: 8851, startTime: "synthetic-123-start-I")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            d.windowState = .observed(.minimized)
            d.windowAfterReopen = .observed(.foreground)
            d.onPause = { driver, _ in
                if driver.reopenCalls.count == 1 && driver.pauseDurations.last == 700 {
                    driver.windowState = .observed(.backgroundVisible)
                }
            }
            let model = LauncherModel(driver: d)
            await model.connect()
            check(d.activateCalls == [p] && d.reopenCalls == [p], "只一次activate一次reopen")
            check(model.phase == .failure && model.wakeRecoveryReason == .userSwitchedAway && d.autoExitCount == 0, "最终元数据为其他应用前台，不成功不退出")
            check(d.launchCalls.isEmpty && d.terminateCalls.isEmpty, "无自动重启")
        }

        await run("W12 reopen发送前驱动复核发现用户切走/已出现主窗：跳过而非误发，后者按当前可见证据成功") {
            let p = ChatGPTProcess(pid: 8901, startTime: "synthetic-123-start-J")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            d.windowState = .observed(.minimized)
            d.reopenOutcomeOverride = .skippedUserSwitchedAway
            let stopped = LauncherModel(driver: d)
            await stopped.connect()
            check(d.reopenCalls == [p] && stopped.wakeRecoveryReason == .userSwitchedAway && d.autoExitCount == 0, "驱动确认已切走，模型不再尝试")

            let d2 = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            d2.windowState = .observed(.noWindow)
            d2.reopenOutcomeOverride = .skippedAlreadyVisible
            d2.onReopen = { driver, _, _ in driver.windowState = .observed(.foreground) }
            let already = LauncherModel(driver: d2)
            await already.connect()
            check(d2.reopenCalls == [p] && already.phase == .success && d2.autoExitCount == 1, "假想发送前窗口已出现则驱动跳过；仍以实际元数据确认成功")
        }

        await run("W13 reopen请求竞态：代理关闭则旧结果作废并按新状态失败；原身份被替换则重新确认，不误报成功") {
            let p1 = ChatGPTProcess(pid: 8951, startTime: "synthetic-123-start-K")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p1, proxy: proxyA)])
            d.windowState = .observed(.minimized)
            d.onReopen = { driver, _, _ in
                driver.proxy = nil
                driver.windowState = .observed(.foreground)
            }
            let model = LauncherModel(driver: d)
            await model.connect()
            check(d.reopenCalls == [p1] && d.autoExitCount == 0 && model.phase == .failure, "代理在await中关闭，可见性旧结果不能宣告成功")
            check(model.diagnosis == .systemProxyClosed && d.launchCalls.isEmpty && d.terminateCalls.isEmpty, "按当前代理关闭失败，无新启动/终止")

            let p2 = ChatGPTProcess(pid: 8999, startTime: "synthetic-123-start-L")
            let d2 = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p1, proxy: proxyA)])
            d2.windowState = .observed(.minimized)
            d2.onReopen = { driver, _, _ in driver.processes = [driver.wrong(p2)] }
            let raced = LauncherModel(driver: d2)
            let task = Task { await raced.connect() }
            let prompt = await waitForConfirmation(raced)
            check(prompt && raced.confirmationMessage.contains("PID 8999") && d2.reopenCalls == [p1], "原身份被替换后回到新身份确认")
            check(d2.autoExitCount == 0 && d2.launchCalls.isEmpty, "旧reopen结果不用于新身份，未启动")
            raced.answerRestartConfirmation(false)
            await task.value
            check(raced.phase == .cancelled && d2.terminateCalls.isEmpty, "取消后无额外信号")
        }

        await run("W14 窗口元数据不可读：不猜成功也不发reopen，保留人工操作且提示易懂") {
            let p = ChatGPTProcess(pid: 9001, startTime: "synthetic-123-start-M")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            d.windowAfterActivate = .failure(.windowMetadataUnavailable)
            let model = LauncherModel(driver: d)
            await model.connect()
            check(d.activateCalls == [p] && d.reopenCalls.isEmpty, "无法确认主窗是否已存在时不冒险发reopen")
            check(model.phase == .failure && model.wakeRecoveryReason == .metadataUnavailable && d.autoExitCount == 0, "无法确认停留人工态")
            check(model.detail.contains("无法确认 ChatGPT 主窗口是否已显示") && model.detail.contains("Dock 中的 ChatGPT"), "提示说明暂时无法确认并给人工路径")
            check(!model.detail.contains("PID") && !model.detail.contains("layer") && !model.detail.contains("activateAllWindows") && !model.detail.contains("裸 open"), "无内部技术词")
            check(model.detail.count <= 72, "元数据不可读提示简短")
            check(model.showsWakeRecoveryActions && d.launchCalls.isEmpty && d.terminateCalls.isEmpty, "保留人工选择且无重启/终止")
        }

        await run("W15 手动重新显示：自动失败后重新核验，单飞防连点，首次activate可见即成功并约700ms退出") {
            let p = ChatGPTProcess(pid: 9101, startTime: "synthetic-123-start-N")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            d.windowState = .observed(.hidden)
            let model = LauncherModel(driver: d)
            await model.connect()
            check(model.wakeRecoveryReason == .hidden && d.activateCalls.count == 1 && d.reopenCalls.count == 1, "先处于自动失败人工态")
            let envBefore = d.environmentCheckCount
            d.windowState = .observed(.hidden)
            d.windowAfterActivate = .observed(.foreground)
            d.windowAfterReopen = nil
            model.retryShowWindow()
            model.retryShowWindow()
            model.retryShowWindow()
            check(model.manualActionInProgress, "点击后同步进入单飞，连点不能发起多任务")
            let exited = await waitUntil { d.autoExitCount == 1 }
            check(exited && model.phase == .success && model.wakeRecoveryReason == nil, "手动重新核验后成功")
            check(d.activateCalls.count == 2 && d.reopenCalls.count == 1, "手动只追加一次activate；已可见不追加reopen")
            check(d.environmentCheckCount >= envBefore + 2, "手动请求前后重新读取代理环境")
            check(Array(d.pauseDurations.suffix(2)) == [700, 700], "手动成功复用提示约700ms")
            check(d.launchCalls.isEmpty && d.terminateCalls.isEmpty, "手动恢复无自动重启/终止")
        }

        await run("W16 手动重新显示也可用reopen：首次仍无主窗，再仅发一次给原实例，最终可见才成功") {
            let p = ChatGPTProcess(pid: 9201, startTime: "synthetic-123-start-O")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            d.windowState = .observed(.noWindow)
            let model = LauncherModel(driver: d)
            await model.connect()
            check(model.wakeRecoveryReason == .noMainWindow && d.activateCalls.count == 1 && d.reopenCalls.count == 1, "自动阶段失败于主窗不可确认")
            d.windowAfterReopen = .observed(.foreground)
            let envBefore = d.environmentCheckCount
            model.retryShowWindow()
            let exited = await waitUntil { d.autoExitCount == 1 }
            check(exited && model.phase == .success && model.wakeRecoveryReason == nil, "手动reopen后实际元数据可见才成功")
            check(d.activateCalls.count == 2 && d.reopenCalls.count == 2, "每次显式点击最多一次activate加一次reopen")
            check(d.environmentCheckCount >= envBefore + 4, "手动请求前、首次观察后、reopen前及reopen后均重新核验代理环境")
            check(d.launchCalls.isEmpty && d.terminateCalls.isEmpty && d.processes.map(\.info) == [p], "始终原实例无重启")
            check(Array(d.pauseDurations.suffix(3)) == [700, 700, 700], "两次观察等待加约700ms提示")
        }

        await run("W17 手动重新显示前置复核失败：代理关闭或环境不匹配时有明确提示、自动请求次数不增加") {
            let p = ChatGPTProcess(pid: 9301, startTime: "synthetic-123-start-P")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            d.windowState = .observed(.hidden)
            let model = LauncherModel(driver: d)
            await model.connect()
            d.proxy = nil
            model.retryShowWindow()
            let firstDone = await waitUntil { !model.manualActionInProgress }
            check(firstDone && model.phase == .failure && model.wakeRecoveryReason == .verificationChanged, "代理失效则拒绝发送窗口请求，仍留人工态")
            check(model.detail.contains("重新核验未通过") && model.detail.contains("系统代理已关闭或切换"), "明确提示失败原因")
            check(model.detail.contains("「重新显示窗口」") && model.detail.contains("直接退出仅关闭本助手") && model.detail.count <= 72, "简短说明重试与退出作用")
            check(d.activateCalls.count == 1 && d.reopenCalls.count == 1 && d.autoExitCount == 0, "手动复核失败没有新增窗口请求")
            d.proxy = proxyA
            d.environmentResultOverride = .mismatch
            model.retryShowWindow()
            let secondDone = await waitUntil { !model.manualActionInProgress }
            check(secondDone && d.activateCalls.count == 1 && d.reopenCalls.count == 1, "环境不匹配也不得发送")
            check(model.detail.contains("代理环境不再匹配") || model.detail.contains("环境"), "提示环境已变化")
            check(d.launchCalls.isEmpty && d.terminateCalls.isEmpty && d.autoExitCount == 0, "失败无副作用")
        }

        await run("W18 手动请求期间代理关闭：await后立即作废，不报成功不自动退出不追加reopen") {
            let p = ChatGPTProcess(pid: 9401, startTime: "synthetic-123-start-Q")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            d.windowState = .observed(.hidden)
            let model = LauncherModel(driver: d)
            await model.connect()
            d.windowAfterActivate = .observed(.foreground)
            d.onActivate = { driver, _ in driver.proxy = nil }
            model.retryShowWindow()
            let done = await waitUntil { !model.manualActionInProgress }
            check(done && model.phase == .failure && model.wakeRecoveryReason == .verificationChanged, "新代理状态使手动请求结果作废")
            check(d.activateCalls.count == 2 && d.reopenCalls.count == 1 && d.autoExitCount == 0, "只记录已发出的手动activate尝试，不再发reopen")
            check(model.detail.contains("系统代理已关闭或切换") && model.showsWakeRecoveryActions, "失败提示清楚并保留人工按钮")
        }

        await run("W19 直接退出仅关助手：防连点、复核不读环境、不发信号不启动不重启") {
            let p = ChatGPTProcess(pid: 9501, startTime: "synthetic-123-start-R")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            d.windowState = .observed(.hidden)
            let model = LauncherModel(driver: d)
            await model.connect()
            let envBefore = d.environmentCheckCount
            let activateBefore = d.activateCalls.count
            let reopenBefore = d.reopenCalls.count
            model.exitDirectly()
            model.exitDirectly()
            let exited = await waitUntil { d.autoExitCount == 1 }
            try? await Task.sleep(nanoseconds: 20_000_000)
            check(exited && d.autoExitCount == 1, "连点仅退出助手一次")
            check(d.environmentCheckCount == envBefore, "退出助手不读取原进程环境")
            check(d.activateCalls.count == activateBefore && d.reopenCalls.count == reopenBefore, "不再请求窗口")
            check(d.terminateCalls.isEmpty && d.launchCalls.isEmpty && d.processes.map(\.info) == [p], "不退出ChatGPT、不启动、不重启")
            check(model.headline == "正在退出 Codex Link" && model.detail.contains("不会退出、重启或激活 ChatGPT"), "退出文案不混淆作用对象")
        }

        await run("W20 成功提示延迟：复用约700ms、新启动约1300ms；打开旧自动退出失效于手动失败") {
            let p = ChatGPTProcess(pid: 9601, startTime: "synthetic-123-start-S")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            d.windowState = .observed(.hidden)
            d.windowAfterActivate = .observed(.foreground)
            let reused = LauncherModel(driver: d)
            await reused.connect()
            check(reused.phase == .success && Array(d.pauseDurations.suffix(2)) == [700, 700], "已运行进程：700ms观察等待+700ms成功提示")

            let dn = MockLauncherDriver(proxy: proxyA)
            let fresh = LauncherModel(driver: dn)
            await fresh.connect()
            check(fresh.phase == .success && Array(dn.pauseDurations.suffix(2)) == [700, 1300], "新启动：700ms观察等待+1300ms成功提示")
            check(dn.autoExitCount == 1, "新启动仍自动退出")

            let dg = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            dg.windowState = .observed(.hidden)
            dg.windowAfterActivate = .observed(.foreground)
            dg.dwellSuspensionNanoseconds = 220_000_000
            let guardModel = LauncherModel(driver: dg)
            let autoTask = Task { await guardModel.connect() }
            let successReached = await waitUntil { guardModel.phase == .success && dg.windowObservationCount >= 1 }
            check(successReached && dg.autoExitCount == 0, "旧自动退出正等待约700ms dwell")
            dg.proxy = nil
            guardModel.openChatGPT()
            let manualFailed = await waitUntil { guardModel.wakeRecoveryReason != nil && !guardModel.manualActionInProgress }
            await autoTask.value
            check(manualFailed && guardModel.phase == .failure && guardModel.wakeRecoveryReason == .verificationChanged, "手动立即失败进入人工态")
            check(dg.autoExitCount == 0, "手动动作已使旧自动退出失效：即使手动标志已复位也不得自动退出")
            check(dg.activateCalls.count == 1 && dg.reopenCalls.isEmpty, "自动只做过一次activate，手动提前失败未追加窗口请求")
        }

        await run("W21 手动第一次窗口观察await期间代理环境由匹配变为mismatch：reopen前显式复核拦截，不发送第二请求") {
            let p = ChatGPTProcess(pid: 9651, startTime: "synthetic-123-start-T")
            let d = MockLauncherDriver(proxy: proxyA, processes: [dummyExpected(info: p, proxy: proxyA)])
            d.windowState = .observed(.minimized)
            let model = LauncherModel(driver: d)
            await model.connect()
            check(model.wakeRecoveryReason == .minimizedOrOffscreen && d.windowObservationCount == 2, "自动阶段两次观察后转人工")
            check(d.activateCalls.count == 1 && d.reopenCalls.count == 1, "自动阶段各一次请求")
            let envBefore = d.environmentCheckCount
            d.onWindowObservation = { driver, count in
                // Manual first windowVisibility is observation #3. Environment was matched just
                // before this await; it changes while this observation is pending.
                if count == 3 { driver.environmentResultOverride = .mismatch }
            }
            model.retryShowWindow()
            let finished = await waitUntil { !model.manualActionInProgress }
            check(finished && model.phase == .failure && model.wakeRecoveryReason == .verificationChanged, "手动核验转为失败并留在人工态")
            check(d.windowObservationCount == 3, "只到手动第一次窗口观察，没有继续第二次")
            check(d.environmentCheckCount >= envBefore + 3, "重开前重新调用环境核验并观察到mismatch")
            check(d.activateCalls.count == 2 && d.reopenCalls.count == 1, "手动仅首次activate；reopen调用数保持自动阶段的一次")
            check(model.detail.contains("代理环境已变化") && model.detail.contains("未请求重新显示"), "明确提示环境变化且未发第二请求")
            check(d.autoExitCount == 0 && d.launchCalls.isEmpty && d.terminateCalls.isEmpty, "不成功不退出不重启")
        }

        let report: [String: Any] = [
            "version": "1.2.3-test-build6",
            "mode": "isolated in-memory driver, pure public-metadata classifier and scripted transport; plus explicitly synthetic local helper processes only. No real ChatGPT process control, NSRunningApplication call, NSAppleEvent send, launcher, URLSession or system-proxy changes.",
            "passed": passed,
            "failed": failed,
            "tests": reports
        ]
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]),
           let text = String(data: data, encoding: .utf8) {
            let reportPath = ProcessInfo.processInfo.environment["CODEXLINK_TEST_REPORT"]
                ?? (FileManager.default.currentDirectoryPath + "/Build/test-results.json")
            try? text.write(toFile: reportPath, atomically: true, encoding: .utf8)
            print("\n===== TEST SUMMARY =====")
            print("passed=\(passed) failed=\(failed)")
            for item in reports { print("\(item["passed"] as? Bool == true ? "PASS" : "FAIL")  \(item["name"] as? String ?? "")") }
        }
        exit(failed == 0 ? 0 : 1)
    }

    // Helpers used before @MainActor main initializes local drivers.
    @MainActor
    static func dummyWrong(info: ChatGPTProcess) -> MockLauncherDriver.Running {
        .init(info: info, environment: "HTTPS_PROXY=http://127.0.0.1:9999 (simulated old proxy)")
    }
    @MainActor
    static func dummyExpected(info: ChatGPTProcess, proxy: ProxyConfig) -> MockLauncherDriver.Running {
        .init(info: info, environment: MockLauncherDriver.expectedEnvironment(for: proxy))
    }
}
