import Foundation
import Darwin

/// Bounded, concurrent capture for short-lived helper processes.
///
/// Safety properties:
/// - stdout and stderr are drained concurrently while the child runs;
/// - captured bytes are capped, but excess bytes are still drained;
/// - the child runs in its own process group and the whole group is terminated on timeout;
/// - this type never logs commands, arguments, inherited environment or captured text.
enum Shell {
    enum Termination: Equatable, Sendable {
        case exited
        case timedOut
        case launchFailed
        case waitFailed
        /// The leader exited, but a descendant inherited a pipe write end and had to be cleaned.
        case descendantsCleaned
        /// Output could not be drained after bounded cleanup; never treated as a clean exit.
        case outputIncomplete
    }

    struct Result: Equatable, Sendable {
        let status: Int32
        let output: String
        let termination: Termination
        let stdoutTruncated: Bool
        let stderrTruncated: Bool

        var timedOut: Bool { termination == .timedOut }
        var launchFailed: Bool { termination == .launchFailed }
        var anyTruncated: Bool { stdoutTruncated || stderrTruncated }
        var cleanExit: Bool { termination == .exited }
    }

    /// Backwards-compatible simple facade. New callers that need to distinguish a
    /// timeout/launch error from a real exit code should use `execute`.
    static func run(_ executable: String, _ arguments: [String]) -> (status: Int32, output: String) {
        let result = execute(executable, arguments)
        return (result.status, result.output)
    }

    /// Executes a helper without ever putting its environment on a command line or in a log.
    /// The caller is responsible for invoking this from a non-main thread/task.
    static func execute(
        _ executable: String,
        _ arguments: [String],
        timeout: TimeInterval = 10,
        outputLimit: Int = 1 << 20
    ) -> Result {
        let boundedLimit = max(1, outputLimit)
        let seconds = max(0.05, timeout)

        var outFDs: [Int32] = [-1, -1]
        var errFDs: [Int32] = [-1, -1]
        guard pipe(&outFDs) == 0 else {
            return Result(status: -1, output: "", termination: .launchFailed, stdoutTruncated: false, stderrTruncated: false)
        }
        guard pipe(&errFDs) == 0 else {
            close(outFDs[0]); close(outFDs[1])
            return Result(status: -1, output: "", termination: .launchFailed, stdoutTruncated: false, stderrTruncated: false)
        }

        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }

        posix_spawn_file_actions_adddup2(&actions, outFDs[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, errFDs[1], STDERR_FILENO)
        for fd in outFDs + errFDs { posix_spawn_file_actions_addclose(&actions, fd) }

        // Give the helper a private process group so timeout cleanup reaches descendants.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attributes, 0)

        let argvStrings = [executable] + arguments
        let duplicates = argvStrings.map { strdup($0) }
        // posix_spawn expects a flat NULL-terminated vector, not a Swift [Optional<...>] wrapper.
        let argv = UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>.allocate(capacity: duplicates.count + 1)
        for (index, pointer) in duplicates.enumerated() { argv[index] = pointer }
        argv[duplicates.count] = nil
        defer {
            duplicates.forEach { free($0) }
            argv.deallocate()
        }

        var pid: pid_t = 0
        let spawnStatus = executable.withCString { path in
            posix_spawn(&pid, path, &actions, &attributes, argv, environ)
        }
        // The parent must close both write ends even if spawn failed.
        close(outFDs[1]); close(errFDs[1])
        guard spawnStatus == 0, pid > 0 else {
            close(outFDs[0]); close(errFDs[0])
            return Result(status: -1, output: "", termination: .launchFailed, stdoutTruncated: false, stderrTruncated: false)
        }

        final class Collector: @unchecked Sendable {
            private let lock = NSLock()
            private let limit: Int
            private var data = Data()
            private var truncated = false

            init(limit: Int) { self.limit = limit }

            func append(_ bytes: UnsafeRawBufferPointer) {
                lock.lock(); defer { lock.unlock() }
                guard !bytes.isEmpty else { return }
                let room = max(0, limit - data.count)
                if room > 0 {
                    data.append(contentsOf: bytes.bindMemory(to: UInt8.self).prefix(min(room, bytes.count)))
                }
                if bytes.count > room { truncated = true }
            }

            func snapshot() -> (Data, Bool) {
                lock.lock(); defer { lock.unlock() }
                return (data, truncated)
            }
        }

        let outCollector = Collector(limit: boundedLimit)
        let errCollector = Collector(limit: boundedLimit)
        final class StopFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var stopped = false
            func stop() { lock.lock(); stopped = true; lock.unlock() }
            var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
        }
        let stopReaders = StopFlag()
        let readers = DispatchGroup()

        func drain(_ fd: Int32, into collector: Collector) {
            readers.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { close(fd); readers.leave() }
                let flags = fcntl(fd, F_GETFL, 0)
                _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
                var buffer = [UInt8](repeating: 0, count: 65_536)
                while true {
                    var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                    let ready = poll(&descriptor, 1, 50)
                    if ready > 0 {
                        while true {
                            let count = buffer.withUnsafeMutableBytes { raw in
                                Darwin.read(fd, raw.baseAddress, raw.count)
                            }
                            if count > 0 {
                                buffer.withUnsafeBytes { raw in
                                    collector.append(UnsafeRawBufferPointer(rebasing: raw.prefix(count)))
                                }
                            } else if count == 0 {
                                return
                            } else if errno == EINTR {
                                continue
                            } else {
                                break // EAGAIN or an unreadable descriptor
                            }
                        }
                    } else if ready < 0 && errno != EINTR {
                        return
                    }
                    // A stopped reader can never keep a helper thread blocked indefinitely.
                    if stopReaders.isStopped { return }
                }
            }
        }
        drain(outFDs[0], into: outCollector)
        drain(errFDs[0], into: errCollector)

        let deadline = DispatchTime.now().uptimeNanoseconds + UInt64(seconds * 1_000_000_000)
        var rawStatus: Int32 = 0
        var didExit = false
        var timedOut = false
        var waitFailed = false

        while true {
            let waited = waitpid(pid, &rawStatus, WNOHANG)
            if waited == pid {
                didExit = true
                break
            }
            if waited < 0 && errno != EINTR {
                waitFailed = true
                break
            }
            if DispatchTime.now().uptimeNanoseconds >= deadline {
                timedOut = true
                break
            }
            usleep(10_000)
        }

        var descendantsCleaned = false
        var outputIncomplete = false
        if timedOut || waitFailed {
            // Negative pid addresses the private group created above, including descendants.
            _ = Darwin.kill(-pid, SIGTERM)
            let grace = DispatchTime.now().uptimeNanoseconds + 250_000_000
            while !waitFailed && DispatchTime.now().uptimeNanoseconds < grace {
                let waited = waitpid(pid, &rawStatus, WNOHANG)
                if waited == pid { didExit = true; break }
                usleep(10_000)
            }
            // The leader may have exited on TERM while another member of the private group
            // ignored TERM. Always escalate against our created group, not only if waitpid
            // still reports the leader alive. The negative pid is the PGID we created above.
            // Even if waitpid itself failed, the child was created in this private group.
            // Escalate unconditionally so a wait error cannot orphan a running descendant.
            _ = Darwin.kill(-pid, SIGKILL)
            if !waitFailed && !didExit {
                _ = waitpid(pid, &rawStatus, 0)
                didExit = true
            }
        }

        // Normal case: every writer is gone and both readers see EOF immediately.
        if readers.wait(timeout: .now() + 0.15) == .timedOut {
            if !timedOut && !waitFailed {
                // The leader exited, but a background descendant inherited stdout/stderr.
                // Clean the whole private group so readers can finish and nothing stays resident.
                descendantsCleaned = true
                _ = Darwin.kill(-pid, SIGTERM)
                usleep(200_000)
                _ = Darwin.kill(-pid, SIGKILL)
            }
            if readers.wait(timeout: .now() + 0.35) == .timedOut {
                // Escaped/setsid descendant or stubborn pipe holder: bound the join and make
                // poll-based readers stop. Stopping early means captured output is incomplete
                // even though the threads subsequently observe the flag and exit promptly.
                outputIncomplete = true
                stopReaders.stop()
                _ = readers.wait(timeout: .now() + 0.5)
            }
        }

        let (outData, outTruncated) = outCollector.snapshot()
        let (errData, errTruncated) = errCollector.snapshot()
        let text = String(decoding: outData, as: UTF8.self) + String(decoding: errData, as: UTF8.self)

        if waitFailed {
            return Result(status: -3, output: text, termination: .waitFailed, stdoutTruncated: outTruncated, stderrTruncated: errTruncated)
        }
        if outputIncomplete {
            return Result(status: -4, output: text, termination: .outputIncomplete, stdoutTruncated: outTruncated, stderrTruncated: errTruncated)
        }
        if timedOut {
            return Result(status: -2, output: text, termination: .timedOut, stdoutTruncated: outTruncated, stderrTruncated: errTruncated)
        }
        if descendantsCleaned {
            let leaderStatus = Self.decodeExitStatus(rawStatus)
            return Result(status: leaderStatus, output: text, termination: .descendantsCleaned, stdoutTruncated: outTruncated, stderrTruncated: errTruncated)
        }
        let exitCode = Self.decodeExitStatus(rawStatus)
        return Result(status: exitCode, output: text, termination: .exited, stdoutTruncated: outTruncated, stderrTruncated: errTruncated)
    }

    /// Darwin's WIFEXITED/WEXITSTATUS/WIFSIGNALED/WTERMSIG are C macros unavailable to Swift.
    private static func decodeExitStatus(_ raw: Int32) -> Int32 {
        let signalBits = raw & 0x7f
        if signalBits == 0 { return (raw >> 8) & 0xff }
        if signalBits != 0x7f { return 128 + signalBits }
        return -1
    }
}
