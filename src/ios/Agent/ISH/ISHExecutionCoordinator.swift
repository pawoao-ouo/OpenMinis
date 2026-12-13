import Foundation
import SQLite3
import os.log

private let logger = AppLogger(category: "ISHCoordinator")

/// Result of a coordinated shell command execution.
struct ISHCommandResult {
    let output: String
    let exitCode: Int
}

/// [T-bridge-kill] 单命令的 resume 所有权盒：completion / 超时 / pid<0
/// 三条原有路径与任务取消 handler 共用"恰好一次 resume"。
/// 取消 handler 是 @Sendable，不能捕获 runCommand 闭包里的局部
/// claimResume 函数，所以锁、标记与 continuation 都搬到这个盒子里；
/// resume 一律在锁外执行（沿用 T-ish-continuation-double-resume 的教训：
/// 锁内 resume 等于在持锁时跑任意调用方代码）。
/// 只杀本命令自己的 pid——同会话里并发的其他命令不受影响。
/// 每条命令一个盒子，无跨命令竞争。
final class ISHCommandResumeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<ISHCommandResult, Error>?
    private var resumed = false
    /// 已知的进程组根 pid；0 = 进程还没创建出来。
    private var pid: Int32 = 0
    /// pid 未知时到来的取消请求（落在创建窗口内）；setup 路补兑现。
    private var cancelRequested = false

    func store(_ c: CheckedContinuation<ISHCommandResult, Error>) {
        lock.lock()
        continuation = c
        lock.unlock()
    }

    func setPid(_ p: Int32) {
        lock.lock()
        pid = p
        lock.unlock()
    }

    /// 恰好一个调用者拿走 resume 权；在锁外 resume。
    func claim() -> CheckedContinuation<ISHCommandResult, Error>? {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed, let c = continuation else { return nil }
        resumed = true
        continuation = nil
        return c
    }

    /// @Sendable 取消 handler 入口：pid 已知就地杀进程组并以
    /// CancellationError 唤醒；pid 还没出来只记请求，setup 路在拿到
    /// pid 后立刻补杀（见 consumePendingCancel）。
    func handleCancel() {
        lock.lock()
        cancelRequested = true
        guard !resumed, let c = continuation, pid > 0 else {
            lock.unlock()
            return
        }
        resumed = true
        continuation = nil
        let p = pid
        lock.unlock()
        // [A-02] onCancel 可能在任意线程（含主线程）触发，杀进程一律丢给 killQueue。
        ISHExecutionCoordinator.killQueue.async { ISHShellExecutor.killProcessGroup(p) }
        // [A-03] kill 被 pids_lock 堵死时，finalize 不能陪着无限等；幂等，兜底一次。
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
            ISHShellExecutor.finalizeTimedOutPid(p)
        }
        c.resume(throwing: CancellationError())
    }

    /// setup 路：pid 刚拿到时，兑现在创建窗口内到达的取消。
    /// 返回非 nil 时调用方必须立刻杀进程组、resume 并 return。
    func consumePendingCancel() -> CheckedContinuation<ISHCommandResult, Error>? {
        lock.lock()
        defer { lock.unlock() }
        guard cancelRequested, !resumed, let c = continuation else { return nil }
        resumed = true
        continuation = nil
        return c
    }
}

/// Errors specific to the execution coordinator.
enum ISHCoordinatorError: Error, LocalizedError {
    case kernelNotBooted
    case noSession

    var errorDescription: String? {
        switch self {
        case .kernelNotBooted: return "iSH kernel is not booted"
        case .noSession: return "No session ID provided"
        }
    }
}

/// Global coordinator for iSH shell execution. Commands run concurrently
/// — across sessions AND within the same session — because each
/// `executeExecutable("/bin/sh", stdinData:…, fsContext:…)` call forks
/// a fresh sh process with its own PID, its own stdin/stdout/stderr
/// pipes, and a per-process fs_context routing token. There is no
/// shared PTY or shell instance to serialize behind.
///
/// `perSessionInflight` is retained ONLY for stop / preempt bookkeeping
/// (so the stop button can enumerate every live PID for the session and
/// kill them). The historical FIFO wait-for-head logic was removed
/// 2026-05-25 because it made concurrent tool dispatch (TaskGroup
/// fan-out of N shell_execute calls) silently serialize at the
/// coordinator, defeating the upper-layer parallelism.
actor ISHExecutionCoordinator {
    static let shared = ISHExecutionCoordinator()

    // MARK: - State

    /// Tracks the most recently mounted session — kept for backward compat
    /// with consumers that still rely on `mountedSessionIdSnapshot`. Once the
    /// change-event tracker is fully migrated to fs_context based routing
    /// this field can go away.
    private(set) var mountedSessionId: String? {
        didSet {
            Self.mountedSidLock.lock()
            Self.mountedSidStorage = mountedSessionId
            Self.mountedSidLock.unlock()
        }
    }

    /// Per-session ordered queue of in-flight execute() PIDs. The head is
    /// the currently-running command for that session; the tail is the next
    /// to run. A session can only have one shell at a time today; cross-
    /// session commands run concurrently.
    private struct InflightExec {
        let id: UUID
        var pid: Int32 = 0
        let startTime: Date
        var preempted: Bool = false
        var waiterContinuation: CheckedContinuation<Void, Error>?
    }
    private var perSessionInflight: [String: [InflightExec]] = [:]

    /// Set of sessions for which the static (memory/skills/shared)
    /// mount layer has been initialized. The per-session 4 buckets are now
    /// handled by MinisFsRouter's hook, not by bind_mount, so they don't
    /// need to be re-mounted on session switch.
    private var staticMountsInitialized: Set<String> = []

    /// [T-ish-mount-retry 12-03] 已初始化过之后，缺目录最多补挂几次。
    /// 不设上限会在某些机型上变成每条命令都全量重挂。
    private var mountRepairAttempts = 0

    /// Maps linux mount paths (e.g. "/var/minis/memory") to their host
    /// persistent URLs. Holds only the static (global) mounts today.
    /// Per-session buckets are no longer in this map; use
    /// MinisFsRouter to resolve their host paths.
    private var mountedPaths: [String: URL] = [:]

    // MARK: - Constants

    private let preemptTimeout: TimeInterval = 600 // 10 minutes

    // MARK: - Public API

    /// Execute a shell command within a session's mount context.
    /// Fully concurrent — both cross-session AND same-session calls fan
    /// out in parallel. Each invocation forks an independent /bin/sh
    /// process with its own pipes and fs_context token; there is no
    /// shared PTY to serialize behind.
    /// [T-concurrent-tools 2026-05-25]
    func execute(
        sessionId: String,
        command: String,
        timeout: TimeInterval?,
        lineCallback: @escaping (String) -> Void,
        pidCallback: @escaping (Int32) -> Void
    ) async throws -> ISHCommandResult {
        guard ISHKernel.shared.isBooted else {
            throw ISHCoordinatorError.kernelNotBooted
        }

        // Register ourselves in the in-flight table purely for
        // stop/preempt visibility — we do NOT wait for prior entries.
        let myId = UUID()
        let head = InflightExec(id: myId, startTime: Date())
        perSessionInflight[sessionId, default: []].append(head)
        syncInflightPidSnapshot()

        // Install the dequeue defer immediately after the append (AE B-5):
        // checkCancellation below is the one throw point in this window,
        // and if it fires before a defer exists the entry stays in the
        // table as a phantom until the session terminates.
        defer {
            // Dequeue self. No waiters to wake — concurrent dispatch.
            if var queue = perSessionInflight[sessionId],
               let idx = queue.firstIndex(where: { $0.id == myId }) {
                queue.remove(at: idx)
                perSessionInflight[sessionId] = queue.isEmpty ? nil : queue
                syncInflightPidSnapshot()
            }
        }

        try Task.checkCancellation()

        // ［persona］F1: 先定人设，再挂载。挂载目标就是"这个人设的记忆目录"，
        // 顺序反了就会挂到"认不出人设"的兜底空目录里去，记忆看起来像丢了。
        // loadSession 正常已经记过；这里是没走 load 的会话（定时任务、子代理、
        // 重试）的兜底。查不到就留空，翻译层会 fail closed，绝不回退到别人的记忆。
        if MinisFsRouter.shared.persona(forSession: sessionId) == nil,
           let pid = await ChatStore.shared.personaId(for: sessionId) {
            MinisFsRouter.shared.notePersona(sessionId: sessionId, personaId: pid)
        }

        mountedSessionId = sessionId
        ensureStaticMountsInitialized(for: sessionId)

        let fsContext = MinisFsRouter.shared.context(for: sessionId)

        // [T-bridge-kill] 取消即真停：等命令的任务被取消时，杀掉本命令的
        // 进程组并以 CancellationError 唤醒——否则任务只在 Swift 层翻状态，
        // 沙箱里的进程跑到它自己的超时（30–120 秒）才停，而且挂起的
        // continuation 永远没人 resume（任务链泄漏）。只杀本命令自己的
        // pid，同会话并发的其他命令不受影响。
        let resumeBox = ISHCommandResumeBox()
        return try await withTaskCancellationHandler {
            try await self.runCommand(
                sessionId: sessionId,
                myId: myId,
                fsContext: fsContext,
                command: command,
                timeout: timeout,
                lineCallback: lineCallback,
                pidCallback: pidCallback,
                resumeBox: resumeBox
            )
        } onCancel: {
            resumeBox.handleCancel()
        }
    }

    /// Called from loadSession() for UI readiness. Per-session buckets are
    /// routed by MinisFsRouter's hook now (no bind-mount swap needed), so
    /// this just kicks off the one-time static mount layer and remembers
    /// the most-recently-active session for backward-compat consumers.
    func mountForSession(_ sessionId: String) {
        let booted = ISHKernel.shared.isBooted
        guard booted else {
            logger.warning("MOUNT mountForSession(\(sessionId)) skipped — kernel not booted")
            mountedSessionId = nil
            return
        }
        _ = MinisFsRouter.shared.context(for: sessionId)
        ensureStaticMountsInitialized(for: sessionId)
        mountedSessionId = sessionId
    }

    /// Ensure the static mount layer (memory/skills/shared)
    /// is in place. Safe to call repeatedly; idempotent at the iSH kernel level.
    func ensureMounted(for sessionId: String) {
        guard ISHKernel.shared.isBooted else {
            logger.warning("MOUNT ensureMounted(\(sessionId)) skipped — kernel not booted")
            return
        }
        ensureStaticMountsInitialized(for: sessionId)
        if mountedSessionId == nil { mountedSessionId = sessionId }
    }

    private func ensureStaticMountsInitialized(for sessionId: String) {
        // Static mounts are session-independent, but performMount needs a sid
        // to log against; once the first session has initialized them, all
        // others are no-ops. The per-session buckets are NOT touched here —
        // they're hooked by MinisFsRouter.
        //
        // [T-ish-mount-retry 12-03] 以前只要 staticMountsInitialized 非空就
        // 直接 return。第一次挂载时只要有一个目录（典型是 personas）失败，
        // 这个进程就再也不重试——iSH 里永远缺那一个，status 也停在旧快照。
        // 现在每次进来都对一遍，缺了补挂，最多补 3 次。
        if staticMountsInitialized.isEmpty {
            performMount(sessionId)
            staticMountsInitialized.insert(sessionId)
            return
        }

        let expected = [
            AIChatViewModel.minisMemoryLinuxDir,
            AIChatViewModel.minisSkillsLinuxDir,
            AIChatViewModel.minisSharedLinuxDir,
            AIChatViewModel.minisMcpServersLinuxDir,
            AIChatViewModel.minisStickersLinuxDir,
            AIChatViewModel.minisPersonasLinuxDir,
        ]
        let missing = expected.filter { mountedPaths[$0] == nil }
        guard !missing.isEmpty, mountRepairAttempts < 3 else { return }
        mountRepairAttempts += 1
        logger.warning("MOUNT repair #\(mountRepairAttempts): missing \(missing.joined(separator: ", "))")
        performMount(sessionId)
    }

    /// Resolve a Linux path under /var/minis/ to its current host URL.
    /// Tries the static bind-mount table first (memory/skills/shared),
    /// then falls back to MinisFsRouter for the per-
    /// session buckets. Per-session lookups need a sessionId because the
    /// router routes by fs_context; pass it via `sessionId` for those paths.
    func hostURL(for linuxPath: String, sessionId: String? = nil) -> URL? {
        for (prefix, hostBase) in mountedPaths {
            if linuxPath == prefix {
                return hostBase
            }
            if linuxPath.hasPrefix(prefix + "/") {
                let sub = String(linuxPath.dropFirst(prefix.count + 1))
                let resolved = hostBase.appendingPathComponent(sub).standardized
                let basePath = hostBase.standardized.path
                // The caller controls `sub`: a "../" in it would walk out
                // of the mount into the rest of the app sandbox. Confine
                // the standardized result to the mount root.
                guard resolved.path == basePath || resolved.path.hasPrefix(basePath + "/") else { return nil }
                return resolved
            }
        }
        if let sid = sessionId ?? mountedSessionId,
           let url = MinisFsRouter.shared.hostURL(forGuest: linuxPath, sid: sid) {
            return url
        }
        return nil
    }

    /// Kill all currently-running commands across every session. Kept as the
    /// "broad stop" used by emergency cancel paths.
    /// [P0-7 · T-ish-killpg-main-thread-watchdog] 杀进程组一律走这条串行队列。
    ///
    /// killProcessGroup 要拿内核的 pids_lock，可能阻塞很久。以前它在主线程上跑，
    /// 真机崩过：主线程卡在 __psynch_mutexwait / killProcessGroup 里，CPU 才花了
    /// 0.069s，纯粹是被阻塞，看门狗随后把 App 杀了。串行是故意的：并发扫描只会在
    /// 同一把内核锁上抢，等待时间翻倍而不是变短。
    static let killQueue = DispatchQueue(label: "com.openminis.ish.killpg", qos: .userInitiated)

    func stopCurrentCommand() {
        for (sid, queue) in perSessionInflight {
            for entry in queue where entry.pid > 0 {
                let pid = entry.pid
                logger.info("Coordinator stopping command pid=\(pid) sid=\(sid)")
                Self.killQueue.async { ISHShellExecutor.killProcessGroup(pid) }
            }
        }
    }

    /// Kill any in-flight command(s) for the given session only. Used by the
    /// per-session cancel path.
    func stopCurrentCommand(sessionId: String) {
        guard let queue = perSessionInflight[sessionId] else { return }
        for entry in queue where entry.pid > 0 {
            let pid = entry.pid
            logger.info("Coordinator stopping command pid=\(pid) sid=\(sessionId)")
            Self.killQueue.async { ISHShellExecutor.killProcessGroup(pid) }
        }
    }

    /// Drop in-flight state when a session is deleted/cleared. Does not kill
    /// processes — the caller should stopCurrentCommand(sessionId:) first if
    /// it wants a hard stop.
    func sessionDidTerminate(sessionId: String) {
        perSessionInflight[sessionId] = nil
        syncInflightPidSnapshot()
        staticMountsInitialized.remove(sessionId)
        // ［persona］F1: forget the terminated session's persona mapping
        // (its fs_context token stays valid — session ids are never reused).
        MinisFsRouter.shared.dropSession(sessionId)
        if mountedSessionId == sessionId { mountedSessionId = nil }
    }

    // MARK: - Private

    /// Kill the head command in `sessionId`'s queue if it has exceeded the
    /// preempt timeout AND has at least one waiter queued behind it.
    @discardableResult
    private func preemptIfNeeded(sessionId: String) -> Bool {
        guard let queue = perSessionInflight[sessionId],
              queue.count >= 2,
              let head = queue.first,
              head.pid > 0,
              Date().timeIntervalSince(head.startTime) >= preemptTimeout
        else { return false }
        logger.warning("Preempting command (pid \(head.pid), sid \(sessionId)) — exceeded \(self.preemptTimeout)s with \(queue.count - 1) waiter(s)")
        ISHShellExecutor.killProcess(head.pid, withSignal: 15)
        return true
    }

    /// Remove a cancelled waiter from its session queue.
    private func cancelInflightWaiter(sessionId: String, id: UUID) {
        guard var queue = perSessionInflight[sessionId],
              let idx = queue.firstIndex(where: { $0.id == id })
        else { return }
        let entry = queue.remove(at: idx)
        perSessionInflight[sessionId] = queue.isEmpty ? nil : queue
        syncInflightPidSnapshot()
        entry.waiterContinuation?.resume(throwing: CancellationError())
    }

    /// Bridge ISHShellExecutor's callback API to async/await.
    private func runCommand(
        sessionId: String,
        myId: UUID,
        fsContext: UInt64,
        command: String,
        timeout: TimeInterval?,
        lineCallback: @escaping (String) -> Void,
        pidCallback: @escaping (Int32) -> Void,
        resumeBox: ISHCommandResumeBox
    ) async throws -> ISHCommandResult {
        // [P1-1] 默认超时只在一处定义，别在这里写死数字。
        //
        // [纵深防御] 这里再夹一层上限，不只靠 parseToolInput。
        // 这个入口还有别的调用方（OnDemandBash、HelperRunner、内部探测），
        // 它们不都经过工具的 JSON 解析；将来谁传进来一个 86400 或者
        // Double.nan，也应该被这里挡住而不是让命令挂一整天。
        // clampTimeout 对 nil 返回默认值，对超上限压到 1800，对非正数/NaN 走默认。
        let effectiveTimeout = ISHCommandLimits.clampTimeout(timeout)

        // Load user-defined env vars (nonisolated, reads from disk + Keychain)
        let customEnv = EnvVarStore.shared.allAsDict()

        // Feed the command as a script via stdin pipe to /bin/sh.
        // This avoids shell quoting issues with multi-line or special-char commands.
        // The command runs inside a subshell with stdin redirected to /dev/null,
        // so child processes (e.g. stdio MCP servers) get immediate EOF instead of
        // inheriting the spent pipe and hanging forever. Pipe input within the
        // command (e.g. echo "data" | cmd) still works because the shell creates
        // new pipes that override the subshell's fd 0.
        //
        // The `{ exec 0</dev/null; } 2>/dev/null` form only silences stderr for the
        // exec builtin itself (in case /dev/null is missing from meta.db), without
        // persistently redirecting the subshell's fd 2 — the command's own stderr
        // must still reach us so `--help` text and error messages are captured.
        // [T-heredoc-trailing-newline] The command is wrapped in a subshell and
        // must be followed by a NEWLINE before the closing `)`. Without it, a
        // command ending in a heredoc terminator (…\nEOF) becomes `…\nEOF)` —
        // the `)` glued onto the terminator line, so ash never recognises the
        // terminator and fails deterministically with
        // `unexpected end of file (expecting ")")`. A newline puts the closing
        // `)` on its own line; it is a no-op for every other command.
        let scriptContent = "cd /root\n({ exec 0</dev/null; } 2>/dev/null || true; \(command)\n)\n"
        let stdinData = scriptContent.data(using: .utf8)

        return try await withCheckedThrowingContinuation { continuation in
            resumeBox.store(continuation)
            // [T-ish-continuation-double-resume] `resumed` is read and written
            // from up to five different threads now (completion / sweeper /
            // pid<0 / timeout / task-cancel handler), so a bare `var` cannot
            // guard the continuation: the check and the set are separate
            // operations and two racers can both pass the check. Resuming a
            // CheckedContinuation twice is a fatalError — the EXC_BREAKPOINT
            // (SIGTRAP) crash reported 2026-08-14 21:26 on iOS 27 under
            // "github triggered action", i.e. a long command finishing right at
            // its timeout boundary.
            //
            // The racing paths and their queues:
            //   completion  — main queue, via processDidExit's dispatch_after
            //   completion  — GLOBAL UTILITY queue, via sweepStaleContexts →
            //                 finalizeContext (ISHShellExecutor.m:246); this is
            //                 why "both are on main" is not true
            //   pid < 0     — the calling thread, synchronously
            //   timeout     — main queue, via asyncAfter
            //   task cancel — any thread, via withTaskCancellationHandler
            //
            // The lock covers ONLY the test-and-set. `continuation.resume` is
            // deliberately called OUTSIDE it: that hands control back to the
            // suspended async function, and running it under a lock is exactly
            // the "arbitrary caller code while holding a lock" hazard that
            // ISHShellExecutor's own sweeper documents. Ownership lives in
            // ISHCommandResumeBox (per-call, so no cross-command contention)
            // because the @Sendable cancel handler can't capture a local
            // claim closure.
            var timeoutWork: DispatchWorkItem?

            // [P1-1] 把每条输出镜像一份，超时的时候把已经出的内容带回去。
            // 以前超时只回一句「timed out」，前面跑出多少全丢，模型等于摸黑。
            let partial = ISHPartialOutputBox()

            let pid = ISHShellExecutor.executeExecutable(
                "/bin/sh",
                arguments: nil,
                environment: customEnv.isEmpty ? nil : customEnv,
                stdinData: stdinData,
                fsContext: fsContext,
                lineCallback: { line, _ in
                partial.append(line)
                lineCallback(line)
            }, completion: { [weak self] result in
                guard let cont = resumeBox.claim() else { return }
                timeoutWork?.cancel()

                Task { await self?.recordInflightPid(sessionId: sessionId, id: myId, pid: 0) }

                var output = result.output
                let errOutput = result.errorOutput
                if !errOutput.isEmpty {
                    output += (output.isEmpty ? "" : "\n") + errOutput
                }

                if result.exitCode != 0 && !output.contains("exit code") {
                    output += "\n(exit code: \(result.exitCode))"
                }

                if output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    output = "(command completed with no output)"
                }

                logger.info("Command completed. Exit code: \(result.exitCode), output: \(output.count) chars")
                cont.resume(returning: ISHCommandResult(output: output, exitCode: Int(result.exitCode)))
            })

            if pid < 0 {
                guard let cont = resumeBox.claim() else { return }
                let errorMsg: String
                switch ISHShellExecutorError(rawValue: Int(pid)) {
                case .processCreationFailed:
                    errorMsg = "Failed to create process"
                case .execFailed:
                    errorMsg = "Failed to execute command"
                case .timeout:
                    errorMsg = "Command timed out"
                case .cancelled:
                    errorMsg = "Command cancelled"
                default:
                    errorMsg = "Execution error (code: \(pid))"
                }
                logger.error("ISHShellExecutor failed: \(errorMsg)")
                cont.resume(returning: ISHCommandResult(output: "Error: \(errorMsg)", exitCode: -1))
                return
            }

            // Record this call's timeout contract with the executor: its
            // leak guards (1h reader cap / 2h stale sweeper) must not reap
            // the command before this deadline — the tool timeout arrives
            // unbounded and may legitimately exceed both caps.
            ISHShellExecutor.recordTimeout(effectiveTimeout, forPid: pid)

            // Track PID
            Task { await self.recordInflightPid(sessionId: sessionId, id: myId, pid: pid) }
            pidCallback(pid)
            resumeBox.setPid(pid)

            // [T-bridge-kill] 取消落在"进程创建窗口"内时，cancel handler
            // 还拿不到 pid（只记了请求）；这里拿到 pid 后立刻补杀并唤醒，
            // 否则进程刚生下来就没人认领、跑到它自己的超时。
            if let cont = resumeBox.consumePendingCancel() {
                // 先把结果交回去，杀和收尾丢给 killQueue：主线程不许等 pids_lock。
                pidCallback(0)
                cont.resume(throwing: CancellationError())
                Self.killQueue.async {
                    ISHShellExecutor.killProcessGroup(pid)
                    ISHShellExecutor.finalizeTimedOutPid(pid)
                }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
                    ISHShellExecutor.finalizeTimedOutPid(pid)
                }
                return
            }

            // Timeout safety net
            let work = DispatchWorkItem { [weak self] in
                guard let cont = resumeBox.claim() else { return }
                // [P0-7] 先给结果，再杀进程。
                // killProcessGroup 要拿 pids_lock，可能无限阻塞；以前先杀后交结果，
                // 一条卡在宿主 I/O 里的命令能把后面所有超时和 Stop 一起堵住。
                // [T-ish-thread-leak] 杀的是整个进程组（pgid + 后代，SIGTERM→SIGKILL），
                // 不是只杀根 pid —— 只杀根会把子进程和它们的 emu 线程留下，越积越多。
                Task { await self?.recordInflightPid(sessionId: sessionId, id: myId, pid: 0) }
                pidCallback(0)
                logger.warning("Command timed out after \(effectiveTimeout)s — killing process group pid=\(pid) on killQueue")
                let snap = partial.snapshot()
                var timedOutOutput = snap.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if snap.dropped {
                    timedOutOutput = "…（中间部分因为输出太多被省略）\n" + timedOutOutput
                }
                let head = "(command timed out after \(Int(effectiveTimeout))s)"
                if timedOutOutput.isEmpty {
                    timedOutOutput = head + " — 没有任何输出"
                } else {
                    timedOutOutput = head + "。超时前已经输出的内容如下：\n" + timedOutOutput
                }
                cont.resume(returning: ISHCommandResult(output: timedOutOutput, exitCode: -1))
                Self.killQueue.async {
                    ISHShellExecutor.killProcessGroup(pid)
                    // [T-ish-shell-timeout-leak] 自己释放执行上下文：退出通知对已经
                    // 被回收的僵尸永远不会来，两条读线程会一直 polling 死管道，约三十次
                    // 超时就把并发队列耗光。放在 kill 之后，命令若其实已退出就是 no-op。
                    ISHShellExecutor.finalizeTimedOutPid(pid)
                }
                // [A-03] killQueue 是串行的，一次堵死的 kill 会把它后面全排住；
                // finalize 幂等，另给一条有界兜底，泄漏不再取决于 kill 能不能返回。
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) {
                    ISHShellExecutor.finalizeTimedOutPid(pid)
                }
            }
            timeoutWork = work
            DispatchQueue.main.asyncAfter(
                deadline: .now() + effectiveTimeout,
                execute: work
            )
        }
    }

    private func recordInflightPid(sessionId: String, id: UUID, pid: Int32) {
        guard var queue = perSessionInflight[sessionId],
              let idx = queue.firstIndex(where: { $0.id == id })
        else { return }
        queue[idx].pid = pid
        perSessionInflight[sessionId] = queue
        // The pid is only known here, so this is the sync that actually makes
        // a running command killable from the nonisolated stop path.
        syncInflightPidSnapshot()
    }

    // MARK: - Mount Logic

    /// Bind-mount a session's minis directories into iSH-visible /var/minis/.
    private func performMount(_ sid: String) {
        let mountStart = CFAbsoluteTimeGetCurrent()
        let fm = FileManager.default

        logger.info("MOUNT START for session \(sid)")

        // [user-profile-path 12-03] 用户画像固定存在 memory/personas/me/SOUL.md。
        // personas 目录不建，guest 里 /var/minis/memory/personas 就不存在，
        // AI 按注入文本里的路径读会报 No such file。
        try? fm.createDirectory(
            at: AIChatViewModel.minisMemoryPersistentDir.appendingPathComponent("personas", isDirectory: true),
            withIntermediateDirectories: true)

        // Ensure parent dirs exist in meta.db
        ensureParentDirsInMetaDB(for: "\(AIChatViewModel.minisLinuxBaseDir)/placeholder")
        ensureFakefsMetadata(for: AIChatViewModel.minisLinuxBaseDir, isDirectory: true)

        // Only the global (cross-session) directories are bind-mounted here.
        // The per-session buckets (offloads/attachments/workspace/browser) are
        // routed dynamically by MinisFsRouter's path-translate hook based on
        // the calling task's fs_context, so they don't need a static mount and
        // don't need to be swapped on session change.
        // [T-ish-memory-persona-isolation] memory 必须有挂载才看得见。
        //
        // 试过不挂、全靠路径翻译：`ls /var/minis/memory` 直接 No such file or
        // directory——翻译层只决定"这扇门通向哪"，给不了目录项本身。所以挂载
        // 恢复成共享记忆根，隔离靠下面那层按人设挑路径（别人的读不到、写不进）。
        ensureFakefsMetadata(for: AIChatViewModel.minisMemoryLinuxDir, isDirectory: true)
        let subdirs: [(persistDir: URL, linuxDir: String)] = [
            (AIChatViewModel.minisMemoryPersistentDir, AIChatViewModel.minisMemoryLinuxDir),
            (AIChatViewModel.minisSkillsPersistentDir, AIChatViewModel.minisSkillsLinuxDir),
            (AIChatViewModel.minisSharedPersistentDir, AIChatViewModel.minisSharedLinuxDir),
            (AIChatViewModel.minisMcpServersPersistentDir, AIChatViewModel.minisMcpServersLinuxDir),
            (AIChatViewModel.minisStickersPersistentDir, AIChatViewModel.minisStickersLinuxDir),
            (AIChatViewModel.minisPersonasPersistentDir, AIChatViewModel.minisPersonasLinuxDir),
        ]

        for (idx, (persistDir, linuxDir)) in subdirs.enumerated() {
            logger.info("MOUNT [\(idx)] === Mounting subdir ===")
            logger.info("MOUNT [\(idx)] linuxDir        = \"\(linuxDir)\"")
            logger.info("MOUNT [\(idx)] linuxDir.count  = \(linuxDir.count)")
            logger.info("MOUNT [\(idx)] linuxDir bytes  = \(Array(linuxDir.utf8).map { String(format: "%02x", $0) }.joined(separator: " "))")
            logger.info("MOUNT [\(idx)] persistDir      = \"\(persistDir.path)\"")
            logger.info("MOUNT [\(idx)] persistDir.count= \(persistDir.path.count)")

            // Ensure persistent directory exists on host
            try? fm.createDirectory(at: persistDir, withIntermediateDirectories: true)

            // Remove old data directory or stale symlink so fakefs_bind_mount can succeed.
            // We must clear the path at data/<linuxDir> so that the C layer can create
            // a symlink there pointing to persistDir.
            if let hostDir = resolveHostPath(linuxDir) {
                logger.info("MOUNT [\(idx)] resolved hostDir = \"\(hostDir.path)\"")
                // Use lstat (not stat) so we can distinguish symlinks from directories.
                // FileManager.attributesOfItem follows symlinks, which breaks detection.
                var lstatBuf = stat()
                let lstatOk = lstat(hostDir.path, &lstatBuf) == 0

                if lstatOk && (lstatBuf.st_mode & S_IFMT) == S_IFLNK {
                    // It's a symlink — check if it resolves to the right place.
                    // Use resolvingSymlinksInPath on both sides to normalize aliases
                    // (e.g. GroupContainersAlias vs "Group Containers" on iOS).
                    let resolvedDest = hostDir.resolvingSymlinksInPath().standardized.path
                    let expectedDest = persistDir.resolvingSymlinksInPath().standardized.path
                    if resolvedDest != expectedDest {
                        logger.info("MOUNT [\(idx)] removing stale symlink (resolved to \(resolvedDest), expected \(expectedDest))")
                        unlink(hostDir.path)
                    } else {
                        logger.info("MOUNT [\(idx)] symlink already correct, skipping removal")
                    }
                } else if lstatOk {
                    // Real file or directory — migrate contents to persistent storage, then remove
                    let isDir = (lstatBuf.st_mode & S_IFMT) == S_IFDIR
                    if isDir {
                        logger.info("MOUNT [\(idx)] migrating real dir to persistDir")
                        if let enumerator = fm.enumerator(at: hostDir, includingPropertiesForKeys: nil, options: []) {
                            while let srcURL = enumerator.nextObject() as? URL {
                                let rel = srcURL.path.replacingOccurrences(of: hostDir.path, with: "")
                                let dstURL = persistDir.appendingPathComponent(rel)
                                if !fm.fileExists(atPath: dstURL.path) {
                                    try? fm.createDirectory(at: dstURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                                    try? fm.copyItem(at: srcURL, to: dstURL)
                                }
                            }
                        }
                    }
                    // Force-remove whatever is at hostDir (file, dir, or non-empty dir)
                    // Safety: only remove paths under data/var/minis/ to avoid accidentally
                    // deleting other fakefs directories (e.g. data/dev/) due to path bugs.
                    let dataVarMinis = RootfsManager.shared.dataPath.appendingPathComponent("var/minis").path
                    guard hostDir.path.hasPrefix(dataVarMinis) else {
                        logger.error("MOUNT [\(idx)] SAFETY: refusing removeItem outside var/minis: \(hostDir.path)")
                        break
                    }
                    let kind = isDir ? "dir" : "file"
                    logger.info("MOUNT [\(idx)] removing real \(kind) at \(hostDir.path)")
                    do {
                        try fm.removeItem(at: hostDir)
                    } catch {
                        logger.error("MOUNT [\(idx)] removeItem failed: \(error.localizedDescription)")
                    }
                }
            }

            // Bind mount: creates symlink in data/ pointing to persistDir
            // Log files in the persistent directory before bind mount
            let persistContents = (try? fm.contentsOfDirectory(atPath: persistDir.path)) ?? []
            logger.info("MOUNT [\(idx)] persistDir has \(persistContents.count) items: \(persistContents.joined(separator: ", "))")

            logger.info("MOUNT [\(idx)] calling bindMountPath(\"\(linuxDir)\", toHostPath: \"\(persistDir.path)\")")
            // [T-ish-mount-residue] 上一次失败的挂载会在内核挂载表里留一条：
            // 名字被占着（建目录 ENOENT、建软链 EPERM），但后端没了，
            // 于是 stat 说不存在。App 侧再怎么 mkdir 都补不回来。
            // 挂之前先撤一次，干净的路径不受影响。
            // [T-ish-mount-inode] meta.db 里没有这个路径的 inode，guest 里就没有
            // 这一格：`ls` 不显示、`mkdir` 报 ENOENT、`ln` 报 EPERM，可深层的
            // 文件照样读得到。挂之前先在 meta.db 登记目录本身，把这一格补出来。
            ensureFakefsMetadata(for: linuxDir, isDirectory: true)
            ISHKernel.shared.bindUnmountPath(linuxDir)
            var err = ISHKernel.shared.bindMountPath(linuxDir, toHostPath: persistDir.path)
            // [T-ish-mount-verify2] 内核返回 0 不等于真挂上：上一版就是
            // bindMountPath 说成功、挂载点却没后端（mkdir 报 ENOENT、ln 报 EPERM）。
            // 用 data/ 下那条 symlink 做实证：不是软链就算失败，撤掉重挂一次。
            func mountTookEffect() -> Bool {
                guard let hostDir = resolveHostPath(linuxDir) else { return false }
                var st = stat()
                return lstat(hostDir.path, &st) == 0 && (st.st_mode & S_IFMT) == S_IFLNK
            }
            if err >= 0 && !mountTookEffect() {
                logger.error("MOUNT [\(idx)] bind returned 0 but no symlink — unbind & retry once")
                ISHKernel.shared.bindUnmountPath(linuxDir)
                err = ISHKernel.shared.bindMountPath(linuxDir, toHostPath: persistDir.path)
                if err >= 0 && !mountTookEffect() {
                    logger.error("MOUNT [\(idx)] still no backend after retry — treating as FAILED")
                    ISHKernel.shared.bindUnmountPath(linuxDir)
                    err = -1
                }
            }
            if err < 0 {
                logger.error("MOUNT [\(idx)] bind mount FAILED: \(linuxDir) -> \(persistDir.path) err=\(err)")
            } else {
                logger.info("MOUNT [\(idx)] bind mount OK: \(linuxDir) -> \(persistDir.path)")
                mountedPaths[linuxDir] = persistDir

                // Verify: list files visible via the host symlink path after mount
                if let hostDir = resolveHostPath(linuxDir) {
                    // Check what the symlink points to
                    var lstatBuf2 = stat()
                    if lstat(hostDir.path, &lstatBuf2) == 0 && (lstatBuf2.st_mode & S_IFMT) == S_IFLNK {
                        let symlinkTarget = try? fm.destinationOfSymbolicLink(atPath: hostDir.path)
                        logger.info("MOUNT [\(idx)] symlink at \(hostDir.path) -> \(symlinkTarget ?? "nil")")
                    } else {
                        logger.info("MOUNT [\(idx)] hostDir \(hostDir.path) is NOT a symlink (or doesn't exist)")
                    }
                    let hostContents = (try? fm.contentsOfDirectory(atPath: hostDir.path)) ?? []
                    logger.info("MOUNT [\(idx)] hostDir after mount has \(hostContents.count) items: \(hostContents.joined(separator: ", "))")
                }

                // Register existing files in meta.db so iSH fakefs can see them (recursive)
                // Collect all entries first, then batch-insert in a single transaction
                var metaEntries: [(path: String, isDirectory: Bool)] = [(linuxDir, true)]
                if let enumerator = fm.enumerator(at: persistDir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) {
                    while let itemURL = enumerator.nextObject() as? URL {
                        let relativePath = itemURL.path.dropFirst(persistDir.path.count + 1) // strip prefix + "/"
                        let linuxFilePath = "\(linuxDir)/\(relativePath)"
                        let isDir = (try? itemURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                        metaEntries.append((linuxFilePath, isDir))
                    }
                }
                let metaStart = CFAbsoluteTimeGetCurrent()
                batchEnsureFakefsMetadata(metaEntries)
                let metaMs = (CFAbsoluteTimeGetCurrent() - metaStart) * 1000
                logger.info("MOUNT [\(idx)] registered \(metaEntries.count) meta.db entries (batch) in \(String(format: "%.1f", metaMs))ms")
            }
        }

        // [T-ish-mount-verify] 挂完再核一遍：第一轮没挂上的补挂一次。
        // 自签包或首次启动时，host 目录可能还没建好，bindMountPath 会失败——
        // 以前只写一行日志就过去了，结果就是「别的目录都在，只有 memory 没了」，
        // 用户只能自己发现。这里重试一次，并把最终缺的目录明确记下来。
        for (idx, (persistDir, linuxDir)) in subdirs.enumerated() where mountedPaths[linuxDir] == nil {
            try? fm.createDirectory(at: persistDir, withIntermediateDirectories: true)
            ensureFakefsMetadata(for: linuxDir, isDirectory: true)
            ISHKernel.shared.bindUnmountPath(linuxDir)
            let retryErr = ISHKernel.shared.bindMountPath(linuxDir, toHostPath: persistDir.path)
            if retryErr < 0 {
                logger.error("MOUNT retry [\(idx)] STILL FAILED: \(linuxDir) -> \(persistDir.path) err=\(retryErr)")
            } else {
                mountedPaths[linuxDir] = persistDir
                logger.info("MOUNT retry [\(idx)] OK on second attempt: \(linuxDir) -> \(persistDir.path)")
            }
        }
        let missing = subdirs.map(\.linuxDir).filter { mountedPaths[$0] == nil }
        if missing.isEmpty {
            logger.info("MOUNT verify: all \(subdirs.count) dirs visible")
        } else {
            logger.error("MOUNT verify: STILL MISSING \(missing.joined(separator: ", "))")
        }
        // [T-ish-mount-diag] 挂载结果写一份到 shared（那个目录两边都能看见）。
        // 手机上拿不到 App 日志，出问题只能靠猜；这一份用 `cat` 就能读，
        // 每个目录挂没挂上、host 路径是什么、失败码是多少，一目了然。
        writeMountDiagnostics(sid: sid, subdirs: subdirs)
        writeGuestMountProbe()

        let elapsed = (CFAbsoluteTimeGetCurrent() - mountStart) * 1000
        logger.info("MOUNT bind-mounted \(subdirs.count) dirs for session \(sid) in \(String(format: "%.1f", elapsed))ms")
    }

    /// [T-ish-mount-probe] 从 **iSH 内部**验证挂载，不看宿主侧。
    ///
    /// 宿主侧那条 symlink 存在，不代表 guest 里能用：实测过 touch 返回 0、
    /// 文件却不在，mount 清单写 true、`ls` 里没有。判断"挂上了"只能进 guest 看。
    private func writeGuestMountProbe() {
        let cmd = "/bin/sh -c 'for d in memory skills shared mcp-servers stickers personas; do "
            + "if [ -d /var/minis/$d ]; then echo \"$d OK `stat -c %d /var/minis/$d 2>/dev/null`\"; "
            + "else echo \"$d MISSING\"; fi; done'"
        let dir = AIChatViewModel.minisSharedPersistentDir
        let target = dir.appendingPathComponent("ish-mount-probe.txt")
        ISHKernel.shared.executeCommandAndWait(cmd, timeout: 15) { output, error in
            let stamp = ISO8601DateFormatter().string(from: Date())
            let body = "\(stamp)\n\(output ?? "")\n\(error.map { "error: \($0.localizedDescription)" } ?? "")\n"
            try? body.write(to: target, atomically: true, encoding: .utf8)
        }
    }

    // [T-ish-mount-diag] 把每个目录挂没挂上写成一份 JSON，放在 shared/ 下。
    // 手机上拿不到 App 日志，缺目录时只能靠猜；这一份 `cat` 就能读。
    private func writeMountDiagnostics(sid: String, subdirs: [(persistDir: URL, linuxDir: String)]) {
        let fm = FileManager.default
        var lines: [String] = []
        lines.append("{")
        lines.append("  \"generatedAt\": \"\(ISO8601DateFormatter().string(from: Date()))\",")
        lines.append("  \"sessionId\": \"\(sid)\",")
        lines.append("  \"appGroupAvailable\": \(SharedContainerStore.isAppGroupAvailable),")
        lines.append("  \"dirs\": [")
        for (idx, item) in subdirs.enumerated() {
            let ok = mountedPaths[item.linuxDir] != nil
            let hostExists = fm.fileExists(atPath: item.persistDir.path)
            // [T-ish-mount-diag2] 入口那条在 rootfs 的 data 目录里到底是什么：
            // 残留软链（指向旧容器）会让 mkdir 报 ENOENT、stat 说不存在，
            // 却在深层仍能命中；把它记下来才能一眼分清。
            var entryKind = "none"
            var entryTarget = ""
            if let hostDir = resolveHostPath(item.linuxDir) {
                var st = stat()
                if lstat(hostDir.path, &st) == 0 {
                    if (st.st_mode & S_IFMT) == S_IFLNK {
                        entryKind = "symlink"
                        entryTarget = (try? fm.destinationOfSymbolicLink(atPath: hostDir.path)) ?? "?"
                    } else if (st.st_mode & S_IFMT) == S_IFDIR {
                        entryKind = "dir"
                    } else {
                        entryKind = "file"
                    }
                }
            }
            let comma = idx == subdirs.count - 1 ? "" : ","
            lines.append("    {\"index\": \(idx), \"linux\": \"\(item.linuxDir)\", \"host\": \"\(item.persistDir.path)\", \"mounted\": \(ok), \"hostExists\": \(hostExists), \"entryKind\": \"\(entryKind)\", \"entryTarget\": \"\(entryTarget)\"}\(comma)")
        }
        lines.append("  ]")
        lines.append("}")
        let dir = AIChatViewModel.minisSharedPersistentDir
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try? lines.joined(separator: "\n").write(
            to: dir.appendingPathComponent("ish-mount-status.json"),
            atomically: true, encoding: .utf8)
    }

    /// Lock-protected mirror of `mountedSessionId`, kept in sync by the
    /// actor's `didSet` observer. Exposed via `mountedSessionIdSnapshot` so
    /// callers running on other actors (e.g. `BrowserUseOffloadBridge` on the
    /// main actor) can read the current mount owner without awaiting this
    /// actor. Without this, every cross-actor peek was a suspension point
    /// that serialized behind whatever was queued on the coordinator —
    /// which, during shell execution, is a continuation parked on the
    /// main-queue completion hop, starving the bridge's MainActor task.
    private static let mountedSidLock = NSLock()
    nonisolated(unsafe) private static var mountedSidStorage: String?

    /// [T-shell-stop-blocked-by-actor] Lock-protected mirror of the live PIDs
    /// in `perSessionInflight`, so STOP can kill them without entering this
    /// actor.
    ///
    /// The stop path used to be actor-isolated, which made it useless in the
    /// exact situation it exists for: `Task { await stop… }` has to queue on
    /// the coordinator, and when a guest process is wedged holding iSH's
    /// global `pids_lock` the coordinator is precisely what is blocked. The
    /// user pressed Stop and nothing happened — the field crash on
    /// 2026-08-23 20:11 has no `Coordinator stopping command` line anywhere,
    /// because the kill never got a turn to run.
    ///
    /// Killing is a plain `ISHShellExecutor` call that needs no actor state
    /// beyond the pid, so it reads from here instead. Same rationale as
    /// `mountedSidStorage` directly above.
    private static let inflightPidLock = NSLock()
    nonisolated(unsafe) private static var inflightPidStorage: [String: [Int32]] = [:]

    /// Mirror the actor's in-flight table into the lock-protected snapshot.
    /// Called from every site that mutates `perSessionInflight`.
    private func syncInflightPidSnapshot() {
        var snap: [String: [Int32]] = [:]
        for (sid, queue) in perSessionInflight {
            let pids = queue.map(\.pid).filter { $0 > 0 }
            if !pids.isEmpty { snap[sid] = pids }
        }
        Self.inflightPidLock.lock()
        Self.inflightPidStorage = snap
        Self.inflightPidLock.unlock()
    }

    /// Kill every in-flight command, or just one session's, WITHOUT entering
    /// the actor. Safe to call from any thread; returns how many pids it
    /// signalled so the caller can log a real outcome.
    @discardableResult
    nonisolated static func stopAllNonisolated(sessionId: String? = nil) -> Int {
        inflightPidLock.lock()
        let snapshot = inflightPidStorage
        inflightPidLock.unlock()

        var killed = 0
        for (sid, pids) in snapshot where sessionId == nil || sid == sessionId {
            for pid in pids where pid > 0 {
                logger.info("Coordinator stopping command pid=\(pid) sid=\(sid) (nonisolated)")
                // [A-01] 真停止路径在这里，以前直接同步杀 —— 主线程等 pids_lock 会招来看门狗。
                Self.killQueue.async { ISHShellExecutor.killProcessGroup(pid) }
                killed += 1
            }
        }
        return killed
    }

    /// Read the current mount owner without an actor hop. Safe to call from
    /// any thread. Returns nil when no session is mounted (kernel not booted
    /// or session just terminated).
    nonisolated static var mountedSessionIdSnapshot: String? {
        mountedSidLock.lock()
        defer { mountedSidLock.unlock() }
        return mountedSidStorage
    }

    // MARK: - Fakefs Metadata (inline copies for coordinator use)

    private func resolveHostPath(_ linuxPath: String) -> URL? {
        guard linuxPath.hasPrefix("/"), !linuxPath.contains("..") else { return nil }
        let relative = String(linuxPath.dropFirst())
        if relative.isEmpty {
            return RootfsManager.shared.dataPath
        }
        return RootfsManager.shared.dataPath.appendingPathComponent(relative)
    }

    private static let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func bindPathBlob(_ stmt: OpaquePointer, index: Int32, path: String) {
        let utf8 = Array(path.utf8)
        sqlite3_bind_blob(stmt, index, utf8, Int32(utf8.count), Self.SQLITE_TRANSIENT)
    }

    private func ensureFakefsMetadata(for linuxPath: String, isDirectory: Bool) {
        let metaDBPath = RootfsManager.shared.rootfsPath.appendingPathComponent("meta.db").path
        var db: OpaquePointer?
        guard sqlite3_open_v2(metaDBPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let db else { return }
        defer { sqlite3_close(db) }

        var checkStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT inode FROM paths WHERE path = ?", -1, &checkStmt, nil) == SQLITE_OK,
              let checkStmt else { return }
        defer { sqlite3_finalize(checkStmt) }

        bindPathBlob(checkStmt, index: 1, path: linuxPath)

        if sqlite3_step(checkStmt) == SQLITE_ROW {
            return
        }

        let mode: UInt32 = isDirectory ? 0o040755 : 0o100644
        var statBytes: [UInt8] = Array(repeating: 0, count: 16)
        let leMode = mode.littleEndian
        withUnsafeBytes(of: leMode) { src in
            for i in 0..<4 { statBytes[i] = src[i] }
        }

        var insertStatStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO stats (stat) VALUES (?)", -1, &insertStatStmt, nil) == SQLITE_OK,
              let insertStatStmt else { return }
        defer { sqlite3_finalize(insertStatStmt) }

        sqlite3_bind_blob(insertStatStmt, 1, statBytes, Int32(statBytes.count), Self.SQLITE_TRANSIENT)
        guard sqlite3_step(insertStatStmt) == SQLITE_DONE else { return }

        var insertPathStmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO paths (path, inode) VALUES (?, last_insert_rowid())", -1, &insertPathStmt, nil) == SQLITE_OK,
              let insertPathStmt else { return }
        defer { sqlite3_finalize(insertPathStmt) }

        bindPathBlob(insertPathStmt, index: 1, path: linuxPath)
        sqlite3_step(insertPathStmt)
    }

    private func ensureParentDirsInMetaDB(for linuxPath: String) {
        var current = (linuxPath as NSString).deletingLastPathComponent
        var dirs: [String] = []
        while current != "/" && !current.isEmpty {
            dirs.append(current)
            current = (current as NSString).deletingLastPathComponent
        }
        for dir in dirs.reversed() {
            ensureFakefsMetadata(for: dir, isDirectory: true)
        }
    }

    // MARK: - Batch Fakefs Metadata

    /// Register multiple paths in meta.db within a single SQLite connection and transaction.
    /// Much faster than calling `ensureFakefsMetadata` per-file for large directories.
    private func batchEnsureFakefsMetadata(_ entries: [(path: String, isDirectory: Bool)]) {
        guard !entries.isEmpty else { return }

        let metaDBPath = RootfsManager.shared.rootfsPath.appendingPathComponent("meta.db").path
        var db: OpaquePointer?
        guard sqlite3_open_v2(metaDBPath, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK,
              let db else { return }
        defer { sqlite3_close(db) }

        // Prepare reusable statements
        var checkStmt: OpaquePointer?
        var insertStatStmt: OpaquePointer?
        var insertPathStmt: OpaquePointer?

        guard sqlite3_prepare_v2(db, "SELECT inode FROM paths WHERE path = ?", -1, &checkStmt, nil) == SQLITE_OK,
              let checkStmt else { return }
        defer { sqlite3_finalize(checkStmt) }

        guard sqlite3_prepare_v2(db, "INSERT INTO stats (stat) VALUES (?)", -1, &insertStatStmt, nil) == SQLITE_OK,
              let insertStatStmt else { return }
        defer { sqlite3_finalize(insertStatStmt) }

        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO paths (path, inode) VALUES (?, last_insert_rowid())", -1, &insertPathStmt, nil) == SQLITE_OK,
              let insertPathStmt else { return }
        defer { sqlite3_finalize(insertPathStmt) }

        // Pre-compute stat blobs for file and directory
        func makeStatBlob(mode: UInt32) -> [UInt8] {
            var bytes: [UInt8] = Array(repeating: 0, count: 16)
            let le = mode.littleEndian
            withUnsafeBytes(of: le) { src in
                for i in 0..<4 { bytes[i] = src[i] }
            }
            return bytes
        }
        let dirStatBlob = makeStatBlob(mode: 0o040755)
        let fileStatBlob = makeStatBlob(mode: 0o100644)

        // Begin transaction
        sqlite3_exec(db, "BEGIN TRANSACTION", nil, nil, nil)

        var inserted = 0
        for (path, isDir) in entries {
            // Check if already exists
            sqlite3_reset(checkStmt)
            sqlite3_clear_bindings(checkStmt)
            bindPathBlob(checkStmt, index: 1, path: path)
            if sqlite3_step(checkStmt) == SQLITE_ROW { continue }

            // Insert stat
            let statBlob = isDir ? dirStatBlob : fileStatBlob
            sqlite3_reset(insertStatStmt)
            sqlite3_clear_bindings(insertStatStmt)
            sqlite3_bind_blob(insertStatStmt, 1, statBlob, Int32(statBlob.count), Self.SQLITE_TRANSIENT)
            guard sqlite3_step(insertStatStmt) == SQLITE_DONE else { continue }

            // Insert path
            sqlite3_reset(insertPathStmt)
            sqlite3_clear_bindings(insertPathStmt)
            bindPathBlob(insertPathStmt, index: 1, path: path)
            if sqlite3_step(insertPathStmt) == SQLITE_DONE {
                inserted += 1
            }
        }

        sqlite3_exec(db, "COMMIT", nil, nil, nil)
        logger.info("MOUNT batchEnsureFakefsMetadata: \(entries.count) checked, \(inserted) inserted")
    }
}
